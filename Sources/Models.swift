import Foundation

enum ElapsedTime {
    static func format(since: Date, now: Date) -> String {
        let elapsed = now.timeIntervalSince(since)
        guard elapsed.isFinite, elapsed < Double(Int.max / 2) else { return "—" }
        let seconds = Int(max(0, elapsed))
        if seconds >= 3600 {
            return String(format: "%lld:%02lld:%02lld", Int64(seconds / 3600), Int64((seconds / 60) % 60), Int64(seconds % 60))
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

enum RelativeTime {
    static func formatAgo(since: Date, now: Date, l10n: L10n) -> String {
        let elapsed = now.timeIntervalSince(since)
        guard elapsed.isFinite, elapsed < Double(Int.max / 2) else { return "—" }
        let seconds = Int(max(0, elapsed))
        if seconds < 60 {
            return l10n.t("\(seconds)s ago", "\(seconds) с назад")
        }
        if seconds < 3600 {
            let m = seconds / 60
            return l10n.t("\(m)m ago", "\(m) мин назад")
        }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        if m == 0 {
            return l10n.t("\(h)h ago", "\(h) ч назад")
        }
        return l10n.t("\(h)h \(m)m ago", "\(h) ч \(m) мин назад")
    }

    static func formatUntil(_ target: Date, now: Date, l10n: L10n) -> String {
        let remaining = target.timeIntervalSince(now)
        guard remaining.isFinite, remaining < Double(Int.max / 2) else { return "—" }
        let seconds = Int(max(0, remaining))
        if seconds < 60 {
            return l10n.t("in \(seconds)s", "через \(seconds) с")
        }
        if seconds < 3600 {
            let m = seconds / 60
            return l10n.t("in \(m)m", "через \(m) мин")
        }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        if m == 0 {
            return l10n.t("in \(h)h", "через \(h) ч")
        }
        return l10n.t("in \(h)h \(m)m", "через \(h) ч \(m) мин")
    }
}

public enum ChannelKind: String, Codable, Equatable {
    case wifi
    case iphoneUSB
    case androidUSB
    case ethernet
    case bluetooth
    case other

    public var systemImage: String {
        switch self {
        case .wifi: return "wifi"
        case .iphoneUSB: return "iphone"
        case .androidUSB: return "cable.connector"
        case .ethernet: return "network"
        case .bluetooth: return "antenna.radiowaves.left.and.right"
        case .other: return "waveform.path.ecg"
        }
    }

    public var defaultShortLabel: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .iphoneUSB: return "iPhone"
        case .androidUSB: return "Android"
        case .ethernet: return "Ethernet"
        case .bluetooth: return "Bluetooth"
        case .other: return "Network"
        }
    }
}

public enum ChannelStatus: String, Codable, Equatable {
    case healthy
    case degraded
    case offline
    case probing

    public var label: String {
        switch self {
        case .healthy: return "Excellent"
        case .degraded: return "Weak"
        case .offline: return "Offline"
        case .probing: return "Probing"
        }
    }
}

public struct ProbeSample: Identifiable, Codable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let avgPingMs: Double?
    public let jitterMs: Double?
    public let packetLossPct: Double
    public let httpOK: Bool
    public let ttfbMs: Double?
    public let speedMbps: Double?
    public let score: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        avgPingMs: Double?,
        jitterMs: Double?,
        packetLossPct: Double,
        httpOK: Bool,
        ttfbMs: Double?,
        speedMbps: Double?,
        score: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.avgPingMs = avgPingMs
        self.jitterMs = jitterMs
        self.packetLossPct = packetLossPct
        self.httpOK = httpOK
        self.ttfbMs = ttfbMs
        self.speedMbps = speedMbps
        self.score = score
    }
}

public struct NetworkChannel: Identifiable, Equatable {
    public var id: String { interfaceName }
    public let interfaceName: String
    public let serviceName: String?
    public let ipAddress: String
    public let gateway: String?
    public let ssid: String?
    public let kind: ChannelKind
    public var customName: String?
    public var isActive: Bool
    public var isHomeWiFi: Bool
    public var status: ChannelStatus
    public var score: Int
    public var avgPingMs: Double?
    public var jitterMs: Double?
    public var packetLossPct: Double
    public var httpOK: Bool
    public var ttfbMs: Double?
    public var speedMbps: Double?
    public var lastSpeedTestAt: Date?
    public var lastProbeAt: Date?
    public var history: [ProbeSample]
    public var speedHistory: [ChartPoint] = []

    // A return to the same SSID must not accept a download from an older connection.
    public var uploadMbps: Double? = nil
    public var lastUploadTestAt: Date? = nil
    var transferEvidence = SpeedEvidence()
    var connectionID = UUID()
    func matches(_ item: DiscoveredInterface) -> Bool {
        kind == item.kind && interfaceName == item.interfaceName && ipAddress == item.ipAddress &&
            serviceName == item.serviceName && gateway == item.gateway &&
            ssid.map { Data($0.utf8) } == item.ssid.map { Data($0.utf8) }
    }

    public var displayName: String {
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if kind == .wifi, let ssid = ssid, !ssid.isEmpty {
            return ssid
        }
        if let serviceName = serviceName, !serviceName.isEmpty {
            return serviceName
        }
        if kind == .androidUSB {
            return "Android USB (\(interfaceName))"
        }
        return interfaceName
    }

    /// The actual SSID wins over an alias, especially on a single Wi-Fi radio.
    var connectionName: String {
        if kind == .wifi {
            guard let ssid, !ssid.isEmpty, ssid != "<redacted>" else { return "Wi-Fi" }
            return ssid
        }
        if kind == .iphoneUSB { return "iPhone USB" }
        if kind == .androidUSB { return "Android USB" }
        return displayName
    }

    public var menuBarShortName: String {
        MenuBarState.shortName(connectionName)
    }

    public var policyKey: String {
        Self.key(interfaceName: interfaceName, serviceName: serviceName, ssid: ssid)
    }

    static func key(interfaceName: String, serviceName: String?, ssid: String?) -> String {
        if let name = ssid, !name.isEmpty { return "ssid:" + name }
        if let service = serviceName, !service.isEmpty { return "svc:" + service }
        return "if:" + interfaceName
    }

    public var icmpUnavailable: Bool { httpOK && avgPingMs == nil && packetLossPct >= 99.9 }
    public var effectiveLoss: Double { icmpUnavailable ? 0 : packetLossPct }
    public var isSwitchable: Bool {
        if serviceName != nil { return true }
        return gateway != nil
    }
}

public enum FailoverMode: String, Codable, CaseIterable, Identifiable {
    case auto = "Auto"
    case locked = "Lock"
    case paused = "Pause"

    public var id: String { rawValue }
}

public enum SpeedtestIntervalOption: Int, Codable, CaseIterable, Identifiable {
    case fifteenSeconds = 15
    case thirtySeconds = 30
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300
    case manualOnly = 0

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .fifteenSeconds: return "15 s"
        case .thirtySeconds: return "30 s"
        case .oneMinute: return "1 min"
        case .twoMinutes: return "2 min"
        case .fiveMinutes: return "5 min"
        case .manualOnly: return "Manual"
        }
    }
}

public struct SwitchEvent: Identifiable, Codable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let fromName: String
    public let toName: String
    public let reason: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), fromName: String, toName: String, reason: String) {
        self.id = id
        self.timestamp = timestamp
        self.fromName = fromName
        self.toName = toName
        self.reason = reason
    }
}

public struct ChartPoint: Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let value: Double

    public init(id: UUID = UUID(), timestamp: Date, value: Double) {
        self.id = id
        self.timestamp = timestamp
        self.value = value
    }
}

public enum SettingsPreset: String, CaseIterable, Identifiable {
    case eco = "Eco"
    case balanced = "Balanced"
    case max = "Max"

    public var id: String { rawValue }
}

public enum MenuMetric: String, Codable {
    case automatic, score, latency, connection, minimal, combined
}

public enum RoutingPolicy: String, Codable, CaseIterable {
    case preferHome, bestQuality, failoverOnly
}

public struct LinkPolicy: Codable, Equatable {
    public var allowAutomatic = true
    public var automaticTests = true
    public var dailyMiB = 0
    public var priority = 0
}

public struct AppSettings: Codable, Equatable {
    var limits = SpeedLimits()
    var backups: [BackupTarget] = [.device("usb:any")]
    var retryMinutes = 5
    // Consecutive failures of the same kind before leaving the current link.
    // Recovery has its own criteria, independent of this setting.
    var failoverChecks = 2
    var showOverflowButton = true
    // Read the previous settings format only. New saves contain the ordered list.
    private enum LegacyKeys: String, CodingKey { case backupMode, backupDevice, wireless, retryMinutes }

    public var saveHistory = true
    public var enableRouteDiagnostics = false
    public var menuMetric: MenuMetric = .automatic
    public var routingPolicy: RoutingPolicy = .preferHome
    public var links: [String: LinkPolicy] = [:]
    public var language: AppLanguage
    public var homeWiFiSSID: String {
        didSet {
            guard !oldValue.utf8.elementsEqual(homeWiFiSSID.utf8) else { return }
            for i in backups.indices {
                guard var config = backups[i].wifiConfig, config.keychainNetworks != nil else { continue }
                config.keychainNetworks = nil
                backups[i] = .wifi(config)
            }
        }
    }
    public var speedtestIntervalSec: Int
    public var speedtestSizeKB: Int
    public var pingIntervalSec: Int
    public var pingPacketCount: Int
    public var pingTargetHost: String
    public var adaptiveBackupProbing: Bool
    public var compactMenuBar: Bool
    public var emergencyLossThresholdPct: Double
    public var smartUpgradeScoreDelta: Int
    public var antiFlapCooldownSec: TimeInterval
    public var customNamesByKey: [String: String]
    public var manualHomeInterfaces: [String]

    public static let `default` = AppSettings(
        language: .en,
        homeWiFiSSID: "",
        speedtestIntervalSec: 30,
        speedtestSizeKB: 512,
        pingIntervalSec: 5,
        pingPacketCount: 4,
        pingTargetHost: "1.1.1.1",
        adaptiveBackupProbing: true,
        compactMenuBar: false,
        emergencyLossThresholdPct: 20.0,
        smartUpgradeScoreDelta: 20,
        antiFlapCooldownSec: 45.0,
        customNamesByKey: [:],
        manualHomeInterfaces: []
    )

    public init(
        language: AppLanguage = .en,
        homeWiFiSSID: String,
        speedtestIntervalSec: Int,
        speedtestSizeKB: Int = 512,
        pingIntervalSec: Int = 5,
        pingPacketCount: Int = 4,
        pingTargetHost: String = "1.1.1.1",
        adaptiveBackupProbing: Bool = true,
        compactMenuBar: Bool,
        emergencyLossThresholdPct: Double,
        smartUpgradeScoreDelta: Int,
        antiFlapCooldownSec: TimeInterval,
        customNamesByKey: [String: String],
        manualHomeInterfaces: [String]
    ) {
        self.language = language
        self.homeWiFiSSID = homeWiFiSSID
        self.speedtestIntervalSec = speedtestIntervalSec
        self.speedtestSizeKB = speedtestSizeKB
        self.pingIntervalSec = pingIntervalSec
        self.pingPacketCount = pingPacketCount
        self.pingTargetHost = pingTargetHost
        self.adaptiveBackupProbing = adaptiveBackupProbing
        self.compactMenuBar = compactMenuBar
        self.emergencyLossThresholdPct = emergencyLossThresholdPct
        self.smartUpgradeScoreDelta = smartUpgradeScoreDelta
        self.antiFlapCooldownSec = antiFlapCooldownSec
        self.customNamesByKey = customNamesByKey
        self.manualHomeInterfaces = manualHomeInterfaces
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppSettings.default
        let checks = try c.decodeIfPresent(Int.self, forKey: .failoverChecks) ?? d.failoverChecks
        failoverChecks = min(5, max(1, checks))
        showOverflowButton = try c.decodeIfPresent(Bool.self, forKey: .showOverflowButton) ?? d.showOverflowButton
        limits = try c.decodeIfPresent(SpeedLimits.self, forKey: .limits) ?? SpeedLimits()
        limits.normalize()
        saveHistory = try c.decodeIfPresent(Bool.self, forKey: .saveHistory) ?? true
        enableRouteDiagnostics = try c.decodeIfPresent(Bool.self, forKey: .enableRouteDiagnostics) ?? false
        menuMetric = try c.decodeIfPresent(MenuMetric.self, forKey: .menuMetric) ?? .automatic
        routingPolicy = try c.decodeIfPresent(RoutingPolicy.self, forKey: .routingPolicy) ?? .preferHome
        links = try c.decodeIfPresent([String: LinkPolicy].self, forKey: .links) ?? [:]
        self.language = try c.decodeIfPresent(AppLanguage.self, forKey: .language) ?? d.language
        self.homeWiFiSSID = try c.decodeIfPresent(String.self, forKey: .homeWiFiSSID) ?? d.homeWiFiSSID
        self.speedtestIntervalSec = try c.decodeIfPresent(Int.self, forKey: .speedtestIntervalSec) ?? d.speedtestIntervalSec
        self.speedtestSizeKB = try c.decodeIfPresent(Int.self, forKey: .speedtestSizeKB) ?? d.speedtestSizeKB
        self.pingIntervalSec = try c.decodeIfPresent(Int.self, forKey: .pingIntervalSec) ?? d.pingIntervalSec
        self.pingPacketCount = try c.decodeIfPresent(Int.self, forKey: .pingPacketCount) ?? d.pingPacketCount
        self.pingTargetHost = try c.decodeIfPresent(String.self, forKey: .pingTargetHost) ?? d.pingTargetHost
        self.adaptiveBackupProbing = try c.decodeIfPresent(Bool.self, forKey: .adaptiveBackupProbing) ?? d.adaptiveBackupProbing
        self.compactMenuBar = try c.decodeIfPresent(Bool.self, forKey: .compactMenuBar) ?? d.compactMenuBar
        self.emergencyLossThresholdPct = try c.decodeIfPresent(Double.self, forKey: .emergencyLossThresholdPct) ?? d.emergencyLossThresholdPct
        self.smartUpgradeScoreDelta = try c.decodeIfPresent(Int.self, forKey: .smartUpgradeScoreDelta) ?? d.smartUpgradeScoreDelta
        self.antiFlapCooldownSec = try c.decodeIfPresent(TimeInterval.self, forKey: .antiFlapCooldownSec) ?? d.antiFlapCooldownSec
        self.customNamesByKey = try c.decodeIfPresent([String: String].self, forKey: .customNamesByKey) ?? d.customNamesByKey
        self.manualHomeInterfaces = try c.decodeIfPresent([String].self, forKey: .manualHomeInterfaces) ?? d.manualHomeInterfaces
        let targets: [BackupTarget]
        if c.contains(.backups) {
            // An empty list means no automatic backups, even if stale legacy keys are present.
            targets = try c.decodeIfPresent([BackupTarget].self, forKey: .backups) ?? []
            retryMinutes = try c.decodeIfPresent(Int.self, forKey: .retryMinutes) ?? d.retryMinutes
        } else {
            let legacy = try decoder.container(keyedBy: LegacyKeys.self)
            let previous = try legacy.decodeIfPresent(WirelessSettings.self, forKey: .wireless)
            if previous != nil {
                let wireless = try legacy.nestedContainer(keyedBy: LegacyKeys.self, forKey: .wireless)
                retryMinutes = try wireless.decodeIfPresent(Int.self, forKey: .retryMinutes) ?? d.retryMinutes
            }
            let saved = previous.flatMap { $0.enabled ? BackupTarget.wifi($0) : nil }
            switch try legacy.decodeIfPresent(String.self, forKey: .backupMode) ?? "automatic" {
            case "wifi": targets = [saved].compactMap { $0 }
            case "device":
                let key = try legacy.decodeIfPresent(String.self, forKey: .backupDevice) ?? "usb:iphone"
                targets = [.device(key)]
            case "automatic": targets = [.device("usb:any"), saved].compactMap { $0 }
            default: targets = []
            }
        }
        retryMinutes = min(60, max(1, retryMinutes))
        backups = []
        for target in targets where canAdd(target) {
            if var config = target.wifiConfig {
                if !config.usesSavedWiFi || config.keychainNetworks != [Data(homeWiFiSSID.utf8), Data(config.deviceName.utf8)] {
                    config.keychainNetworks = nil
                }
                backups.append(.wifi(config))
            } else {
                backups.append(target)
            }
        }

        pingIntervalSec = min(60, max(2, pingIntervalSec))
        speedtestSizeKB = min(4096, max(64, speedtestSizeKB))
        speedtestIntervalSec = min(86400, max(0, speedtestIntervalSec))
        emergencyLossThresholdPct = min(100, max(1, emergencyLossThresholdPct))
        antiFlapCooldownSec = min(3600, max(0, antiFlapCooldownSec))
        links = links.mapValues { policy in
            var safe = policy
            safe.dailyMiB = min(100000, max(0, policy.dailyMiB))
            return safe
        }
    }

    public func applyingPreset(_ preset: SettingsPreset) -> AppSettings {
        var copy = self
        switch preset {
        case .eco:
            copy.pingIntervalSec = 10
            copy.adaptiveBackupProbing = true
            copy.speedtestIntervalSec = 300
            copy.speedtestSizeKB = 256
            copy.pingPacketCount = 2
        case .balanced:
            copy.pingIntervalSec = 5
            copy.adaptiveBackupProbing = true
            copy.speedtestIntervalSec = 120
            copy.speedtestSizeKB = 512
            copy.pingPacketCount = 4
        case .max:
            copy.pingIntervalSec = 3
            copy.adaptiveBackupProbing = false
            copy.speedtestIntervalSec = 60
            copy.speedtestSizeKB = 1024
            copy.pingPacketCount = 6
        }
        return copy
    }
}

public final class SettingsStore {
    let defaults: UserDefaults
    private let settingsKey = "com.barannik.linkpulse.settings.v1"
    private let originalOrderKey = "com.barannik.linkpulse.originalServiceOrder.v1"
    private let didOverrideRouteKey = "com.barannik.linkpulse.didOverrideDefaultRoute.v1"
    private let originalGatewayKey = "com.barannik.linkpulse.originalDefaultGateway.v1"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var monitoringOnly: Bool {
        get { defaults.bool(forKey: "linkpulse.monitoringOnly") }
        set { defaults.set(newValue, forKey: "linkpulse.monitoringOnly") }
    }

    var deniedWiFiTargets: Set<String> {
        get { Set(defaults.stringArray(forKey: "linkpulse.deniedWiFiTargets") ?? []) }
        set {
            defaults.set(newValue.sorted(), forKey: "linkpulse.deniedWiFiTargets")
            defaults.removeObject(forKey: "linkpulse.keychainDenied")
        }
    }

    func previousDenials(in settings: AppSettings) -> Set<String> {
        if defaults.bool(forKey: "linkpulse.keychainDenied") {
            deniedWiFiTargets = Set(settings.backups.filter {
                guard let config = $0.wifiConfig else { return false }
                return settings.allowsKeychain(for: config)
            }.map(\.id))
        }
        return deniedWiFiTargets
    }

    public func loadSettings() -> AppSettings {
        guard let data = defaults.data(forKey: settingsKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            var fresh = AppSettings.default
            if Locale.preferredLanguages.first?.hasPrefix("ru") == true { fresh.language = .ru }
            return fresh
        }
        return decoded
    }

    public func saveSettings(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: settingsKey)
        }
    }

    public func loadOriginalServiceOrder() -> [String]? {
        defaults.stringArray(forKey: originalOrderKey)
    }

    public func saveOriginalServiceOrder(_ order: [String]?) {
        if let order = order {
            defaults.set(order, forKey: originalOrderKey)
        } else {
            defaults.removeObject(forKey: originalOrderKey)
        }
    }

    public func loadDidOverrideDefaultRoute() -> Bool {
        defaults.bool(forKey: didOverrideRouteKey)
    }

    public func saveDidOverrideDefaultRoute(_ value: Bool) {
        if value {
            defaults.set(true, forKey: didOverrideRouteKey)
        } else {
            defaults.removeObject(forKey: didOverrideRouteKey)
        }
    }

    public func loadOriginalDefaultGateway() -> String? {
        defaults.string(forKey: originalGatewayKey)
    }

    public func saveOriginalDefaultGateway(_ gateway: String?) {
        if let gateway = gateway, !gateway.isEmpty {
            defaults.set(gateway, forKey: originalGatewayKey)
        } else {
            defaults.removeObject(forKey: originalGatewayKey)
        }
    }
}

enum Metric {
    static func valid(_ value: Double?, max: Double = 1_000_000) -> Double? {
        guard let value = value, value.isFinite, value >= 0, value <= max else { return nil }
        return value
    }

    static func roundedBytes(_ value: Double) -> Int {
        valid(value, max: 100_000_000).flatMap { Int(exactly: $0.rounded(.down)) } ?? 0
    }

    static func rounded(_ value: Double) -> Int {
        valid(value).flatMap { Int(exactly: $0.rounded()) } ?? 0
    }
}

enum ScoreConfidence { case measured, estimated, stale, unavailable }

extension NetworkChannel {
    func freshSpeed(at now: Date, settings: AppSettings) -> Double? {
        let ttl = max(300, Double(settings.speedtestIntervalSec) * (isActive ? 2 : 8))
        guard let date = lastSpeedTestAt, now.timeIntervalSince(date) >= -1,
              now.timeIntervalSince(date) < ttl, let speed = Metric.valid(speedMbps), speed > 0 else { return nil }
        return speed
    }

    func freshUpload(at now: Date, settings: AppSettings) -> Double? {
        let ttl = max(300, Double(settings.speedtestIntervalSec) * (isActive ? 2 : 8))
        guard let date = lastUploadTestAt, now.timeIntervalSince(date) >= -1,
              now.timeIntervalSince(date) < ttl, let speed = Metric.valid(uploadMbps), speed > 0 else { return nil }
        return speed
    }

    func confidence(at now: Date, settings: AppSettings) -> ScoreConfidence {
        guard lastProbeAt != nil, httpOK || avgPingMs != nil else { return .unavailable }
        if freshSpeed(at: now, settings: settings) != nil { return .measured }
        return lastSpeedTestAt == nil ? .estimated : .stale
    }
}

enum SpeedFailure: Equatable { case timeout, http(Int), transport(Int32), invalid }
enum SpeedPhase: Equatable {
    case waiting, running, manual, power, busy, budget, offline, scheduled, failed(SpeedFailure)
}
struct SpeedTestState: Equatable {
    var phase: SpeedPhase = .waiting
    var lastAttempt: Date?
    var next: Date?
    var failures = 0
    var error: SpeedFailure?

    mutating func finish(error: SpeedFailure?, now: Date, manual: Bool, interval: Int) {
        self.error = error
        failures = error == nil || manual ? 0 : (failures % 3) + 1
        let delay = failures == 1 ? 30 : failures == 2 ? 60 : interval
        next = interval > 0 ? now.addingTimeInterval(Double(delay)) : nil
        phase = error.map(SpeedPhase.failed) ?? (interval > 0 ? .scheduled : .manual)
    }
}

/// Give the system time to lay out the native icon before considering a fallback.
/// Don't alternate between two widths when expanding the title hides the item.
struct StatusItemLayout {
    enum Style { case title, icon, overflow }
    private(set) var style: Style = .icon
    private var missingSince: TimeInterval?
    private var blockedWidth: CGFloat?

    mutating func update(visible: Bool, titleWidth: CGFloat, available: CGFloat, now: TimeInterval,
                         layoutChanged: Bool = false) {
        if layoutChanged { blockedWidth = nil }
        if !visible {
            if style == .title {
                blockedWidth = titleWidth
                style = .icon
                missingSince = now
            } else if let since = missingSince, now - since >= 1.0 {
                style = .overflow
            } else if missingSince == nil {
                missingSince = now
            }
            return
        }
        missingSince = nil
        let fits = titleWidth > 0 && titleWidth <= available
        let previouslyHidden = blockedWidth.map { titleWidth + 8 >= $0 } ?? false
        style = fits && !previouslyHidden ? .title : .icon
    }
}

/// Single source of truth for the macOS status item, independent of AppKit.
struct MenuBarState {
    enum Indicator: Equatable { case normal, backupMissing, offline, idle }
    let indicator: Indicator
    let title: String
    let connection: String

    static func shortName(_ name: String) -> String {
        // SSIDs may contain line breaks and directional controls. Only sanitize
        // the display string, never the identifier used to select the network.
        let text = name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) &&
            !CharacterSet.newlines.contains($0) &&
            !(0x202A...0x202E).contains($0.value) && !(0x2066...0x2069).contains($0.value)
        }
        let clean = String(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Wi-Fi" }
        return clean.count <= 18 ? clean : String(clean.prefix(11)) + "…" + String(clean.suffix(6))
    }

    init(active: NetworkChannel?, mode: FailoverMode, settings: AppSettings,
         missingBackup: Bool, switching: Bool, now: Date = Date()) {
        let l = L10n(lang: settings.language)
        guard let active else {
            connection = switching ? l.t("Switching…", "Переключение…") : l.t("No network", "Нет сети")
            indicator = switching ? .idle : .offline
            title = connection
            return
        }
        connection = active.connectionName
        indicator = active.status == .offline ? .offline :
            (missingBackup ? .backupMissing : .normal)
        let name = active.menuBarShortName
        var parts = [String]()
        let warn = indicator == .backupMissing || indicator == .offline
        if warn || settings.menuMetric == .connection ||
            (settings.menuMetric != .minimal && !settings.compactMenuBar) {
            parts.append(name)
        }
        if !warn {
            let speed = active.freshSpeed(at: now, settings: settings)
                .map { String(format: $0 < 1 ? "%.1fM" : "%.0fM", $0) }
            let ping = active.avgPingMs.map { "\(Metric.rounded($0)) " + l.unitMs }
            switch settings.menuMetric {
            case .automatic: if let value = speed ?? ping { parts.append(value) }
            case .score: parts.append(String(active.score))
            case .latency: parts.append(ping ?? "—")
            case .connection, .minimal: break
            case .combined: parts.append((speed ?? "—") + " · " + (ping ?? "—"))
            }
        }
        if mode == .locked { parts.append("🔒") }
        if mode == .paused { parts.append("Ⅱ") }
        title = parts.joined(separator: "  ")
    }
}
