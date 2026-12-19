import Foundation

struct SpeedLimits: Codable, Equatable {
    var enabled = true
    var down: Double = 10
    var up: Double = 3
    var recoveryDown: Double = 15
    var recoveryUp: Double = 5

    var active: Bool { enabled && (down > 0 || up > 0) }
    mutating func normalize() {
        down = min(10_000, max(0, down))
        up = min(10_000, max(0, up))
        recoveryDown = min(10_000, max(down, recoveryDown))
        recoveryUp = min(10_000, max(up, recoveryUp))
    }

    // Only classify a transfer pair once. An unavailable measurement is not a zero.
    func classify(download: Double?, upload: Double?) -> SpeedEvidence.Result {
        guard active else { return .unknown }
        let d = Metric.valid(download)
        let u = Metric.valid(upload)
        if down > 0, let d, d > 0, d < down { return .low }
        if up > 0, let u, u > 0, u < up { return .low }
        if (down > 0 && (d ?? 0) <= 0) || (up > 0 && (u ?? 0) <= 0) { return .unknown }
        if (down == 0 || (d ?? 0) >= max(down, recoveryDown)) &&
           (up == 0 || (u ?? 0) >= max(up, recoveryUp)) { return .recovered }
        return .between
    }
}

struct SpeedEvidence: Equatable {
    enum Result {
        case low, between, recovered, unknown
        func requiredChecks(_ settings: AppSettings) -> Int {
            self == .low ? settings.failoverChecks : 2
        }
    }
    private(set) var result: Result = .unknown
    private(set) var count = 0
    private(set) var date: Date?
    func recent(_ now: Date, _ settings: AppSettings) -> Bool {
        guard let date else { return false }
        let age = now.timeIntervalSince(date)
        return age >= 0 && age <= max(60, 2 * Double(settings.speedtestIntervalSec))
    }
    mutating func record(_ value: Result, at now: Date, settings: AppSettings) {
        if let date, date >= now { return }
        count = recent(now, settings) && result == value ? min(count + 1, value.requiredChecks(settings)) : 1
        date = now
        result = value
    }
    func confirms(_ value: Result, at now: Date, settings: AppSettings) -> Bool {
        result == value && count >= value.requiredChecks(settings) && recent(now, settings)
    }
}

struct WirelessSettings: Codable, Equatable {
    var enabled = true
    var deviceID = HotspotDevice.savedNetworkID {
        didSet {
            if !oldValue.utf8.elementsEqual(deviceID.utf8) { keychainNetworks = nil }
        }
    }
    var deviceName = "" {
        didSet {
            if !oldValue.utf8.elementsEqual(deviceName.utf8) { keychainNetworks = nil }
        }
    }
    // The exact two SSID byte sequences the user selected. Never store a passphrase.
    var keychainNetworks: [Data]? = nil
    var usesSavedWiFi: Bool { deviceID == HotspotDevice.savedNetworkID }
    var needsDiscovery: Bool { enabled && !usesSavedWiFi }

    // SSIDs are byte sequences. Swift's ordinary String equality also accepts
    // canonically equivalent Unicode spellings, which can be distinct networks.
    func sameNetwork(as other: Self) -> Bool {
        deviceID.utf8.elementsEqual(other.deviceID.utf8) &&
            deviceName.utf8.elementsEqual(other.deviceName.utf8)
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sameNetwork(as: rhs) && lhs.enabled == rhs.enabled && lhs.keychainNetworks == rhs.keychainNetworks
    }
    func configured(home: String) -> Bool {
        enabled && !deviceID.isEmpty && !deviceName.isEmpty && HotspotDevice.validSavedName(home) &&
        !home.utf8.elementsEqual(deviceName.utf8) && (!usesSavedWiFi || HotspotDevice.validSavedName(deviceName))
    }
}

enum BackupTarget: Equatable, Identifiable, Codable {
    case device(String)
    case wifi(WirelessSettings)

    // Keep identity stable across edits to permissions and across list moves.
    var id: String {
        switch self {
        case .device(let key): return "device:" + Data(key.utf8).base64EncodedString()
        case .wifi(let config):
            if config.usesSavedWiFi { return "ssid:" + Data(config.deviceName.utf8).base64EncodedString() }
            return "hotspot:" + Data(config.deviceID.utf8).base64EncodedString()
        }
    }

    var wifiConfig: WirelessSettings? {
        if case .wifi(let config) = self { return config }
        return nil
    }

    func matches(_ channel: NetworkChannel) -> Bool {
        guard !channel.isHomeWiFi else { return false }
        switch self {
        case .wifi(let config):
            return config.enabled && channel.kind == .wifi && !config.deviceName.isEmpty &&
                channel.ssid?.utf8.elementsEqual(config.deviceName.utf8) == true
        case .device(let key):
            guard channel.kind != .wifi else { return false }
            switch key {
            case "usb:any": return channel.isUSBPhone
            case "usb:iphone": return channel.kind == .iphoneUSB
            case "usb:android": return channel.kind == .androidUSB
            default: return channel.policyKey.utf8.elementsEqual(key.utf8)
            }
        }
    }

    func label(_ l: L10n) -> String {
        switch self {
        case .wifi(let config): return config.deviceName
        case .device("usb:any"): return l.t("Phone via USB", "Телефон по USB")
        case .device("usb:iphone"): return "iPhone USB"
        case .device("usb:android"): return "Android USB"
        case .device(let key): return key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? key
        }
    }
}

extension AppSettings {
    var hasDeviceBackups: Bool { backups.contains { $0.wifiConfig == nil } }
    var wifiBackups: [WirelessSettings] { backups.compactMap(\.wifiConfig) }

    func canAdd(_ target: BackupTarget) -> Bool {
        guard !backups.contains(where: { $0.id == target.id }) else { return false }
        switch target {
        case .wifi(let config):
            return config.enabled && !config.deviceID.isEmpty && !config.deviceName.isEmpty &&
                (!config.usesSavedWiFi || HotspotDevice.validSavedName(config.deviceName)) &&
                !config.deviceName.utf8.elementsEqual(homeWiFiSSID.utf8) &&
                !wifiBackups.contains { $0.deviceName.utf8.elementsEqual(config.deviceName.utf8) }
        case .device("usb:any"):
            return !backups.contains(.device("usb:iphone")) && !backups.contains(.device("usb:android"))
        case .device("usb:iphone"), .device("usb:android"):
            return !backups.contains(.device("usb:any"))
        case .device(let key):
            return (key.hasPrefix("svc:") && key.utf8.count > 4) || (key.hasPrefix("if:") && key.utf8.count > 3)
        }
    }

    func backupRank(_ channel: NetworkChannel) -> Int? {
        backups.firstIndex { $0.matches(channel) }
    }
    func matchesBackupDevice(_ channel: NetworkChannel) -> Bool {
        channel.kind != .wifi && backupRank(channel) != nil
    }

    private func keychainPair(_ config: WirelessSettings) -> [Data] {
        [Data(homeWiFiSSID.utf8), Data(config.deviceName.utf8)]
    }
    func allowsKeychain(for config: WirelessSettings) -> Bool {
        guard routingPolicy == .preferHome, config.usesSavedWiFi, config.configured(home: homeWiFiSSID) else { return false }
        return wifiBackups.contains {
            $0.enabled && $0.sameNetwork(as: config) && $0.keychainNetworks == keychainPair(config)
        }
    }
    mutating func setKeychain(_ enabled: Bool, for config: WirelessSettings) {
        guard let i = backups.firstIndex(where: { $0.wifiConfig?.sameNetwork(as: config) == true }),
              var current = backups[i].wifiConfig else { return }
        let allowed = enabled && routingPolicy == .preferHome && current.usesSavedWiFi && current.configured(home: homeWiFiSSID)
        current.keychainNetworks = allowed ? keychainPair(current) : nil
        backups[i] = .wifi(current)
    }

    var thresholdPolicy: Bool { routingPolicy == .preferHome && limits.active && speedtestIntervalSec > 0 }
    var transferBytes: Int { (speedtestSizeKB + InterfaceProber.uploadSizeKB(speedtestSizeKB)) * 1024 }
    var wirelessReady: Bool {
        routingPolicy == .preferHome && wifiBackups.contains { $0.configured(home: homeWiFiSSID) }
    }
    var browseHotspots: Bool { routingPolicy == .preferHome && wifiBackups.contains(where: \.needsDiscovery) }
    var lowSpeedReason: String {
        L10n(lang: language).t("Speed below threshold", "Скорость ниже порога")
    }
}

extension NetworkChannel {
    var isUSBPhone: Bool { kind == .iphoneUSB || kind == .androidUSB }

    func usableBackup(at now: Date, settings: AppSettings, allowSlowHome: Bool = false) -> Bool {
        isSwitchable && httpOK && status != .offline && effectiveLoss < settings.emergencyLossThresholdPct &&
            settings.links[policyKey]?.allowAutomatic != false &&
            ((allowSlowHome && isHomeWiFi) || !(transferEvidence.recent(now, settings) && transferEvidence.result == .low))
    }

    func preferredBackup(over other: NetworkChannel, settings: AppSettings) -> Bool {
        if settings.routingPolicy == .preferHome {
            let mine = settings.backupRank(self) ?? Int.max
            let theirs = settings.backupRank(other) ?? Int.max
            if mine != theirs { return mine < theirs }
        }
        let ownPriority = settings.links[policyKey]?.priority ?? 0
        let otherPriority = settings.links[other.policyKey]?.priority ?? 0
        return ownPriority == otherPriority ? score > other.score : ownPriority > otherPriority
    }

    func healthyForReturn(_ settings: AppSettings) -> Bool {
        httpOK && effectiveLoss <= 2 && (avgPingMs ?? ttfbMs ?? 999) < (icmpUnavailable ? 600 : 150)
    }
    func limitedHome(_ settings: AppSettings) -> Bool {
        isHomeWiFi && settings.thresholdPolicy && settings.links[policyKey]?.automaticTests != false
    }
    func needsBackup(at now: Date, settings: AppSettings) -> Bool {
        limitedHome(settings) && transferEvidence.confirms(.low, at: now, settings: settings)
    }
}

// One Wi-Fi radio cannot verify the other SSID without leaving the hotspot.
// Only a session initiated here can schedule an automatic return to home.
struct WirelessSession: Equatable {
    var phoneSSID: String
    var deviceID: String
    var home: String
    var nextCheck: Date
    func configuration(in settings: AppSettings) -> WirelessSettings? {
        guard settings.routingPolicy == .preferHome, settings.homeWiFiSSID.utf8.elementsEqual(home.utf8),
              !phoneSSID.isEmpty, !phoneSSID.utf8.elementsEqual(home.utf8) else { return nil }
        return settings.wifiBackups.first {
            $0.configured(home: home) && $0.deviceID.utf8.elementsEqual(deviceID.utf8) &&
                (!$0.usesSavedWiFi || $0.deviceName.utf8.elementsEqual(phoneSSID.utf8))
        }
    }
    func matches(_ settings: AppSettings) -> Bool { configuration(in: settings) != nil }
    func mayReturn(_ settings: AppSettings, ssid: String?, now: Date, mode: FailoverMode) -> Bool {
        matches(settings) && mode == .auto && ssid?.utf8.elementsEqual(phoneSSID.utf8) == true && now >= nextCheck
    }
}

@MainActor
protocol HotspotRouting: AnyObject {
    var devices: [HotspotDevice] { get }
    func currentSSID() -> String?
    func joinPhone(id: String) async throws -> String
    func joinSavedPhone(ssid: String, useKeychain: Bool) async throws -> String
    func verifyBackup(home: String, backup: String) async throws
    func joinHome(ssid: String, useKeychain: Bool) async throws
}
extension InstantHotspot: HotspotRouting {
    func verifyBackup(home: String, backup: String) async throws {
        try await Self.checkBackup(home: home, backup: backup)
    }
}
