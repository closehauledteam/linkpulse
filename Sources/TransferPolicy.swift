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
    enum Result { case low, between, recovered, unknown }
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
        count = recent(now, settings) && result == value ? min(count + 1, 2) : 1
        date = now
        result = value
    }
    func confirms(_ value: Result, at now: Date, settings: AppSettings) -> Bool {
        result == value && count >= 2 && recent(now, settings)
    }
}

struct WirelessSettings: Codable, Equatable {
    var enabled = false
    var deviceID = HotspotDevice.savedNetworkID
    var deviceName = ""
    var retryMinutes = 5
    // The exact two SSID byte sequences the user selected. Never store a passphrase.
    var keychainNetworks: [Data]? = nil
    var usesSavedWiFi: Bool { deviceID == HotspotDevice.savedNetworkID }
    var needsDiscovery: Bool { enabled && !usesSavedWiFi }
    func configured(home: String) -> Bool {
        enabled && !deviceID.isEmpty && !deviceName.isEmpty && HotspotDevice.validSavedName(home) &&
        home != deviceName && (!usesSavedWiFi || HotspotDevice.validSavedName(deviceName))
    }
}

extension AppSettings {
    private var selectedNetworks: [Data] {
        [Data(homeWiFiSSID.utf8), Data(wireless.deviceName.utf8)]
    }

    var useWiFiKeychain: Bool {
        get { wirelessReady && wireless.usesSavedWiFi && wireless.keychainNetworks == selectedNetworks }
        set {
            wireless.keychainNetworks = newValue && wirelessReady && wireless.usesSavedWiFi
                ? selectedNetworks : nil
        }
    }

    var thresholdPolicy: Bool { routingPolicy == .preferHome && limits.active && speedtestIntervalSec > 0 }
    var transferBytes: Int { (speedtestSizeKB + InterfaceProber.uploadSizeKB(speedtestSizeKB)) * 1024 }
    var wirelessReady: Bool {
        backupMode != .device && routingPolicy == .preferHome && wireless.configured(home: homeWiFiSSID)
    }
    var browseHotspots: Bool { backupMode != .device && routingPolicy == .preferHome && wireless.needsDiscovery }
    func matchesBackupDevice(_ channel: NetworkChannel) -> Bool {
        guard !channel.isHomeWiFi else { return false }
        switch backupMode {
        case .wifi: return false
        case .automatic: return channel.isUSBPhone
        case .device:
            switch backupDevice {
            case "usb:iphone": return channel.kind == .iphoneUSB
            case "usb:android": return channel.kind == .androidUSB
            default: return !backupDevice.isEmpty && channel.policyKey == backupDevice
            }
        }
    }
    var lowSpeedReason: String {
        L10n(lang: language).t("Home Wi-Fi below speed limit twice", "Скорость основной сети дважды упала ниже порога")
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
        if settings.routingPolicy == .preferHome, isUSBPhone != other.isUSBPhone {
            return isUSBPhone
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
    func matches(_ settings: AppSettings) -> Bool {
        settings.wirelessReady && settings.wireless.deviceID == deviceID &&
            settings.homeWiFiSSID.utf8.elementsEqual(home.utf8) && phoneSSID != home && !phoneSSID.isEmpty &&
            (!settings.wireless.usesSavedWiFi || settings.wireless.deviceName.utf8.elementsEqual(phoneSSID.utf8))
    }
    func mayReturn(_ settings: AppSettings, ssid: String?, now: Date, mode: FailoverMode) -> Bool {
        matches(settings) && mode == .auto && ssid == phoneSSID && now >= nextCheck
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
