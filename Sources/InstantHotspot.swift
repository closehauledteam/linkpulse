import Combine
import CoreLocation
import CoreWLAN
import Darwin
import Foundation
import ObjectiveC
import Security

// Swift String equality normalizes Unicode. Two visually identical network
// names can be different SSIDs, even in the same list of saved profiles.
enum WiFiSSID {
    static func same(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func uniqueNames(_ names: [String]) -> [String] {
        var seen = Set<Data>()
        return names.filter { seen.insert(Data($0.utf8)).inserted }
    }
}

struct HotspotDevice: Identifiable, Hashable {
    let id: String
    let name: String

    // This selection names a saved Wi-Fi network, not an Apple device.
    static let savedNetworkID = "linkpulse:saved-wifi:v1"
    static func validSavedName(_ name: String) -> Bool {
        let visible = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...32).contains(name.utf8.count) && !visible.isEmpty &&
            visible.lowercased() != "<redacted>" && !name.hasPrefix("-") &&
            !name.unicodeScalars.contains { $0.properties.generalCategory == .control ||
                CharacterSet.newlines.contains($0) }
    }
}

enum HotspotFailure: LocalizedError {
    case unavailable, noDevice, timeout, wake, busy, location, radio, changed, unknownHome
    case unknownPhone, sameNetwork, scan, noNetwork, security, instantSecurity, association, verification
    case noRoute, noInternet, slowHome
    case keychainMissing, keychainDenied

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
        case .unknownPhone: return "Join and save the backup Wi-Fi network once in macOS."
        case .sameNetwork: return "Choose different primary and backup networks."
        case .scan: return "macOS could not scan for Wi-Fi networks."
        case .noNetwork: return "The Wi-Fi network is out of range."
        case .security: return "Use a network secured with WPA2 or WPA3 Personal."
        case .instantSecurity: return "Instant Hotspot requires WPA3. Disable Maximize Compatibility."
        case .association: return "Mac could not join this Wi-Fi. Connect once in the Wi-Fi menu and check the password."
        case .verification: return "Mac could not verify the Wi-Fi network or its security."
        case .noRoute: return "Wi-Fi connected, but the Mac did not get an IPv4 address or a working route."
        case .noInternet: return "Wi-Fi connected, but the internet check failed."
        case .slowHome: return "Primary Wi-Fi has not passed the speed check yet."
        case .keychainMissing: return "No saved Wi-Fi password was found. Join this network once in macOS and save the password."
        case .keychainDenied: return "Keychain access was not granted. Click Check to retry."
        }
    }

    func message(_ l: L10n) -> String {
        guard l.lang == .ru else { return localizedDescription }
        switch self {
        case .unavailable: return "Instant Hotspot недоступен. Выбери сеть Wi-Fi по имени."
        case .noDevice: return "iPhone не найден. Проверь Bluetooth и Аккаунт Apple."
        case .timeout: return "iPhone не ответил вовремя."
        case .wake: return "Проверь, включён ли режим модема на iPhone."
        case .busy: return "Уже идёт переключение сети."
        case .location: return "Чтобы распознавать сети Wi-Fi, нужен доступ к геолокации."
        case .radio: return "Включи Wi-Fi на Mac."
        case .changed: return "Сеть изменилась во время проверки."
        case .unknownHome: return "Сначала сохрани основную сеть Wi-Fi на Mac."
        case .unknownPhone: return "Сначала сохрани резервную сеть Wi-Fi на Mac."
        case .sameNetwork: return "Выбери разные сети для основного и резервного подключения."
        case .scan: return "Не удалось выполнить поиск сетей Wi-Fi."
        case .noNetwork: return "Mac не видит эту сеть Wi-Fi."
        case .security: return "Нужна сеть с защитой WPA2 или WPA3 Personal."
        case .instantSecurity: return "Для Instant Hotspot нужен WPA3. Выключи «Максимальную совместимость»."
        case .association: return "Mac не подключился к сети. Выбери её в меню Wi-Fi и проверь пароль."
        case .verification: return "Mac не смог подтвердить имя или защиту сети Wi-Fi."
        case .noRoute: return "Wi-Fi подключён, но Mac не получил IPv4-адрес или маршрут в интернет."
        case .noInternet: return "Wi-Fi подключён, но проверка интернета не прошла."
        case .slowHome: return "Основная сеть пока не прошла проверку скорости."
        case .keychainMissing: return "Пароль Wi-Fi не найден. Подключись к сети в macOS и сохрани пароль."
        case .keychainDenied: return "Нет доступа к Связке ключей. Нажми «Проверить», чтобы повторить."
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
        return id.isEmpty || id == HotspotDevice.savedNetworkID ? nil : HotspotDevice(id: id, name: name)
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

    func joinSavedPhone(ssid: String, useKeychain: Bool) async throws -> String {
        guard HotspotDevice.validSavedName(ssid) else { throw HotspotFailure.unknownPhone }
        return try await performJoin { .saved(ssid, .unknownPhone, useKeychain) }
    }

    // This checks readiness only. It never requests access or joins a network.
    static func checkBackup(home: String, backup: String) async throws {
        try Task.checkCancellation()
        guard CLLocationManager().authorizationStatus == .authorizedAlways else { throw HotspotFailure.location }
        try await RadioJoin.checkBackup(home: home, backup: backup)
    }

    func joinHome(ssid: String, useKeychain: Bool) async throws {
        guard HotspotDevice.validSavedName(ssid) else { throw HotspotFailure.unknownHome }
        _ = try await performJoin { .saved(ssid, .unknownHome, useKeychain) }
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
    case saved(String, HotspotFailure, Bool)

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
        case .saved(let network, let missing, _):
            ssid = network
            key = nil
            guard try await Self.isSaved(network, on: wifi, interface: interface) else { throw missing }
        }
        let bytes = Data(ssid.utf8)
        let target = try await Self.scan(ssid, on: wifi, instant: key != nil, attempts: key == nil ? 2 : 3)
        try Task.checkCancellation()
        guard wifi.powerOn() else { throw HotspotFailure.radio }
        let current = wifi.ssidData()
        guard current == previous || current == bytes else { throw HotspotFailure.changed }
        if let key {
            do { try wifi.associate(to: target, password: key) }
            catch { throw HotspotFailure.association }
        } else if case .saved(_, _, true) = self {
            try Self.joinUsingKeychain(target, on: wifi, ssid: bytes, previous: previous)
        } else {
            // Without explicit consent, let macOS attempt the saved profile.
            let result = await ShellRunner.run(executable: "/usr/sbin/networksetup",
                                               arguments: ["-setairportnetwork", interface, ssid], timeout: 20)
            if result.exitCode != 0 && wifi.ssidData() != bytes {
                try Task.checkCancellation()
                throw HotspotFailure.association
            }
        }
        // The helper's exit status alone is not evidence that the join succeeded.
        var sawTarget = false
        for _ in 0..<48 {
            try Task.checkCancellation()
            guard wifi.powerOn() else { throw HotspotFailure.radio }
            let active = wifi.ssidData()
            if active == bytes {
                sawTarget = true
                let security = wifi.security()
                let expected = target.bssid?.lowercased()
                let observed = wifi.bssid()?.lowercased()
                if security == .wpa3Personal ||
                    (key == nil && (security == .wpa2Personal || security == .wpa3Transition)) {
                    if key != nil, let expected, let observed, expected != observed { throw HotspotFailure.verification }
                    try Task.checkCancellation()
                    return ssid
                }
                if security != .unknown {
                    if previous != bytes && wifi.ssidData() == bytes { wifi.disassociate() }
                    throw key == nil ? HotspotFailure.security : HotspotFailure.instantSecurity
                }
            } else if let active, active != previous {
                throw HotspotFailure.changed
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw sawTarget ? HotspotFailure.verification : HotspotFailure.association
    }

    // Called only during a join, after exact profile, SSID and security checks.
    // The secret stays in this synchronous scope. No logging or shell arguments.
    private static func joinUsingKeychain(_ target: CWNetwork, on wifi: CWInterface,
                                          ssid: Data, previous: Data?) throws {
        guard target.ssidData == ssid else { throw HotspotFailure.changed }
        try autoreleasepool {
            var password: NSString?
            var status = CWKeychainFindWiFiPassword(.system, ssid, &password)
            if status == errSecItemNotFound {
                try Task.checkCancellation()
                status = CWKeychainFindWiFiPassword(.user, ssid, &password)
            }
            if status == errSecItemNotFound { throw HotspotFailure.keychainMissing }
            guard status == errSecSuccess, let password, password.length > 0 else {
                throw HotspotFailure.keychainDenied
            }
            try Task.checkCancellation()
            guard wifi.powerOn() else { throw HotspotFailure.radio }
            let current = wifi.ssidData()
            if current == ssid { return }
            guard current == previous else { throw HotspotFailure.changed }
            do { try wifi.associate(to: target, password: password as String) }
            catch { throw HotspotFailure.association }
        }
    }

    // CoreWLAN scans are synchronous. Keep the whole check off the main actor,
    // including the preferred network lookup. No CWNetwork leaves this task.
    #if compiler(>=6.2)
    @concurrent
    #endif
    static func checkBackup(home: String, backup: String) async throws {
        try Task.checkCancellation()
        guard HotspotDevice.validSavedName(home) else { throw HotspotFailure.unknownHome }
        guard HotspotDevice.validSavedName(backup) else { throw HotspotFailure.unknownPhone }
        guard !WiFiSSID.same(home, backup) else { throw HotspotFailure.sameNetwork }
        guard let wifi = CWWiFiClient.shared().interface(), wifi.powerOn(),
              let name = wifi.interfaceName else { throw HotspotFailure.radio }
        guard try await isSaved(home, on: wifi, interface: name) else { throw HotspotFailure.unknownHome }
        guard try await isSaved(backup, on: wifi, interface: name) else { throw HotspotFailure.unknownPhone }
        _ = try await scan(backup, on: wifi, instant: false, attempts: 1)
    }

    private static func scan(_ ssid: String, on wifi: CWInterface, instant: Bool,
                             attempts: Int) async throws -> CWNetwork {
        let bytes = Data(ssid.utf8)
        var failure = HotspotFailure.scan
        for index in 0..<attempts {
            if index > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            try Task.checkCancellation()
            let results = try? wifi.scanForNetworks(withName: ssid, includeHidden: true)
            try Task.checkCancellation()
            guard wifi.powerOn() else { throw HotspotFailure.radio }
            guard let results else { continue }
            let matches = results.filter { $0.ssidData == bytes }
            guard !matches.isEmpty else { failure = .noNetwork; continue }
            // networksetup selects by SSID. Refuse ambiguous scans even when
            // the strongest signal belongs to a protected access point.
            guard matches.allSatisfy({
                !$0.supportsSecurity(.none) && !$0.supportsSecurity(.WEP) &&
                ($0.supportsSecurity(.wpa3Personal) || (!instant &&
                    ($0.supportsSecurity(.wpa2Personal) || $0.supportsSecurity(.wpa3Transition))))
            }) else { throw instant ? HotspotFailure.instantSecurity : HotspotFailure.security }
            if let best = matches.max(by: { $0.rssiValue < $1.rssiValue }) { return best }
        }
        throw failure
    }

    private static func isSaved(_ ssid: String, on wifi: CWInterface, interface: String) async throws -> Bool {
        let bytes = Data(ssid.utf8)
        let profiles = wifi.configuration()?.networkProfiles.compactMap { $0 as? CWNetworkProfile } ?? []
        let matches = profiles.filter { ($0.ssidData ?? $0.ssid.map { Data($0.utf8) }) == bytes }
        if !matches.isEmpty {
            guard matches.allSatisfy({ $0.security != .none && $0.security != .WEP &&
                                       $0.security != .dynamicWEP }) else { throw HotspotFailure.security }
            return true
        }
        // Some macOS releases omit profiles from CoreWLAN. Only accept an
        // exact, indented entry, never a partial match or a diagnostic line.
        let list = await ShellRunner.run(executable: "/usr/sbin/networksetup",
                                         arguments: ["-listpreferredwirelessnetworks", interface], timeout: 5)
        try Task.checkCancellation()
        return !list.timedOut && list.exitCode == 0 && list.stdout.split(whereSeparator: \.isNewline).contains {
            $0.utf8.elementsEqual(("\t" + ssid).utf8) || $0.utf8.elementsEqual(("    " + ssid).utf8)
        }
    }
}
