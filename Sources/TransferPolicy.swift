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
    var deviceID = ""
    var deviceName = ""
    var retryMinutes = 5
    func configured(home: String) -> Bool {
        enabled && !deviceID.isEmpty && !deviceName.isEmpty && !home.isEmpty &&
        home != deviceName && home != "<redacted>"
    }
}

extension AppSettings {
    var thresholdPolicy: Bool { routingPolicy == .preferHome && limits.active && speedtestIntervalSec > 0 }
    var transferBytes: Int { (speedtestSizeKB + InterfaceProber.uploadSizeKB(speedtestSizeKB)) * 1024 }
    var wirelessReady: Bool { routingPolicy == .preferHome && wireless.configured(home: homeWiFiSSID) }
    var lowSpeedReason: String {
        L10n(lang: language).t("Home Wi-Fi below speed limit twice", "Швидкість домашньої мережі двічі нижча за поріг")
    }
}

extension NetworkChannel {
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
            settings.homeWiFiSSID == home && phoneSSID != home && !phoneSSID.isEmpty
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
    func joinHome(ssid: String) async throws
}
extension InstantHotspot: HotspotRouting {}
