import Foundation
import CoreWLAN
import CoreLocation
import SystemConfiguration
import Darwin

public struct NetworkServiceEntry: Equatable {
    public let index: Int
    public let name: String
    public let hardwarePort: String
    public let device: String
    public let isEnabled: Bool
    var interfaceType: String? = nil
    // Keep historical svc: keys separate from names used to change service order.
    var legacyName: String? = nil
    // The localized SC label can have an extra transport suffix. The command
    // may require the configured service name from the very same SC snapshot.
    var storedName: String? = nil
    var discoveryName: String { legacyName ?? name }
}

public struct DiscoveredInterface: Equatable {
    public let interfaceName: String
    public let serviceName: String?
    public let hardwarePort: String?
    public let ipAddress: String
    public let gateway: String?
    public let ssid: String?
    public let kind: ChannelKind
    public let isPrimaryDefaultRoute: Bool
}

public final class NetworkDiscovery {
    private var dynamicStore: SCDynamicStore?
    private var runLoopSource: CFRunLoopSource?
    private var onLinkChangeHandler: ((String, Bool?) -> Void)?
    private var onChangeHandler: (() -> Void)?
    private var debounceWorkItem: DispatchWorkItem?
    private var cachedServices: [NetworkServiceEntry] = []
    private var wifiInterfaces = Set<String>()
    private var serviceOrderDirty = true
    private var routingCache: (date: Date, defaultInterface: String?, gatewaysByInterface: [String: String])?
    private var lastCounters: [String: (bytes: UInt32, date: Date)] = [:]
    private(set) var receiveRates: [String: Double] = [:]

    @MainActor func invalidate() {
        serviceOrderDirty = true
        routingCache = nil
        lastCounters = [:]
        receiveRates = [:]
    }
    private var lastServiceFetchAt: Date?
    private let locationHelper = WiFiLocationHelper()

    public var isWiFiLocationAuthorized: Bool {
        locationHelper.isAuthorized
    }

    public func requestWiFiLocationAccess() {
        locationHelper.requestAuthorization()
    }

    public init() {}

    deinit {
        stopWatching()
    }

    public func startWatching(onLinkChange: @escaping (String, Bool?) -> Void = { _, _ in }, onChange: @escaping () -> Void) {
        stopWatching()
        self.onLinkChangeHandler = onLinkChange
        self.onChangeHandler = onChange

        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: SCDynamicStoreCallBack = { store, keys, info in
            guard let info = info else { return }
            let instance = Unmanaged<NetworkDiscovery>.fromOpaque(info).takeUnretainedValue()
            let links = Set((keys as? [String] ?? []).compactMap { key -> String? in
                guard key.hasSuffix("/AirPort") || key.hasSuffix("/Link") else { return nil }
                return key.split(separator: "/").dropLast().last.map(String.init)
            })
            let changes = links.map { link -> (String, Bool?) in
                let key = "State:/Network/Interface/\(link)/Link" as CFString
                let state = SCDynamicStoreCopyValue(store, key) as? [String: Any]
                return (link, state?["Active"] as? Bool)
            }
            DispatchQueue.main.async {
                instance.invalidate()
                for (link, active) in changes { instance.onLinkChangeHandler?(link, active) }
                instance.debounceWorkItem?.cancel()
                let work = DispatchWorkItem { [weak instance] in
                    instance?.onChangeHandler?()
                }
                instance.debounceWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
            }
        }

        guard let store = SCDynamicStoreCreate(nil, "com.barannik.linkpulse.watcher" as CFString, callback, &context) else {
            return
        }

        let patterns = [
            "State:/Network/Global/IPv4",
            "State:/Network/Interface/.*/IPv4",
            "State:/Network/Interface/.*/AirPort",
            "State:/Network/Interface/.*/Link",
            "Setup:/Network/Service/.*"
        ] as CFArray

        SCDynamicStoreSetNotificationKeys(store, nil, patterns)
        if let source = SCDynamicStoreCreateRunLoopSource(nil, store, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            self.runLoopSource = source
        }
        self.dynamicStore = store
    }

    public func stopWatching() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        dynamicStore = nil
        onChangeHandler = nil
        onLinkChangeHandler = nil
    }

    @MainActor
    public func discoverActiveInterfaces() async -> (interfaces: [DiscoveredInterface], allEnabledServices: [String]) {
        let now = Date()
        let needsServiceRefresh = serviceOrderDirty ||
            cachedServices.isEmpty ||
            lastServiceFetchAt == nil ||
            now.timeIntervalSince(lastServiceFetchAt!) >= 60.0

        let routing: (defaultInterface: String?, gatewaysByInterface: [String: String])
        if let cache = routingCache, !needsServiceRefresh, now.timeIntervalSince(cache.date) < 15 {
            routing = (cache.defaultInterface, cache.gatewaysByInterface)
        } else {
            let result = await ShellRunner.run(executable: "/usr/sbin/netstat",
                                               arguments: ["-rn", "-f", "inet"], timeout: 3)
            routing = Self.parseRoutingGateways(result.stdout)
            if result.exitCode == 0 { routingCache = (now, routing.defaultInterface, routing.gatewaysByInterface) }
        }

        let services: [NetworkServiceEntry]
        if needsServiceRefresh {
            wifiInterfaces = Set(CWWiFiClient.shared().interfaces()?.compactMap(\.interfaceName) ?? [])
            // networksetup may omit devices or append a transport suffix. It
            // supplies legacy policy labels, never an override of SC topology.
            let serviceOut = await ShellRunner.run(
                executable: "/usr/sbin/networksetup",
                arguments: ["-listnetworkserviceorder"],
                timeout: 2.0
            )
            let legacy = serviceOut.exitCode == 0 ? Self.parseNetworkServiceOrder(serviceOut.stdout) : []
            services = Self.discoveryServices(system: Self.systemServiceOrder(), legacy: legacy, previous: cachedServices)
            if !services.isEmpty {
                cachedServices = services
                serviceOrderDirty = false
                lastServiceFetchAt = now
            }
        } else {
            services = cachedServices
        }

        var counters: [String: UInt32] = [:]
        let ipv4Map = Self.interfaceSnapshot(counters: &counters)
        receiveRates = [:]
        for (name, bytes) in counters {
            if let last = lastCounters[name], let rate = Self.receiveMbps(before: last.bytes, after: bytes, elapsed: now.timeIntervalSince(last.date)) {
                receiveRates[name] = rate
            }
        }
        lastCounters = counters.mapValues { ($0, now) }

        var serviceByDevice: [String: NetworkServiceEntry] = [:]
        var enabledServiceNames: [String] = []
        var enabledServiceEntries: [NetworkServiceEntry] = []
        for svc in services where svc.isEnabled {
            enabledServiceNames.append(svc.name)
            enabledServiceEntries.append(svc)
            if !svc.device.isEmpty && serviceByDevice[svc.device] == nil {
                serviceByDevice[svc.device] = svc
            }
        }

        let activePhysical = Self.resolveActivePhysicalInterface(
            routingDefault: routing.defaultInterface,
            scPrimaryInterface: Self.scPrimaryIPv4Interface(),
            enabledServices: enabledServiceEntries,
            activeIPv4: ipv4Map
        )

        var discovered: [DiscoveredInterface] = []

        for (iface, ip) in ipv4Map.sorted(by: { $0.key < $1.key }) {
            if Self.isVPNInterface(iface) {
                continue
            }
            let svc = serviceByDevice[iface]
            let hwPort = svc?.hardwarePort
            let svcName = svc?.discoveryName
            let gateway = routing.gatewaysByInterface[iface]
            let kind = Self.classifyInterface(
                interfaceName: iface,
                serviceName: svcName,
                hardwarePort: hwPort,
                interfaceType: svc?.interfaceType,
                isCoreWiFi: wifiInterfaces.contains(iface)
            )
            let ssid: String? = (kind == .wifi) ? await Self.currentWiFiSSID(interface: iface) : nil
            let isDefault = (activePhysical == iface)

            discovered.append(
                DiscoveredInterface(
                    interfaceName: iface,
                    serviceName: svcName,
                    hardwarePort: hwPort,
                    ipAddress: ip,
                    gateway: gateway,
                    ssid: ssid,
                    kind: kind,
                    isPrimaryDefaultRoute: isDefault
                )
            )
        }

        return (discovered, enabledServiceNames)
    }

    public static func isVPNInterface(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
    }

    public static func resolveActivePhysicalInterface(
        routingDefault: String?,
        scPrimaryInterface: String?,
        enabledServices: [NetworkServiceEntry],
        activeIPv4: [String: String]
    ) -> String? {
        if let routingDefault = routingDefault,
           !isVPNInterface(routingDefault),
           activeIPv4[routingDefault] != nil {
            return routingDefault
        }
        if let scPrimary = scPrimaryInterface,
           !isVPNInterface(scPrimary),
           activeIPv4[scPrimary] != nil {
            return scPrimary
        }
        for svc in enabledServices.sorted(by: { $0.index < $1.index }) {
            if !svc.device.isEmpty && !isVPNInterface(svc.device) && activeIPv4[svc.device] != nil {
                return svc.device
            }
        }
        return nil
    }

    private static func scPrimaryIPv4Interface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "com.barannik.linkpulse.reader" as CFString, nil, nil),
              let dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primary = dict["PrimaryInterface"] as? String,
              !primary.isEmpty else {
            return nil
        }
        return primary
    }

    static func visibleSSID(_ interface: String) -> String? {
        guard let ssid = CWWiFiClient.shared().interface(withName: interface)?.ssid(),
              !ssid.isEmpty, ssid != "<redacted>" else { return nil }
        return ssid
    }

    public static func currentWiFiSSID(interface: String) async -> String? {
        if let ssid = visibleSSID(interface) { return ssid }
        // On macOS 14+, networksetup -getairportnetwork fails/returns redacted without Location Services.
        // Avoid spawning an unnecessary process every cycle on macOS 14+.
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 14 {
            return nil
        }
        let airportRes = await ShellRunner.run(
            executable: "/usr/sbin/networksetup",
            arguments: ["-getairportnetwork", interface],
            timeout: 3.0
        )
        if airportRes.exitCode == 0 {
            let trimmed = airportRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = trimmed.range(of: "Current Wi-Fi Network: ") {
                let candidate = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && candidate != "<redacted>" {
                    return candidate
                }
            }
        }
        return nil
    }

    public static func classifyInterface(
        interfaceName: String,
        serviceName: String?,
        hardwarePort: String?,
        interfaceType: String? = nil,
        isCoreWiFi: Bool = false
    ) -> ChannelKind {
        if isCoreWiFi || interfaceType == (kSCNetworkInterfaceTypeIEEE80211 as String) { return .wifi }
        if interfaceType == (kSCNetworkInterfaceTypeBluetooth as String) { return .bluetooth }
        if interfaceName.hasPrefix("feth") { return .androidUSB }

        // A USB tether is often reported as Ethernet. Its hardware label
        // distinguishes it from an ordinary Ethernet adapter. A user-assigned
        // service name is only a fallback when hardware metadata is absent.
        let port = (hardwarePort ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (port.isEmpty && interfaceType == nil ? serviceName ?? "" : port).lowercased()
        if label.contains("iphone") || label.contains("ipad") { return .iphoneUSB }
        if label.contains("wi-fi") || label.contains("airport") { return .wifi }
        if label.contains("bluetooth") { return .bluetooth }
        if label.contains("android") || label.contains("samsung") || label.contains("rndis") ||
            label.contains("ncm") || label.contains("tether") { return .androidUSB }
        if interfaceType == (kSCNetworkInterfaceTypeEthernet as String) || interfaceName.hasPrefix("en") ||
            label.contains("ethernet") || label.contains("lan") || label.contains("ax88") ||
            label.contains("realtek") || label.contains("usb 10/100") { return .ethernet }
        return .other
    }

    static func discoveryServices(system: [NetworkServiceEntry]?, legacy: [NetworkServiceEntry],
                                  previous: [NetworkServiceEntry] = []) -> [NetworkServiceEntry] {
        guard let system else { return legacy }
        let current = Dictionary(grouping: system.filter(\.isEnabled), by: \.device)
        let old = Dictionary(grouping: legacy.filter(\.isEnabled), by: \.device)
        return system.map { service in
            guard service.isEnabled, !service.device.isEmpty, current[service.device]?.count == 1 else { return service }
            let matches = old[service.device] ?? []
            // A transient helper failure must not change a selected device's
            // policy key. Never reuse an alias on a renamed or replaced service.
            let prior = previous.first { $0.device == service.device && $0.name == service.name &&
                $0.hardwarePort == service.hardwarePort && $0.isEnabled }
            guard matches.count <= 1, let alias = matches.first?.name ?? prior?.legacyName,
                  !alias.isEmpty, alias != service.name,
                  !system.contains(where: { $0.name == alias }),
                  !legacy.contains(where: { $0.device != service.device && $0.name == alias }) else {
                return service
            }
            var result = service
            result.legacyName = alias
            return result
        }
    }

    // Read a fresh, complete snapshot before changing the service order. Text
    // output can omit adapters and its display names may differ from the
    // configured names. Keep the existing discovery names for saved link keys.
    static func systemServiceOrder() -> [NetworkServiceEntry]? {
        guard let preferences = SCPreferencesCreate(nil, "LinkPulse.routes" as CFString, nil),
              let current = SCNetworkSetCopyCurrent(preferences),
              let order = SCNetworkSetGetServiceOrder(current) as? [String],
              let services = SCNetworkSetCopyServices(current) as? [SCNetworkService],
              !order.isEmpty, order.count <= services.count, Set(order).count == order.count else {
            return nil
        }
        // A successful networksetup write may remove unplugged adapters from
        // ServiceOrder while leaving them configured in the set. Resolve every
        // ordered ID, but never invent positions for the unordered members.
        let configured = SCPreferencesGetValue(preferences, "NetworkServices" as CFString) as? [String: [String: Any]]
        var result: [NetworkServiceEntry] = []
        for (index, id) in order.enumerated() {
            guard let service = services.first(where: { SCNetworkServiceGetServiceID($0) as String? == id }),
                  let name = SCNetworkServiceGetName(service) as String?, !name.isEmpty else { return nil }
            // A VPN or disabled service may have no BSD device. It still has
            // a position to preserve in both the new order and the journal.
            let interface = SCNetworkServiceGetInterface(service)
            let device = interface.flatMap { SCNetworkInterfaceGetBSDName($0) as String? }
            let port = interface.flatMap { SCNetworkInterfaceGetLocalizedDisplayName($0) as String? }
            let type = interface.flatMap { SCNetworkInterfaceGetInterfaceType($0) as String? }
            let storedName = configured?[id]?["UserDefinedName"] as? String
            result.append(NetworkServiceEntry(index: index + 1, name: name, hardwarePort: port ?? "",
                                              device: device ?? "", isEnabled: SCNetworkServiceGetEnabled(service),
                                              interfaceType: type, storedName: storedName))
        }
        return result
    }

    public static func parseNetworkServiceOrder(_ output: String) -> [NetworkServiceEntry] {
        var results: [NetworkServiceEntry] = []
        let lines = output.components(separatedBy: .newlines)

        var currentIndex: Int?
        var currentName: String?
        var currentEnabled = true

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            // Match "(1) Wi-Fi" or "(*) Disabled Service"
            if !line.hasPrefix("(Hardware Port:"), line.hasPrefix("("), let closeParen = line.firstIndex(of: ")") {
                let inside = String(line[line.index(after: line.startIndex)..<closeParen])
                let afterParen = String(line[line.index(after: closeParen)...]).trimmingCharacters(in: .whitespaces)

                if inside == "*" {
                    currentIndex = nil
                    currentName = afterParen
                    currentEnabled = false
                } else if let idx = Int(inside) {
                    currentIndex = idx
                    currentName = afterParen
                    currentEnabled = true
                }
                continue
            }

            // Match "(Hardware Port: Wi-Fi, Device: en0)"
            if line.hasPrefix("(Hardware Port:"), let svcName = currentName {
                var inner = line
                if inner.hasPrefix("(") { inner.removeFirst() }
                if inner.hasSuffix(")") { inner.removeLast() }

                var hwPort = ""
                var device = ""
                if let devRange = inner.range(of: ", Device:") {
                    let portPart = String(inner[..<devRange.lowerBound])
                    hwPort = portPart.replacingOccurrences(of: "Hardware Port:", with: "").trimmingCharacters(in: .whitespaces)
                    device = String(inner[devRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                }

                results.append(
                    NetworkServiceEntry(
                        index: currentIndex ?? 999,
                        name: svcName,
                        hardwarePort: hwPort,
                        device: device,
                        isEnabled: currentEnabled
                    )
                )
                currentIndex = nil
                currentName = nil
                currentEnabled = true
            }
        }

        return results
    }

    public static func parseRoutingGateways(_ output: String) -> (defaultInterface: String?, gatewaysByInterface: [String: String]) {
        var defaultIface: String?
        var gateways: [String: String] = [:]

        for rawLine in output.components(separatedBy: .newlines) {
            let parts = rawLine.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 4 else { continue }
            let dest = parts[0]
            let gw = parts[1]
            let flags = parts[2]
            let iface = parts[3]

            guard dest == "default" else { continue }
            let isIPv4 = gw.split(separator: ".").count == 4
            guard isIPv4 else { continue }

            // Unscoped default route does not carry 'I' (IFSCOPE) flag
            if !flags.contains("I") && defaultIface == nil {
                defaultIface = iface
                gateways[iface] = gw
            }
            if gateways[iface] == nil {
                gateways[iface] = gw
            }
        }

        return (defaultIface, gateways)
    }

    static func receiveMbps(before: UInt32, after: UInt32, elapsed: Double) -> Double? {
        guard elapsed >= 1, elapsed < 60, after >= before else { return nil }
        return Double(after - before) * 8 / (elapsed * 1_000_000)
    }

    public static func activeIPv4Addresses() -> [String: String] {
        var counters: [String: UInt32] = [:]
        return interfaceSnapshot(counters: &counters)
    }

    private static func interfaceSnapshot(counters: inout [String: UInt32]) -> [String: String] {
        var result: [String: String] = [:]
        var ifaddrPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPointer) == 0, let firstAddr = ifaddrPointer else {
            return result
        }
        defer { freeifaddrs(ifaddrPointer) }

        let ignoredPrefixes = ["lo", "awdl", "llw", "bridge", "anpi", "ap", "gif", "stf", "vmenet", "utun", "ipsec", "ppp"]

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let name = String(cString: interface.ifa_name)

            if interface.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = interface.ifa_data {
                counters[name] = data.assumingMemoryBound(to: if_data.self).pointee.ifi_ibytes
            }
            if isUp && isRunning,
               !ignoredPrefixes.contains(where: { name.hasPrefix($0) }),
               let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {

                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let saLen = socklen_t(addr.pointee.sa_len)
                if getnameinfo(addr, saLen, &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                        if result[name] == nil {
                            result[name] = ip
                        }
                    }
                }
            }
            ptr = interface.ifa_next
        }

        return result
    }
}

private final class WiFiLocationHelper: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
    }

    var isAuthorized: Bool {
        let status = manager.authorizationStatus
        return status == .authorizedAlways || status == .authorized
    }

    func requestAuthorization() {
        DispatchQueue.main.async { [weak self] in
            self?.manager.requestWhenInUseAuthorization()
        }
    }
}
