import Combine
import CoreLocation
import CoreWLAN
import Darwin
import Foundation
import ObjectiveC

struct HotspotDevice: Identifiable, Hashable {
    let id: String
    let name: String
}

enum HotspotFailure: LocalizedError {
    case unavailable, noDevice, timeout, wake, busy, location, radio, changed, unknownHome
    case noNetwork, security, association, verification

    var errorDescription: String? {
        switch self {
        case .unavailable: return "Instant Hotspot is unavailable on this macOS version. Use iPhone USB."
        case .noDevice: return "The selected iPhone is not nearby. Check Bluetooth and the Apple Account."
        case .timeout: return "The iPhone did not respond in time."
        case .wake: return "The iPhone did not offer a usable hotspot. Check Personal Hotspot."
        case .busy: return "Another Wi-Fi change is in progress."
        case .location: return "Allow Location access for LinkPulse to identify Wi-Fi networks."
        case .radio: return "Turn on Wi-Fi on this Mac."
        case .changed: return "The active Wi-Fi network changed during the request."
        case .unknownHome: return "Join and save your home Wi-Fi in macOS first."
        case .noNetwork: return "The requested Wi-Fi network is out of range or could not be scanned."
        case .security: return "Use WPA2/3 at home and WPA3 on iPhone. Disable Maximize Compatibility."
        case .association: return "macOS could not join the selected network."
        case .verification: return "The requested Wi-Fi association could not be verified."
        }
    }
}

// macOS exposes no public API to wake a nearby iPhone. Restrict this optional
// bridge to the signatures supported here. Never use a displayed name as a
// substitute for the device identifier supplied by the system.
// Protocol reference: github.com/LeeEunhyeong/AutoTether (MIT, 2026 Gold).
enum SharingBridge {
    typealias Reply = @convention(block) (AnyObject?, AnyObject?, UnsafeRawPointer?, UnsafeRawPointer?) -> Void
    typealias Request = @convention(c) (NSObject, Selector, NSObject, Reply) -> Void
    static let ask = NSSelectorFromString("enableHotspotForDevice:withCompletionHandler:")
    static let browse = NSSelectorFromString("startBrowsing")
    static let stop = NSSelectorFromString("stopBrowsing")
    static let delegate = NSSelectorFromString("setDelegate:")
    static let systemSession: NSObject.Type? = {
        guard dlopen("/System/Library/PrivateFrameworks/Sharing.framework/Sharing",
                     RTLD_LOCAL | RTLD_LAZY) != nil,
              let type = NSClassFromString("SFRemoteHotspotSession") as? NSObject.Type else { return nil }
        return type
    }()

    static func compatible(_ type: NSObject.Type) -> Bool {
        for (selector, encoding) in [(ask, "v32@0:8@16@?24"), (browse, "v16@0:8"),
                                     (stop, "v16@0:8"), (delegate, "v24@0:8@16")] {
            guard let method = class_getInstanceMethod(type, selector),
                  let value = method_getTypeEncoding(method),
                  String(cString: value) == encoding else { return false }
        }
        return true
    }

    static func setDelegate(_ value: NSObject?, on browser: NSObject) {
        typealias SetDelegate = @convention(c) (NSObject, Selector, NSObject?) -> Void
        let set = unsafeBitCast(browser.method(for: delegate), to: SetDelegate.self)
        set(browser, delegate, value)
    }

    static func setBrowsing(_ active: Bool, on browser: NSObject) {
        typealias Browse = @convention(c) (NSObject, Selector) -> Void
        let selector = active ? browse : stop
        let change = unsafeBitCast(browser.method(for: selector), to: Browse.self)
        change(browser, selector)
    }

    static func wake(_ phone: NSObject, on browser: NSObject,
                     completion: @escaping @Sendable (String?, String?) -> Void) {
        let invoke = unsafeBitCast(browser.method(for: ask), to: Request.self)
        invoke(browser, ask, phone) { first, second, _, _ in
            completion(first as? String, second as? String)
        }
    }

    static func property(_ name: String, on object: NSObject) -> AnyObject? {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(type(of: object), sel),
              let encoding = method_getTypeEncoding(method),
              String(cString: encoding) == "@16@0:8" else { return nil }
        return object.perform(sel)?.takeUnretainedValue()
    }

    static func describe(_ object: NSObject) -> HotspotDevice? {
        guard let name = property("deviceName", on: object) as? String, !name.isEmpty,
              let identifier = property("deviceIdentifier", on: object) else { return nil }
        let id: String
        switch identifier {
        case let string as String: id = string
        case let uuid as UUID: id = uuid.uuidString
        case let bytes as Data: id = bytes.base64EncodedString()
        default: return nil
        }
        return id.isEmpty ? nil : HotspotDevice(id: id, name: name)
    }
}

@MainActor
final class InstantHotspot: NSObject, ObservableObject {
    @Published private(set) var devices: [HotspotDevice] = []
    @Published private(set) var isJoining = false
    private let provider: () -> NSObject.Type?
    private lazy var browserType = provider().flatMap { SharingBridge.compatible($0) ? $0 : nil }
    var isAvailable: Bool { browserType != nil }
    private var session: NSObject?
    private var objects: [String: NSObject] = [:]
    private var operation: Task<String, Error>?
    private var pending: (token: UUID, response: CheckedContinuation<RadioJoin, Error>)?

    init(provider: @escaping () -> NSObject.Type? = { SharingBridge.systemSession }) {
        self.provider = provider
        super.init()
    }

    func start() {
        guard session == nil, let type = browserType else { return }
        let browser = type.init()
        session = browser
        SharingBridge.setDelegate(self, on: browser)
        SharingBridge.setBrowsing(true, on: browser)
    }

    func stop() {
        operation?.cancel()
        if let session {
            SharingBridge.setDelegate(nil, on: session)
            SharingBridge.setBrowsing(false, on: session)
        }
        session = nil
        objects.removeAll()
        devices = []
    }

    func currentSSID() -> String? { CWWiFiClient.shared().interface()?.ssid() }

    // Sharing hands out an immutable array of opaque device handles. Retain
    // them across the callback without reading their properties off-main.
    private struct DiscoveryEvent: @unchecked Sendable {
        let sender: NSObject
        let handles: [NSObject]
    }

    @objc(session:updatedFoundDevices:)
    nonisolated func receive(_ sender: NSObject, found: [NSObject]) {
        // Sharing may call back on its own queue. Ignore late replies after stop.
        let event = DiscoveryEvent(sender: sender, handles: found)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === event.sender else { return }
            var raw = [String: NSObject]()
            var options = [HotspotDevice]()
            for item in event.handles {
                guard let device = SharingBridge.describe(item), raw[device.id] == nil else { continue }
                raw[device.id] = item
                options.append(device)
            }
            self.objects = raw
            self.devices = options.sorted { $0.name < $1.name }
        }
    }

    private func finish(_ token: UUID, _ result: Result<RadioJoin, Error>) {
        guard let request = pending, request.token == token else { return }
        pending = nil
        request.response.resume(with: result)
    }

    private func wake(_ id: String) async throws -> RadioJoin {
        guard let session else { throw HotspotFailure.unavailable }
        // A phone may briefly disappear from discovery during a home recheck.
        // Wait only for this exact device to be advertised again.
        guard !id.isEmpty else { throw HotspotFailure.noDevice }
        for _ in 0..<12 {
            if objects[id] != nil { break }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try Task.checkCancellation()
        guard let phone = objects[id] else { throw HotspotFailure.noDevice }
        let token = UUID()
        let timeout = Task {
            try await Task.sleep(nanoseconds: 15_000_000_000)
            finish(token, .failure(HotspotFailure.timeout))
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { response in
                pending = (token, response)
                SharingBridge.wake(phone, on: session) { [weak self] first, second in
                    let result: Result<RadioJoin, Error>
                    if let ssid = first, RadioJoin.validSSID(ssid), let key = second, !key.isEmpty {
                        result = .success(.phone(ssid, key))
                    } else {
                        result = .failure(HotspotFailure.wake)
                    }
                    Task { @MainActor [weak self] in self?.finish(token, result) }
                }
            }
        }, onCancel: { [weak self] in
            Task { @MainActor in self?.finish(token, .failure(CancellationError())) }
        })
    }

    func joinPhone(id: String) async throws -> String {
        try await performJoin { try await self.wake(id) }
    }

    func joinHome(ssid: String) async throws {
        _ = try await performJoin { .home(ssid) }
    }

    private func performJoin(_ choose: @escaping @MainActor () async throws -> RadioJoin) async throws -> String {
        try Task.checkCancellation()
        guard !isJoining else { throw HotspotFailure.busy }
        guard CLLocationManager().authorizationStatus == .authorizedAlways else { throw HotspotFailure.location }
        guard let wifi = CWWiFiClient.shared().interface(), wifi.powerOn(),
              let name = wifi.interfaceName else { throw HotspotFailure.radio }
        let previous = wifi.ssidData()
        isJoining = true
        let work = Task {
            let target = try await choose()
            try Task.checkCancellation()
            return try await target.connect(interface: name, previous: previous)
        }
        operation = work
        defer { operation = nil; isJoining = false }
        return try await withTaskCancellationHandler(operation: { try await work.value },
                                                    onCancel: { work.cancel() })
    }
}

// Blocking CoreWLAN calls run off the main actor. Only a short-lived request
// holds the system response. Credentials never enter the process command line,
// preferences or diagnostic messages.
private enum RadioJoin: Sendable {
    case phone(String, String)
    case home(String)

    static func validSSID(_ ssid: String) -> Bool {
        (1...32).contains(ssid.utf8.count) && !ssid.contains("\0")
    }

    func connect(interface: String, previous: Data?) async throws -> String {
        guard let wifi = CWWiFiClient.shared().interface(withName: interface) else { throw HotspotFailure.radio }
        let ssid: String
        let key: String?
        switch self {
        case .phone(let network, let passphrase):
            ssid = network
            key = passphrase
        case .home(let network):
            ssid = network
            key = nil
            guard Self.validSSID(network), await Self.isSaved(network, on: wifi, interface: interface)
                else { throw HotspotFailure.unknownHome }
        }
        let bytes = Data(ssid.utf8)
        var target: CWNetwork?
        var refused = false
        for index in 0..<(key == nil ? 1 : 3) {
            if index > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            try Task.checkCancellation()
            guard let results = try? wifi.scanForNetworks(withName: ssid, includeHidden: true) else { continue }
            let matches = results.filter { $0.ssidData == bytes }
            let allowed = matches.filter {
                !$0.supportsSecurity(.none) && !$0.supportsSecurity(.WEP) &&
                ($0.supportsSecurity(.wpa3Personal) || (key == nil && $0.supportsSecurity(.wpa2Personal)))
            }
            if !matches.isEmpty && allowed.count != matches.count { refused = true; continue }
            if let best = allowed.max(by: { $0.rssiValue < $1.rssiValue }) { target = best; break }
        }
        guard let target else { throw refused ? HotspotFailure.security : HotspotFailure.noNetwork }
        try Task.checkCancellation()
        guard wifi.powerOn() else { throw HotspotFailure.radio }
        if let current = wifi.ssidData(), current != previous && current != bytes { throw HotspotFailure.changed }
        if let key {
            do { try wifi.associate(to: target, password: key) }
            catch { throw HotspotFailure.association }
        } else {
            _ = await ShellRunner.run(executable: "/usr/sbin/networksetup",
                                      arguments: ["-setairportnetwork", interface, ssid], timeout: 20)
        }
        // The helper's exit status alone is not evidence that the join succeeded.
        for _ in 0..<20 {
            if wifi.ssidData() == bytes {
                let security = wifi.security()
                let expected = target.bssid?.lowercased()
                let observed = wifi.bssid()?.lowercased()
                if key != nil, let expected, let observed, expected != observed { throw HotspotFailure.verification }
                if security == .wpa3Personal ||
                    (key == nil && (security == .wpa2Personal || security == .wpa3Transition)) {
                    try Task.checkCancellation()
                    return ssid
                }
                if security != .unknown {
                    if key != nil && observed != nil && expected == observed { wifi.disassociate() }
                    throw HotspotFailure.security
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw HotspotFailure.verification
    }

    private static func isSaved(_ ssid: String, on wifi: CWInterface, interface: String) async -> Bool {
        let profiles = wifi.configuration()?.networkProfiles.array as? [CWNetworkProfile] ?? []
        if profiles.contains(where: { $0.ssidData == Data(ssid.utf8) }) { return true }
        let list = await ShellRunner.run(executable: "/usr/sbin/networksetup",
                                         arguments: ["-listpreferredwirelessnetworks", interface], timeout: 5)
        return list.exitCode == 0 && list.stdout.split(separator: "\n").contains {
            $0.utf8.elementsEqual(("\t" + ssid).utf8)
        }
    }
}
