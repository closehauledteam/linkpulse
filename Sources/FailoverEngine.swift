import Foundation
import Combine

public struct FailoverDecisionInput {
    public let mode: FailoverMode
    public let channels: [NetworkChannel]
    public let activeInterface: String?
    public let freshlyProbedInterfaces: Set<String>
    public let emergencyBadStreak: Int
    public let betterCandidateStreak: [String: Int]
    public let homeHealthyStreak: Int
    public let lastSwitchAt: Date?
    public let now: Date
    public let settings: AppSettings

    public init(
        mode: FailoverMode,
        channels: [NetworkChannel],
        activeInterface: String?,
        freshlyProbedInterfaces: Set<String>? = nil,
        emergencyBadStreak: Int,
        betterCandidateStreak: [String: Int],
        homeHealthyStreak: Int,
        lastSwitchAt: Date?,
        now: Date,
        settings: AppSettings
    ) {
        self.mode = mode
        self.channels = channels
        self.activeInterface = activeInterface
        self.freshlyProbedInterfaces = freshlyProbedInterfaces ?? Set(channels.map { $0.interfaceName })
        self.emergencyBadStreak = emergencyBadStreak
        self.betterCandidateStreak = betterCandidateStreak
        self.homeHealthyStreak = homeHealthyStreak
        self.lastSwitchAt = lastSwitchAt
        self.now = now
        self.settings = settings
    }
}

public struct FailoverDecisionOutput: Equatable {
    public let targetInterface: String?
    public let reason: String?
    public let isHomeFailback: Bool
    public let nextEmergencyBadStreak: Int
    public let nextBetterCandidateStreak: [String: Int]
    public let nextHomeHealthyStreak: Int
}

@MainActor
public final class FailoverEngine: ObservableObject {
    let hotspot = InstantHotspot()
    private var injectedRadio: HotspotRouting?
    private var testRoute: (@MainActor (NetworkChannel) async -> SwitchOutcome)?
    private var testHint: ((String) -> Void)?
    private var radio: HotspotRouting { injectedRadio ?? hotspot }
    private var clock: () -> Date = Date.init
    @Published private(set) var wirelessStatus = ""
    @Published private(set) var backupPrompt: String?
    private enum Trial {
        case connecting, returning, passed, failed(HotspotFailure, returning: Bool)
    }
    @Published private var trial: Trial?
    private var trialName = ""
    var trialMessage: String? {
        let home = settings.homeWiFiSSID
        let backup = trialName
        switch trial {
        case .none: return nil
        case .connecting: return l10n.t("Connecting to ", "Подключаюсь к ") + backup + "…"
        case .returning: return l10n.t("Internet verified. Returning to ", "Интернет проверен. Возвращаюсь к ") + home + "…"
        case .passed: return home + " → " + backup + " → " + home + " · " + l10n.t("Internet verified", "Интернет проверен")
        case .failed(let reason, let returning):
            return (returning ? home : backup) + " · " + reason.message(l10n)
        }
    }
    enum WiFiCheck: Equatable { case pending, visible, failed(HotspotFailure) }
    // A scan result or a failed join belongs to one target, never to the list.
    @Published private var wifiChecks: [String: WiFiCheck] = [:]
    @Published private var joinFailures: [String: HotspotFailure] = [:]
    private var scanTask: Task<Void, Never>?
    private var blockedKeychains: [String: HotspotFailure] = [:]
    private var failedAt: [String: Date] = [:]
    private var simulatedLocationAccess = false
    private var failingConnection: UUID?
    private var wifiCheckKey: String? { settings.wifiBackups.first.map { BackupTarget.wifi($0).id } }
    var wifiCheck: WiFiCheck { wifiCheckKey.flatMap { wifiChecks[$0] } ?? .pending }
    private var lastManagedDevice: String?
    private var lastManagedWiFiAt: Date?
    private var missingRouteChecks = 0
    private var nextScan = Date.distantPast
    private var lastBackupPromptAt: Date?
    @Published private var radioSession: WirelessSession?
    private var wirelessTask: Task<Void, Never>?
    private var wirelessCooldown = Date.distantPast
    private var activeBadChecks = 0

    @Published public private(set) var channels: [NetworkChannel] = []
    @Published public private(set) var mode: FailoverMode = .auto
    @Published public private(set) var isAuthorized: Bool = false
    @Published public private(set) var isProbing: Bool = false
    @Published public private(set) var isRunningSpeedtest: Bool = false
    @Published public private(set) var probingInterfaces: Set<String> = []
    @Published public private(set) var lastBackupMultiplier: Int = 1
    @Published public private(set) var events: [SwitchEvent] = []
    @Published public private(set) var lastError: String?
    @Published public var settings: AppSettings {
        didSet {
            let checksChanged = oldValue.failoverChecks != settings.failoverChecks
            let sameHome = WiFiSSID.same(oldValue.homeWiFiSSID, settings.homeWiFiSSID)
            if oldValue.retryMinutes != settings.retryMinutes, var session = radioSession {
                // Keep elapsed time in the current wireless session.
                session.nextCheck.addTimeInterval(Double(settings.retryMinutes - oldValue.retryMinutes) * 60)
                radioSession = session
            }
            if checksChanged || oldValue.routingPolicy != settings.routingPolicy || !sameHome ||
                oldValue.links != settings.links || oldValue.manualHomeInterfaces != settings.manualHomeInterfaces {
                resetStreaks()
            }
            let changedBackup = oldValue.backups != settings.backups || !sameHome ||
                oldValue.routingPolicy != settings.routingPolicy
            if changedBackup || checksChanged || oldValue.limits != settings.limits ||
                oldValue.speedtestIntervalSec != settings.speedtestIntervalSec || oldValue.links != settings.links {
                resetEvidence()
                wirelessTask?.cancel()
                if radioSession?.matches(settings) == false { radioSession = nil }
            }
            if changedBackup {
                let retained = Set(settings.backups.filter { oldValue.backups.contains($0) }.map(\.id))
                joinFailures = joinFailures.filter { sameHome && retained.contains($0.key) }
                blockedKeychains = blockedKeychains.filter { sameHome && retained.contains($0.key) }
                settingsStore.deniedWiFiTargets.formIntersection(blockedKeychains.keys)
                failedAt.removeAll()
                trial = nil
                wirelessStatus = ""
                wirelessCooldown = .distantPast
                resetBackupScan()
                resetStreaks()
            }
            if oldValue.browseHotspots != settings.browseHotspots && injectedRadio == nil {
                if settings.browseHotspots { hotspot.start() }
                else { hotspot.stop() }
            }
            if oldValue.saveHistory && !settings.saveHistory { clearHistory() }
            if oldValue.speedtestIntervalSec != settings.speedtestIntervalSec || checksChanged {
                rescheduleSpeedTests()
            }
            settingsStore.saveSettings(settings)
            applySettingsToChannels()
            if changedBackup { refreshBackupScan() }
        }
    }

    public var l10n: L10n {
        L10n(lang: settings.language)
    }

    public var isWiFiLocationAuthorized: Bool {
        simulatedLocationAccess || discovery.isWiFiLocationAuthorized
    }

    public func requestWiFiLocationAccess() {
        discovery.requestWiFiLocationAccess()
    }

    public var activeChannel: NetworkChannel? {
        channels.first(where: { $0.isActive })
    }

    private let settingsStore: SettingsStore
    private let discovery = NetworkDiscovery()
    private let prober: ChannelProbing
    private let powerMode: () -> Bool
    private let discover: @MainActor () async -> [DiscoveredInterface]
    private let switcher: RouteSwitcher
    private let notifier = NotificationManager()

    @Published public private(set) var isSwitching = false
    @Published var panelVisible = false
    @Published public private(set) var lockUntil: Date?
    @Published public private(set) var testBytes: [String: Int] = [:]
    private var usageDay = Date.distantPast
    private var speedTask: Task<Void, Never>?
    private var pendingManualTest = false
    private var networkChanged = false
    private var stopped = false
    private var sleeping = false
    private var lastDownloadEnded = Date.distantPast
    private var lowPower: Bool { powerMode() }

    func setSleeping(_ value: Bool) {
        Diagnostics.shared.log(value ? "sleep" : "wake")
        sleeping = value
        networkChanged = true
        resetStreaks()
        if value {
            resetEvidence()
            resetBackupScan()
            wirelessTask?.cancel()
            speedTask?.cancel()
        } else {
            discovery.invalidate()
            if let until = lockUntil, until <= Date() { unlockConnection() }
            checkBackups(userInitiated: false)
        }
    }
    private var unlockTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var isCycleInFlight = false
    private var lastHealthProbeAtByIface: [String: Date] = [:]
    @Published private(set) var speedStates: [String: SpeedTestState] = [:]
    @Published var previousCrash: Bool?
    @Published private(set) var historyRevision = 0
    private var archive: TelemetryStore?
    private var manualIdentity: UUID?

    func clearHistory() {
        archive?.clear()
        historyRevision &+= 1
        channels = channels.map { item in
            var ch = item
            ch.history = []
            ch.speedHistory = []
            return ch
        }
    }

    func past(_ key: String, since: Date) async -> PlotHistory {
        guard settings.saveHistory, let store = archive else { return PlotHistory() }
        return await store.read(key, since: since)
    }

    func testSpeed(_ channel: NetworkChannel) {
        guard !isRunningSpeedtest, !isSwitching, !sleeping, !stopped else { return }
        manualIdentity = channel.connectionID
        runSpeedtestNow()
    }
    private var lastSwitchAt: Date?
    private var emergencyBadStreak: Int = 0
    private var betterCandidateStreak: [String: Int] = [:]
    private var homeHealthyStreak: Int = 0
    private var hasNotifiedHomeDown = false

    public convenience init() {
        self.init(store: SettingsStore(), prober: InterfaceProber())
    }

    init(store: SettingsStore, prober: ChannelProbing,
         powerMode: @escaping () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
         radio: HotspotRouting? = nil, clock: @escaping () -> Date = Date.init,
         testRoute: (@MainActor (NetworkChannel) async -> SwitchOutcome)? = nil,
         testHint: ((String) -> Void)? = nil,
         discover: (@MainActor () async -> [DiscoveredInterface])? = nil) {
        self.injectedRadio = radio
        self.testRoute = testRoute
        self.testHint = testHint
        self.clock = clock
        self.settingsStore = store
        self.settings = store.loadSettings()
        if store.monitoringOnly { self.mode = .paused }
        self.prober = prober
        self.powerMode = powerMode
        self.switcher = RouteSwitcher(settingsStore: store)
        self.discover = discover ?? { [discovery] in await discovery.discoverActiveInterfaces().interfaces }
        let denied = store.previousDenials(in: settings)
        for config in settings.wifiBackups where settings.allowsKeychain(for: config) {
            let key = BackupTarget.wifi(config).id
            if denied.contains(key) {
                blockedKeychains[key] = .keychainDenied
                wifiChecks[key] = .failed(.keychainDenied)
            }
        }
    }

    public init(
        demoChannels: [NetworkChannel],
        demoEvents: [SwitchEvent] = [],
        mode: FailoverMode = .auto,
        isAuthorized: Bool = true,
        settings: AppSettings = .default,
        demoWiFiVisible: Bool? = nil
    ) {
        self.settingsStore = SettingsStore()
        self.settings = settings
        self.prober = InterfaceProber()
        self.powerMode = { ProcessInfo.processInfo.isLowPowerModeEnabled }
        self.switcher = RouteSwitcher(settingsStore: settingsStore)
        self.discover = { [] }
        self.channels = demoChannels
        self.events = demoEvents
        self.mode = mode
        self.isAuthorized = isAuthorized
        if let visible = demoWiFiVisible {
            self.simulatedLocationAccess = true
            for config in settings.wifiBackups {
                self.wifiChecks[BackupTarget.wifi(config).id] = visible ? .visible : .failed(.noNetwork)
            }
        }
    }

    public func start() {
        stopped = false
        if settings.browseHotspots && injectedRadio == nil { hotspot.start() }
        archive = TelemetryStore(directory: Diagnostics.directory)
        Diagnostics.shared.start { [weak self] confirmed in
            Task { @MainActor in self?.previousCrash = confirmed }
        }
        refreshUsage()
        notifier.requestAuthorizationIfNeeded()

        discovery.startWatching(onLinkChange: { [weak self] interface, active in
            guard let self = self else { return }
            // A second change can arrive while measuring a newly discovered interface.
            if self.isCycleInFlight && !self.channels.contains(where: { $0.interfaceName == interface }) {
                self.networkChanged = true
            }
            guard self.channels.contains(where: { $0.kind == .wifi && $0.interfaceName == interface }) else { return }
            let ssid = NetworkDiscovery.visibleSSID(interface)
            self.wifiLinkChanged(interface, ssid: ssid, active: active)
        }) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.networkChanged = true
                await self.runProbeCycle(forceSpeedtest: false)
            }
        }

        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            guard let self = self else { return }
            let manager = self.switcher
            let permitted = await Task.detached { manager.refreshAuthorization() }.value
            if permitted, !(await manager.recover()) {
                self.lastError = self.l10n.t("Network restoration pending", "Ожидается восстановление сети")
                self.setMode(.paused)
            }
            self.isAuthorized = permitted
            while !Task.isCancelled {
                let start = Date()
                await self.runProbeCycle(forceSpeedtest: false)
                let streak = max(self.emergencyBadStreak, self.activeBadChecks, self.missingRouteChecks)
                let confirming = streak > 0 && streak < self.settings.failoverChecks
                let interval = confirming ? 1 : max(2, self.settings.pingIntervalSec)
                let remaining = min(60, max(0.25, Double(interval) - Date().timeIntervalSince(start)))
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
    }

    public func stop() {
        monitorTask?.cancel()
        stopped = true
        resetBackupScan()
        wirelessTask?.cancel()
        hotspot.stop()
        speedTask?.cancel()
        unlockTask?.cancel()
        monitorTask = nil
        discovery.stopWatching()
    }

    public func shutdownAndRestore() {
        stop()
        switcher.restoreOriginalOrderSync(closing: true)
        Diagnostics.shared.stop()
    }

    // Only an explicit change of the dashboard switch persists. A timed lock
    // and a safety pause on restoration errors are separate runtime states.
    func setAutomaticSwitching(_ enabled: Bool) {
        settingsStore.monitoringOnly = !enabled
        setMode(enabled ? .auto : .paused)
    }

    func unlockConnection() {
        setMode(settingsStore.monitoringOnly ? .paused : .auto)
    }

    public func setMode(_ newMode: FailoverMode, minutes: Int? = nil) {
        unlockTask?.cancel()
        lockUntil = nil
        resetStreaks()
        resetEvidence()
        wirelessTask?.cancel()
        mode = newMode
        if newMode == .locked, let minutes = minutes, (1...1440).contains(minutes) {
            lockUntil = Date().addingTimeInterval(Double(minutes * 60))
            unlockTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(minutes * 60) * 1_000_000_000)
                if !Task.isCancelled { self?.unlockConnection() }
            }
        }
    }

    private func resetEvidence() {
        activeBadChecks = 0
        missingRouteChecks = 0
        lastManagedWiFiAt = nil
        clearBackupPrompt()
        for index in channels.indices { channels[index].transferEvidence = SpeedEvidence() }
    }

    private func resetStreaks() {
        emergencyBadStreak = 0
        betterCandidateStreak = [:]
        homeHealthyStreak = 0
    }

    public func applyPreset(_ preset: SettingsPreset) {
        settings = settings.applyingPreset(preset)
    }

    public func resetSettingsToDefault() {
        var fresh = AppSettings.default
        fresh.homeWiFiSSID = settings.homeWiFiSSID
        fresh.customNamesByKey = settings.customNamesByKey
        fresh.manualHomeInterfaces = settings.manualHomeInterfaces
        settings = fresh
    }

    public func authorizeSystemSwitching() async {
        let ok = await switcher.installSudoersRule()
        if ok, !(await switcher.recover()) {
            setMode(.paused)
            lastError = l10n.t("Network restoration pending", "Ожидается восстановление сети")
            isAuthorized = true
            return
        }
        isAuthorized = ok
        if ok {
            lastError = nil
            notifier.send(title: "LinkPulse", body: l10n.notifAuthGranted)
        } else {
            lastError = l10n.errInstallRule
        }
    }

    public func removeSystemAuthorization() async {
        guard !isSwitching else { return }
        isSwitching = true
        defer { isSwitching = false }
        guard await switcher.recover() else {
            lastError = l10n.t("Could not restore network settings", "Не удалось восстановить настройки сети")
            return
        }
        _ = await switcher.removeSudoersRule()
        isAuthorized = switcher.refreshAuthorization()
    }

    public func checkBackups(userInitiated: Bool = true) {
        if userInitiated {
            failedAt.removeAll()
            if !blockedKeychains.isEmpty {
                settingsStore.deniedWiFiTargets = []
                blockedKeychains.removeAll()
                trial = nil
            }
        }
        refreshBackupScan(force: true)
        networkChanged = true
        Task { [weak self] in await self?.runProbeCycle(forceSpeedtest: false) }
    }

    public func runSpeedtestNow() {
        Task { @MainActor [weak self] in
            await self?.runProbeCycle(forceSpeedtest: true)
        }
    }

    public func switchManually(to interfaceName: String) {
        Task { @MainActor [weak self] in
            guard let self = self, !self.stopped, !self.isSwitching, self.mode != .locked,
                  let target = self.channels.first(where: { $0.interfaceName == interfaceName }) else { return }
            self.isSwitching = true
            let prevName = self.activeChannel?.displayName ?? "—"
            let outcome = await self.switcher.switchTo(channel: target)
            self.isSwitching = false
            self.handleSwitchOutcome(outcome, fromName: prevName, toChannel: target, reason: self.l10n.reasonManual, isManual: true)
        }
    }

    public func renameChannel(interfaceName: String, newName: String) {
        guard let ch = channels.first(where: { $0.interfaceName == interfaceName }) else { return }
        let key = ch.policyKey
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            settings.customNamesByKey.removeValue(forKey: key)
        } else {
            settings.customNamesByKey[key] = trimmed
        }
    }

    func isBackupSSID(_ ssid: String) -> Bool {
        WiFiSSID.same(radioSession?.phoneSSID, ssid) ||
            settings.wifiBackups.contains { WiFiSSID.same($0.deviceName, ssid) }
    }

    func homeSelectionIssue(for ch: NetworkChannel) -> String? {
        guard let ssid = ch.ssid, HotspotDevice.validSavedName(ssid) else {
            return l10n.t("The Wi-Fi name is unavailable or invalid.", "Название сети Wi-Fi недоступно или некорректно.")
        }
        guard !isBackupSSID(ssid) else {
            return l10n.t("Remove this Wi-Fi from Backups first.", "Сначала убери эту сеть из резервов.")
        }
        return nil
    }

    public func toggleHomeWiFi(interfaceName: String) {
        guard !isSwitching, let ch = channels.first(where: { $0.interfaceName == interfaceName }) else { return }
        if ch.kind == .wifi {
            guard homeSelectionIssue(for: ch) == nil, let ssid = ch.ssid else { return }
            settings.homeWiFiSSID = WiFiSSID.same(settings.homeWiFiSSID, ssid) ? "" : ssid
        } else {
            if settings.manualHomeInterfaces.contains(interfaceName) {
                settings.manualHomeInterfaces.removeAll { $0 == interfaceName }
            } else {
                settings.manualHomeInterfaces.append(interfaceName)
            }
        }
    }

    private func discardConnections(_ removed: [NetworkChannel]) {
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.connectionID))
        channels.removeAll { ids.contains($0.connectionID) }
        for ch in removed {
            speedStates.removeValue(forKey: ch.historyID)
            lastHealthProbeAtByIface.removeValue(forKey: ch.interfaceName)
        }
        resetStreaks()
    }

    // Run before the debounced discovery so a pending download cannot contaminate the next link.
    func wifiLinkChanged(_ interface: String, ssid: String?, active: Bool? = nil) {
        guard let ch = channels.first(where: { $0.interfaceName == interface && $0.kind == .wifi }) else { return }
        let visible = ssid.flatMap { !$0.isEmpty && $0 != "<redacted>" ? $0 : nil }
        let knownChange = visible != nil && ch.ssid != nil && !WiFiSSID.same(visible, ch.ssid)
        guard active == false || knownChange else { return }
        networkChanged = true
        discardConnections([ch])
    }

    // MARK: - Probe & Decision Cycle

    public func runProbeCycle(forceSpeedtest: Bool) async {
        guard !stopped, !sleeping else { return }
        if forceSpeedtest { pendingManualTest = true }
        guard !isCycleInFlight, !isSwitching else { return }
        let refreshAll = networkChanged || pendingManualTest
        networkChanged = false
        let priorSwitch = lastSwitchAt
        isCycleInFlight = true
        isProbing = true
        defer {
            isCycleInFlight = false
            isProbing = false
            probingInterfaces = []
            if !stopped && !sleeping && (networkChanged || (pendingManualTest && speedTask == nil)) {
                Task { [weak self] in await self?.runProbeCycle(forceSpeedtest: false) }
            }
        }

        var seen = Set<String>()
        let discovered = await discover().filter { seen.insert($0.interfaceName).inserted }

        guard !stopped, !sleeping, !Task.isCancelled, !networkChanged else { return }
        let now = clock()
        let previousByIface = Dictionary(channels.compactMap { ch -> (String, NetworkChannel)? in
            guard discovered.contains(where: { ch.matches($0) }) else { return nil }
            return (ch.interfaceName, ch)
        }, uniquingKeysWith: { first, _ in first })
        discardConnections(channels.filter { previousByIface[$0.interfaceName] == nil })
        if activeChannel?.interfaceName != discovered.first(where: { $0.isPrimaryDefaultRoute })?.interfaceName {
            resetStreaks()
        }

        let currentActive = activeChannel
        let multiplier = Self.backupProbeIntervalMultiplier(
            activeScore: currentActive?.score ?? 50,
            activeLossPct: currentActive?.effectiveLoss ?? 0,
            adaptiveEnabled: settings.adaptiveBackupProbing
        )
        self.lastBackupMultiplier = multiplier

        let basePingInterval = TimeInterval(max(2, settings.pingIntervalSec))
        let healthTargets = discovered.filter { item in
            if refreshAll || settings.failoverChecks == 1 || missingRouteChecks > 0 ||
                emergencyBadStreak > 0 || activeBadChecks > 0 || item.isPrimaryDefaultRoute ||
                currentActive?.transferEvidence.confirms(.low, at: now, settings: settings) == true ||
                (settings.thresholdPolicy && isHomeInterface(item: item)) { return true }
            if let prior = previousByIface[item.interfaceName], let retry = speedStates[prior.historyID],
               (1...2).contains(retry.failures), let due = retry.next, now >= due, case .failed = retry.phase {
                return true
            }
            guard let prev = previousByIface[item.interfaceName],
                  let lastHealth = lastHealthProbeAtByIface[item.interfaceName] else {
                return true
            }
            var effectiveInterval = basePingInterval * Double(multiplier)
            if isHomeInterface(item: item) && prev.status == .offline {
                effectiveInterval = min(effectiveInterval, 15.0)
            }
            return now.timeIntervalSince(lastHealth) >= effectiveInterval
        }

        probingInterfaces = Set(healthTargets.map { $0.interfaceName })

        let targetHost = settings.pingTargetHost
        let packetCount = lowPower ? min(3, settings.pingPacketCount) : settings.pingPacketCount

        let healthResults: [String: HealthProbeResult] = await withTaskGroup(of: HealthProbeResult.self) { group in
            for item in healthTargets {
                group.addTask { [prober] in
                    await prober.probeHealth(interface: item.interfaceName, targetHost: targetHost, packetCount: packetCount)
                }
            }
            var map: [String: HealthProbeResult] = [:]
            for await res in group {
                map[res.interfaceName] = res
            }
            return map
        }

        for item in healthTargets {
            lastHealthProbeAtByIface[item.interfaceName] = now
        }

        guard !stopped, !sleeping, !Task.isCancelled, !networkChanged, !isSwitching, priorSwitch == lastSwitchAt else { return }
        let completedAt = clock()
        var updatedChannels: [NetworkChannel] = []

        for item in discovered {
            let prev = previousByIface[item.interfaceName]
            let key = NetworkChannel.key(interfaceName: item.interfaceName, serviceName: item.serviceName, ssid: item.ssid)
            let customName = settings.customNamesByKey[key]
            let isHome = isHomeInterface(item: item)

            if let health = healthResults[item.interfaceName] {
                // A background download may have completed during this health cycle.
                let recent = channels.first(where: { $0.matches(item) })
                let pingAvg = Metric.valid(health.ping.avgMs)
                let jitter = Metric.valid(health.ping.jitterMs)
                let rawLoss = Metric.valid(health.ping.packetLossPct, max: 100) ?? 100
                let loss = Self.windowLoss(raw: rawLoss, history: prev?.history ?? [], now: completedAt)
                let httpOK = health.httpOK
                let ttfb = Metric.valid(health.ttfbMs)

                let lastSpeedAt = recent?.lastSpeedTestAt
                let ttl = Double(max(300, settings.speedtestIntervalSec * (item.isPrimaryDefaultRoute ? 2 : 8)))
                let validSpeed = lastSpeedAt.map { completedAt.timeIntervalSince($0) < ttl } ?? false
                let validUpload = recent?.lastUploadTestAt.map { completedAt.timeIntervalSince($0) < ttl } ?? false
                let speedMbps = validSpeed && (httpOK || loss < 100) ? recent?.speedMbps : nil

                let score = InterfaceProber.computeHealthScore(
                    avgPingMs: pingAvg,
                    jitterMs: jitter,
                    packetLossPct: loss,
                    httpOK: httpOK,
                    speedMbps: speedMbps, ttfbMs: ttfb
                )
                let status = InterfaceProber.classifyStatus(score: score, httpOK: httpOK, packetLossPct: loss, avgPingMs: pingAvg)

                let sample = ProbeSample(
                    timestamp: completedAt,
                    avgPingMs: pingAvg,
                    jitterMs: jitter,
                    packetLossPct: rawLoss,
                    httpOK: httpOK,
                    ttfbMs: ttfb,
                    speedMbps: nil,
                    score: score
                )

                var history = recent?.history ?? []
                history.append(sample)
                if history.count > 300 {
                    history.removeFirst(history.count - 300)
                }

                updatedChannels.append(
                    NetworkChannel(
                        interfaceName: item.interfaceName,
                        serviceName: item.serviceName,
                        ipAddress: item.ipAddress,
                        gateway: item.gateway,
                        ssid: item.ssid,
                        kind: item.kind,
                        customName: customName,
                        isActive: item.isPrimaryDefaultRoute,
                        isHomeWiFi: isHome,
                        status: status,
                        score: score,
                        avgPingMs: pingAvg,
                        jitterMs: jitter,
                        packetLossPct: loss,
                        httpOK: httpOK,
                        ttfbMs: ttfb,
                        speedMbps: speedMbps,
                        lastSpeedTestAt: lastSpeedAt,
                        lastProbeAt: completedAt,
                        history: history,
                        speedHistory: recent?.speedHistory ?? [],
                        uploadMbps: validUpload && httpOK ? recent?.uploadMbps : nil,
                        lastUploadTestAt: recent?.lastUploadTestAt,
                        transferEvidence: httpOK ? recent?.transferEvidence ?? SpeedEvidence() : SpeedEvidence(),
                        connectionID: recent?.connectionID ?? UUID()
                    )
                )
            } else if var carried = channels.first(where: { $0.matches(item) }) {
                carried.isActive = item.isPrimaryDefaultRoute
                carried.isHomeWiFi = isHome
                carried.customName = customName
                updatedChannels.append(carried)
            }
        }

        self.channels = updatedChannels
        observeWiFiPath()
        refreshBackupScan()
        if settings.saveHistory {
            archive?.append(updatedChannels.compactMap { ch in
                guard let sample = ch.history.last, sample.timestamp == completedAt else { return nil }
                return (ch.historyID, completedAt, sample, nil)
            })
        }

        if let home = updatedChannels.first(where: { $0.isHomeWiFi }) {
            if home.status == .offline {
                hasNotifiedHomeDown = true
            }
        }

        let decision = Self.evaluateFailoverDecision(
            FailoverDecisionInput(
                mode: mode,
                channels: updatedChannels,
                activeInterface: updatedChannels.first(where: { $0.isActive })?.interfaceName,
                freshlyProbedInterfaces: Set(healthResults.keys),
                emergencyBadStreak: emergencyBadStreak,
                betterCandidateStreak: betterCandidateStreak,
                homeHealthyStreak: homeHealthyStreak,
                lastSwitchAt: lastSwitchAt,
                now: completedAt,
                settings: settings
            )
        )

        self.emergencyBadStreak = decision.nextEmergencyBadStreak
        self.betterCandidateStreak = decision.nextBetterCandidateStreak
        self.homeHealthyStreak = decision.nextHomeHealthyStreak

        let fresh = Set(healthResults.keys)
        if settings.routingPolicy == .preferHome && !settings.homeWiFiSSID.isEmpty {
            if await manageConnections(decision, now: completedAt, fresh: fresh) { return }
        } else if let target = updatedChannels.first(where: { $0.interfaceName == decision.targetInterface }),
                  canRoute(target, now: completedAt) {
            isSwitching = true
            let success = await chooseRoute(target, reason: decision.reason ?? l10n.reasonLinkLost)
            isSwitching = false
            if success { return }
        }
        if !stopped && !sleeping && !networkChanged && !isSwitching {
            scheduleSpeedTests(now: clock(), multiplier: multiplier)
        }
    }

    nonisolated static func windowLoss(raw: Double, history: [ProbeSample], now: Date) -> Double {
        guard raw < 100 else { return raw }
        let recent = history.suffix(10).filter {
            $0.avgPingMs != nil && now.timeIntervalSince($0.timestamp) < 45
        }
        return (raw + recent.reduce(0) { $0 + $1.packetLossPct }) / Double(recent.count + 1)
    }

    private func refreshUsage() {
        let day = Calendar.current.startOfDay(for: Date())
        guard day != usageDay else { return }
        usageDay = day
        let defaults = settingsStore.defaults
        testBytes = defaults.object(forKey: "testDay") as? Date == day
            ? defaults.dictionary(forKey: "testBytes") as? [String: Int] ?? [:] : [:]
        defaults.set(testBytes, forKey: "testBytes")
        defaults.set(day, forKey: "testDay")
    }

    nonisolated static func shouldTest(_ ch: NetworkChannel, settings: AppSettings, manual: Bool,
                                       used: Int, last: Date?, now: Date, multiplier: Int) -> Bool {
        if manual { return true }
        let policy = settings.links[ch.policyKey] ?? LinkPolicy()
        guard settings.speedtestIntervalSec > 0, policy.automaticTests, ch.httpOK,
              policy.dailyMiB == 0 || used <= policy.dailyMiB * 1048576 - settings.transferBytes else { return false }
        let interval = settings.speedtestIntervalSec * (ch.isActive ? 1 : multiplier)
        return last.map { now.timeIntervalSince($0) >= Double(interval) } ?? true
    }

    private func rescheduleSpeedTests() {
        var states = speedStates
        for ch in channels {
            guard var state = states[ch.historyID], state.phase != .running else { continue }
            let interval = testInterval(ch, multiplier: lastBackupMultiplier)
            if interval == 0 || !linkPolicy(for: ch).automaticTests {
                state.next = nil
                state.phase = .manual
            } else if let last = state.lastAttempt {
                state.next = last.addingTimeInterval(Double(interval))
                state.phase = .scheduled
            } else {
                states.removeValue(forKey: ch.historyID)
                continue
            }
            states[ch.historyID] = state
        }
        speedStates = states
    }

    private func testInterval(_ ch: NetworkChannel, multiplier: Int) -> Int {
        let interval = settings.speedtestIntervalSec * (ch.isActive || ch.limitedHome(settings) ? 1 : multiplier)
        let evidence = ch.transferEvidence
        if interval > 0 && settings.thresholdPolicy && evidence.count > 0 &&
            evidence.count < evidence.result.requiredChecks(settings) &&
            ((ch.isActive && evidence.result == .low) || (!ch.isActive && ch.limitedHome(settings) && evidence.result == .recovered)) {
            return min(10, interval)
        }
        return interval
    }

    func linkPolicy(for channel: NetworkChannel) -> LinkPolicy {
        if let configured = settings.links[channel.policyKey] { return configured }
        var policy = LinkPolicy()
        let onHotspot = channel.kind == .wifi && channel.ssid != nil &&
            (WiFiSSID.same(radioSession?.phoneSSID, channel.ssid) || settings.backupRank(channel) != nil)
        // Preserve the reserve for real traffic. Health checks still run.
        if onHotspot || ((channel.kind == .iphoneUSB || channel.kind == .androidUSB) &&
            settings.thresholdPolicy && !channel.isHomeWiFi && channels.contains(where: { $0.isHomeWiFi })) {
            policy.automaticTests = false
        }
        return policy
    }

    private func scheduleSpeedTests(now: Date, multiplier: Int) {
        refreshUsage()
        guard speedTask == nil else { return }
        let manual = pendingManualTest
        pendingManualTest = false
        let selected = manualIdentity
        manualIdentity = nil
        var states = speedStates
        var targets: [NetworkChannel] = []
        for ch in channels {
            let key = ch.historyID
            let policy = linkPolicy(for: ch)
            var state = states[key] ?? SpeedTestState()
            let old = state
            let interval = testInterval(ch, multiplier: multiplier)
            if manual && selected != nil && selected != ch.connectionID { continue }
            if let attempt = state.lastAttempt, state.failures == 0 || state.failures == 3,
               let next = state.next {
                state.next = min(next, attempt.addingTimeInterval(Double(interval)))
            }
            if !manual && (interval == 0 || !policy.automaticTests) { state.phase = .manual }
            else if !manual && !ch.httpOK { state.phase = .offline }
            else if !manual && !Self.shouldTest(ch, settings: settings, manual: false,
                used: testBytes[ch.policyKey] ?? 0, last: nil, now: now, multiplier: multiplier) { state.phase = .budget }
            // Stopping the paired tests on the primary link would silently disable
            // speed failover and prevent a return from mobile data on battery.
            else if !manual && lowPower && !(mode == .auto && ch.limitedHome(settings)) &&
                !(ch.isActive && state.lastAttempt == nil) { state.phase = .power }
            else if !manual && (emergencyBadStreak > 0 ||
                (!ch.limitedHome(settings) && now.timeIntervalSince(lastDownloadEnded) > 2 * Double(settings.pingIntervalSec) &&
                 (discovery.receiveRates[ch.interfaceName] ?? 0) >= 10)) { state.phase = .busy }
            else if !manual, let next = state.next, next > now {
                state.phase = state.error.map(SpeedPhase.failed) ?? .scheduled
            } else if manual || probingInterfaces.contains(ch.interfaceName) {
                state.phase = .running
                state.lastAttempt = now
                state.next = nil
                targets.append(ch)
            } else { state.phase = .waiting }
            if state.phase == .manual { state.next = nil }
            if state != old { Diagnostics.shared.log("speed \(state.phase)") }
            states[key] = state
        }
        if states != speedStates { speedStates = states }
        guard !targets.isEmpty else { return }
        isRunningSpeedtest = true
        let size = settings.speedtestSizeKB
        speedTask = Task { [weak self, prober] in
            await withTaskGroup(of: (NetworkChannel, SpeedProbeResult).self) { group in
                for target in targets {
                    group.addTask {
                        (target, await prober.probeSpeed(interface: target.interfaceName, sizeKB: size))
                    }
                }
                for await (target, result) in group {
                    guard let self = self, !Task.isCancelled else { continue }
                    self.recordSpeed(result, target: target, manual: manual, multiplier: multiplier)
                }
            }
            self?.lastDownloadEnded = self?.clock() ?? Date()
            self?.speedTask = nil
            self?.isRunningSpeedtest = false
            if self?.pendingManualTest == true { await self?.runProbeCycle(forceSpeedtest: false) }
        }
    }

    @discardableResult
    private func accountTransfer(_ result: SpeedProbeResult, key: String) -> Int {
        refreshUsage()
        let bytes = Metric.roundedBytes(result.bytesDownloaded) + Metric.roundedBytes(result.bytesUploaded)
        let used = max(0, testBytes[key] ?? 0)
        testBytes[key] = min(Int.max - bytes, used) + bytes
        settingsStore.defaults.set(testBytes, forKey: "testBytes")
        return bytes
    }

    private func recordSpeed(_ result: SpeedProbeResult, target: NetworkChannel, manual: Bool, multiplier: Int) {
        let bytes = accountTransfer(result, key: target.policyKey)
        guard let i = channels.firstIndex(where: { $0.connectionID == target.connectionID }) else { return }
        let speed = Metric.valid(result.speedMbps).flatMap { $0 > 0 ? $0 : nil }
        let now = max(clock(), Date())
        var state = speedStates[target.historyID] ?? SpeedTestState()
        let upload = result.uploadFailure == nil ? Metric.valid(result.uploadMbps).flatMap { $0 > 0 ? $0 : nil } : nil
        var live = channels[i]
        if live.httpOK {
            live.uploadMbps = upload
            live.lastUploadTestAt = now
            if result.failure != nil || speed == nil { live.speedMbps = nil }
            let measured = settings.limits.classify(download: result.failure == nil ? speed : nil, upload: upload)
            live.transferEvidence.record(measured, at: now, settings: settings)
            channels[i] = live
        }
        let error = result.failure ?? (speed == nil ? SpeedFailure.invalid : result.uploadFailure)
        state.finish(error: error, now: now, manual: manual, interval: testInterval(live, multiplier: multiplier))
        speedStates[target.historyID] = state
        Diagnostics.shared.log("speed result \(state.phase) bytes \(bytes)")
        guard result.failure == nil, let speed = speed else { return }
        var channel = channels[i]
        if settings.saveHistory { archive?.append([(channel.historyID, now, nil, speed)]) }
        channel.speedHistory.append(ChartPoint(timestamp: now, value: speed))
        channel.speedHistory = Array(channel.speedHistory.suffix(60))
        guard channel.httpOK else { channels[i] = channel; return }
        channel.speedMbps = speed
        channel.lastSpeedTestAt = now
        channel.score = InterfaceProber.computeHealthScore(avgPingMs: channel.avgPingMs, jitterMs: channel.jitterMs,
            packetLossPct: channel.packetLossPct, httpOK: true, speedMbps: speed, ttfbMs: channel.ttfbMs)
        channel.status = InterfaceProber.classifyStatus(score: channel.score, httpOK: true,
            packetLossPct: channel.packetLossPct, avgPingMs: channel.avgPingMs)
        self.channels[i] = channel
    }

    private func handleSwitchOutcome(
        _ outcome: SwitchOutcome,
        fromName: String,
        toChannel: NetworkChannel,
        reason: String,
        isHomeFailback: Bool = false,
        isManual: Bool = false
    ) {
        Diagnostics.shared.log(isManual ? "manual switch" : "automatic switch")
        switch outcome {
        case .success:
            Diagnostics.shared.log("route confirmed")
            lastError = nil
            resetStreaks()
            resetEvidence()
            discovery.invalidate()
            lastSwitchAt = clock()
            lastManagedDevice = !isManual && settings.matchesBackupDevice(toChannel) ? toChannel.interfaceName : nil
            failedAt.removeValue(forKey: toChannel.interfaceName)
            channels = channels.map { item in
                var updated = item
                updated.isActive = item.interfaceName == toChannel.interfaceName
                return updated
            }
            let event = SwitchEvent(
                fromName: fromName,
                toName: toChannel.displayName,
                reason: reason
            )
            events.insert(event, at: 0)
            if events.count > 20 {
                events.removeLast(events.count - 20)
            }
            if testRoute != nil { return }
            if isHomeFailback || hasNotifiedHomeDown && toChannel.isHomeWiFi {
                hasNotifiedHomeDown = false
                notifier.send(
                    title: l10n.notifHomeTitle,
                    body: l10n.notifHomeBody(toChannel.displayName)
                )
            } else if !isManual {
                notifier.send(
                    title: l10n.notifSwitchedTitle(toChannel.displayName),
                    body: reason
                )
            }
        case .needsAuthorization:
            Diagnostics.shared.log("authorization needed")
            isAuthorized = false
            lastError = l10n.errAuthRequired
        case .failed(let msg):
            Diagnostics.shared.log("route failed")
            discovery.invalidate()
            failedAt[toChannel.interfaceName] = clock()
            lastError = msg
        }
    }

    private func applySettingsToChannels() {
        let updated = channels.map { item -> NetworkChannel in
            var ch = item
            ch.customName = settings.customNamesByKey[ch.policyKey]
            ch.isHomeWiFi = isHomeInterface(ch.interfaceName, kind: ch.kind, ssid: ch.ssid)
            return ch
        }
        if updated != channels { channels = updated }
    }

    private func isHomeInterface(item: DiscoveredInterface) -> Bool {
        isHomeInterface(item.interfaceName, kind: item.kind, ssid: item.ssid)
    }

    private func isHomeInterface(_ interface: String, kind: ChannelKind, ssid: String?) -> Bool {
        // A Wi-Fi interface persists across networks. Its name alone must
        // never turn an unknown network into the primary connection.
        if kind == .wifi {
            guard let ssid, !ssid.isEmpty, ssid != "<redacted>" else { return false }
            return WiFiSSID.same(ssid, settings.homeWiFiSSID)
        }
        return settings.manualHomeInterfaces.contains(interface)
    }

    // MARK: - Pure Failover Decision Engine (Unit-Testable)

    nonisolated public static func backupProbeIntervalMultiplier(
        activeScore: Int,
        activeLossPct: Double,
        adaptiveEnabled: Bool
    ) -> Int {
        guard adaptiveEnabled else { return 1 }
        if activeScore >= 70 && activeLossPct < 5.0 { return 4 }
        if activeScore >= 40 && activeLossPct < 10.0 { return 2 }
        return 1
    }

    nonisolated public static func evaluateFailoverDecision(_ input: FailoverDecisionInput) -> FailoverDecisionOutput {
        guard input.mode == .auto else {
            return FailoverDecisionOutput(
                targetInterface: nil,
                reason: nil,
                isHomeFailback: false,
                nextEmergencyBadStreak: 0,
                nextBetterCandidateStreak: [:],
                nextHomeHealthyStreak: 0
            )
        }

        let switchable = input.channels.filter { $0.isSwitchable }
        guard switchable.count >= 2, let active = switchable.first(where: { $0.interfaceName == input.activeInterface }) else {
            return FailoverDecisionOutput(
                targetInterface: nil,
                reason: nil,
                isHomeFailback: false,
                nextEmergencyBadStreak: 0,
                nextBetterCandidateStreak: [:],
                nextHomeHealthyStreak: 0
            )
        }

        // A named home policy has no authority over an unrelated Wi-Fi or service.
        let namedBackup = active.kind == .wifi && input.settings.backupRank(active) != nil
        if input.settings.routingPolicy == .preferHome, !input.settings.homeWiFiSSID.isEmpty,
           !active.isHomeWiFi && !namedBackup && !input.settings.matchesBackupDevice(active) {
            return FailoverDecisionOutput(targetInterface: nil, reason: nil, isHomeFailback: false,
                nextEmergencyBadStreak: 0, nextBetterCandidateStreak: [:], nextHomeHealthyStreak: 0)
        }

        let backups = switchable.filter { candidate in
            guard candidate.interfaceName != active.interfaceName,
                  input.settings.links[candidate.policyKey]?.allowAutomatic != false else { return false }
            if input.settings.routingPolicy != .preferHome || candidate.isHomeWiFi { return true }
            if input.settings.homeWiFiSSID.isEmpty && input.settings.manualHomeInterfaces.isEmpty { return true }
            return input.settings.matchesBackupDevice(candidate)
        }
        let preferHome = input.settings.routingPolicy == .preferHome
        func stableHome(_ ch: NetworkChannel) -> Bool {
            ch.httpOK && ch.effectiveLoss <= 2 && ch.score >= 60 &&
                (ch.avgPingMs ?? ch.ttfbMs ?? 999) < (ch.icmpUnavailable ? 600 : 150) &&
                (input.settings.speedtestIntervalSec == 0 || input.settings.links[ch.policyKey]?.automaticTests == false ||
                 (ch.freshSpeed(at: input.now, settings: input.settings) ?? 0) >= 3)
        }

        let managedHome = switchable.first { $0.limitedHome(input.settings) }
        let cooling = input.now.timeIntervalSince(input.lastSwitchAt ?? .distantPast) < input.settings.antiFlapCooldownSec
        // Never interpret repeated health checks of the same speed sample as confirmations.
        if let home = managedHome, !cooling, input.freshlyProbedInterfaces.contains(home.interfaceName) {
            var target: NetworkChannel?
            let atHome = active.interfaceName == home.interfaceName
            if atHome && home.needsBackup(at: input.now, settings: input.settings) {
                target = backups.filter { candidate in
                    input.freshlyProbedInterfaces.contains(candidate.interfaceName) &&
                    candidate.usableBackup(at: input.now, settings: input.settings)
                }.sorted { $0.preferredBackup(over: $1, settings: input.settings) }.first
            } else if !atHome && backups.contains(where: { $0.interfaceName == home.interfaceName }) &&
                home.healthyForReturn(input.settings) &&
                home.transferEvidence.confirms(.recovered, at: input.now, settings: input.settings) {
                target = home
            }
            if let target {
                return FailoverDecisionOutput(targetInterface: target.interfaceName,
                    reason: atHome ? input.settings.lowSpeedReason : L10n(lang: input.settings.language).reasonHomeRecovered,
                    isHomeFailback: !atHome, nextEmergencyBadStreak: 0, nextBetterCandidateStreak: [:], nextHomeHealthyStreak: 0)
            }
        }

        // 1. Home Wi-Fi Priority Failback
        var nextHomeStreak = input.homeHealthyStreak
        if preferHome, managedHome == nil, !active.isHomeWiFi, let home = backups.first(where: { $0.isHomeWiFi }) {
            if input.freshlyProbedInterfaces.contains(home.interfaceName) {
                if stableHome(home) {
                    nextHomeStreak += 1
                    if nextHomeStreak >= 3 && !cooling {
                        let l = L10n(lang: input.settings.language)
                        return FailoverDecisionOutput(
                            targetInterface: home.interfaceName,
                            reason: l.reasonHomeRecovered,
                            isHomeFailback: true,
                            nextEmergencyBadStreak: 0,
                            nextBetterCandidateStreak: [:],
                            nextHomeHealthyStreak: 0
                        )
                    }
                } else {
                    nextHomeStreak = 0
                }
            }
        } else {
            nextHomeStreak = 0
        }

        // 2. Emergency Failover (active channel down or high packet loss, with 15s anti-ping-pong cooldown)
        let inEmergencyCooldown: Bool = {
            guard let last = input.lastSwitchAt else { return false }
            return input.now.timeIntervalSince(last) < 15.0
        }()
        let isActiveEmergency = !active.httpOK || active.effectiveLoss >= input.settings.emergencyLossThresholdPct || active.status == .offline
        var nextEmergencyStreak = input.emergencyBadStreak
        if input.freshlyProbedInterfaces.contains(active.interfaceName) {
            if isActiveEmergency {
                nextEmergencyStreak += 1
                if nextEmergencyStreak >= input.settings.failoverChecks && !inEmergencyCooldown {
                    if let bestBackup = backups
                        .filter({ candidate in
                            input.freshlyProbedInterfaces.contains(candidate.interfaceName) &&
                            // A working but slow home Wi-Fi is preferable to a failed USB link.
                            candidate.usableBackup(at: input.now, settings: input.settings,
                                                   allowSlowHome: preferHome && !active.httpOK) &&
                            (!active.httpOK || candidate.score >= active.score + 15 ||
                             (preferHome && active.isHomeWiFi && input.settings.matchesBackupDevice(candidate)))
                        })
                        .sorted(by: {
                            $0.preferredBackup(over: $1, settings: input.settings)
                        })
                        .first {
                        let l = L10n(lang: input.settings.language)
                        return FailoverDecisionOutput(
                            targetInterface: bestBackup.interfaceName,
                            reason: !active.httpOK ? l.reasonLinkLost : l.reasonPacketLoss(Metric.rounded(active.packetLossPct)),
                            isHomeFailback: bestBackup.isHomeWiFi,
                            nextEmergencyBadStreak: 0,
                            nextBetterCandidateStreak: [:],
                            nextHomeHealthyStreak: nextHomeStreak
                        )
                    }
                }
            } else {
                nextEmergencyStreak = 0
            }
        }

        // 3. Smart Upgrade (anti-flap cooldown + consistent superiority over 4 cycles)
        let inCooldown: Bool = {
            guard let last = input.lastSwitchAt else { return false }
            return input.now.timeIntervalSince(last) < input.settings.antiFlapCooldownSec
        }()

        var nextBetter = input.betterCandidateStreak
        if (preferHome && !input.settings.homeWiFiSSID.isEmpty) || managedHome != nil || inCooldown || input.settings.routingPolicy == .failoverOnly || (preferHome && active.isHomeWiFi && stableHome(active)) {
            return FailoverDecisionOutput(
                targetInterface: nil,
                reason: nil,
                isHomeFailback: false,
                nextEmergencyBadStreak: nextEmergencyStreak,
                nextBetterCandidateStreak: [:],
                nextHomeHealthyStreak: nextHomeStreak
            )
        }

        var chosenUpgrade: NetworkChannel?
        for candidate in backups {
            guard input.freshlyProbedInterfaces.contains(candidate.interfaceName) else {
                continue
            }

            let scoreDiff = candidate.score - active.score
            let candidateSpeed = candidate.freshSpeed(at: input.now, settings: input.settings)
            let activeSpeed = active.freshSpeed(at: input.now, settings: input.settings)
            let speedAdvantageOK = (candidateSpeed ?? 0) >= (activeSpeed ?? .infinity) * 1.8

            if candidate.httpOK && candidate.status == .healthy && scoreDiff >= input.settings.smartUpgradeScoreDelta && speedAdvantageOK {
                let count = (nextBetter[candidate.interfaceName] ?? 0) + 1
                nextBetter[candidate.interfaceName] = count
                if count >= 4 {
                    if chosenUpgrade == nil || candidate.score > chosenUpgrade!.score {
                        chosenUpgrade = candidate
                    }
                }
            } else {
                nextBetter[candidate.interfaceName] = 0
            }
        }

        if let upgrade = chosenUpgrade {
            let l = L10n(lang: input.settings.language)
            return FailoverDecisionOutput(
                targetInterface: upgrade.interfaceName,
                reason: l.reasonFaster(newScore: upgrade.score, oldScore: active.score),
                isHomeFailback: upgrade.isHomeWiFi,
                nextEmergencyBadStreak: 0,
                nextBetterCandidateStreak: [:],
                nextHomeHealthyStreak: 0
            )
        }

        return FailoverDecisionOutput(
            targetInterface: nil,
            reason: nil,
            isHomeFailback: false,
            nextEmergencyBadStreak: nextEmergencyStreak,
            nextBetterCandidateStreak: nextBetter,
            nextHomeHealthyStreak: nextHomeStreak
        )
    }
}

// MARK: - Managed connections and the shared Wi-Fi interface
extension FailoverEngine {
    var canReturnHome: Bool { radioSession?.matches(settings) == true && activeChannel?.kind == .wifi }

    var canTryWiFi: Bool { settings.wifiBackups.first.map { canTryWiFi($0) } ?? false }

    func canTryWiFi(_ config: WirelessSettings) -> Bool {
        let target = BackupTarget.wifi(config)
        return settings.wirelessReady && config.configured(home: settings.homeWiFiSSID) &&
            settings.backups.contains(target) && config.usesSavedWiFi && wifiChecks[target.id] == .visible &&
            activeChannel?.ssid?.utf8.elementsEqual(settings.homeWiFiSSID.utf8) == true &&
            radioSession == nil && mode != .locked && !isSwitching
    }

    func tryWiFiAndReturn() {
        if let first = settings.wifiBackups.first { tryWiFiAndReturn(first) }
    }

    func tryWiFiAndReturn(_ config: WirelessSettings) {
        guard canTryWiFi(config), !sleeping, !stopped else { return }
        let home = settings.homeWiFiSSID
        guard radio.currentSSID()?.utf8.elementsEqual(home.utf8) == true else { return }
        trialName = config.deviceName
        trial = .connecting
        launchRadio {
            var returning = false
            do {
                try await self.connectWiFi(config, reason: self.l10n.t("Test switch", "Пробное переключение"))
                guard let session = self.radioSession else { throw HotspotFailure.changed }
                returning = true
                self.trial = .returning
                try await self.checkHome(session, manual: true)
                self.trial = .passed
            } catch {
                if Task.isCancelled {
                    self.trial = nil
                } else {
                    let reason = error as? HotspotFailure ?? .verification
                    self.trial = .failed(reason, returning: returning)
                    self.rememberFailure(reason, config: config)
                }
                throw error
            }
        }
    }

    func returnHomeNow() {
        guard mode != .locked, !stopped, !sleeping, !isSwitching, let session = radioSession,
              session.matches(settings), WiFiSSID.same(radio.currentSSID(), session.phoneSSID) else { return }
        launchRadio { try await self.checkHome(session, manual: true) }
    }

    // Discovery omits an interface without an IPv4 address. A recent observation of
    // the managed Wi-Fi is required before acting on an actual disconnection.
    private func observeWiFiPath() {
        let home = settings.homeWiFiSSID
        if activeChannel?.interfaceName != lastManagedDevice && activeChannel != nil { lastManagedDevice = nil }
        if let session = radioSession, let name = channels.first(where: { $0.kind == .wifi })?.ssid,
           !name.utf8.elementsEqual(session.phoneSSID.utf8) {
            radioSession = nil
            wirelessStatus = ""
        }
        guard mode == .auto, settings.routingPolicy == .preferHome, !home.isEmpty else {
            lastManagedWiFiAt = nil
            missingRouteChecks = 0
            return
        }
        let expected = radioSession?.phoneSSID ?? home
        if let active = activeChannel {
            missingRouteChecks = 0
            let onManagedWiFi = active.kind == .wifi && active.ssid?.utf8.elementsEqual(expected.utf8) == true
            let managedDevice = settings.matchesBackupDevice(active) && lastSwitchAt != nil &&
                active.interfaceName == lastManagedDevice
            lastManagedWiFiAt = onManagedWiFi || managedDevice ? clock() : nil
            return
        }
        let name = radio.currentSSID()
        let age = clock().timeIntervalSince(lastManagedWiFiAt ?? .distantPast)
        let recentlyDisconnected = name == nil && !channels.contains(where: { $0.kind == .wifi }) &&
            (injectedRadio != nil || isWiFiLocationAuthorized) && (0...90).contains(age)
        if name?.utf8.elementsEqual(expected.utf8) == true || recentlyDisconnected {
            missingRouteChecks = min(settings.failoverChecks, missingRouteChecks + 1)
        } else {
            missingRouteChecks = 0
            lastManagedWiFiAt = nil
        }
    }

    private func clearBackupPrompt() {
        if backupPrompt != nil { backupPrompt = nil }
        lastBackupPromptAt = nil
    }

    // A warning stays visible, but only one notification is sent for each incident.
    private func offerBackupHelp() {
        guard !sleeping, !stopped, mode == .auto, settings.routingPolicy == .preferHome else { return }
        let l = l10n
        let hint: String
        if settings.backups.isEmpty {
            hint = l.t("Add a backup in Settings.", "Добавь резерв в настройках.")
        } else if settings.hasDeviceBackups && !isAuthorized && testRoute == nil &&
                  channels.contains(where: { settings.matchesBackupDevice($0) && $0.httpOK }) {
            hint = l.t("Allow device switching in Settings.", "Разреши переход на устройство в настройках.")
        } else if let device = channels.first(where: { settings.matchesBackupDevice($0) && $0.httpOK &&
            !$0.isActive && !canRetry($0.interfaceName, now: clock()) }) {
            hint = device.connectionName + " · " + l.errDeviceRoute
        } else if channels.contains(where: { settings.matchesBackupDevice($0) && $0.isUSBPhone }) {
            hint = l.t("Check cellular data and Personal Hotspot on the connected phone.",
                       "Проверь мобильные данные и режим модема на подключённом телефоне.")
        } else if settings.backups.contains(where: { if case .device(let key) = $0 { return key.hasPrefix("usb:") }; return false }) {
            hint = l.t("Connect a phone over USB and enable Personal Hotspot.",
                       "Подключи телефон по USB и включи режим модема.")
        } else {
            hint = l.t("Check the listed connections or turn on Personal Hotspot.",
                       "Проверь резервные подключения или включи режим модема на телефоне.")
        }
        if backupPrompt != hint { backupPrompt = hint }
        guard lastBackupPromptAt == nil else { return }
        lastBackupPromptAt = clock()
        if let testHint { testHint(hint) }
        else if injectedRadio == nil {
            notifier.send(title: l.t("No usable backup", "Нет доступных резервов"), body: hint)
        }
    }

    // A failed attempt delays only that destination. Re-evaluate the pause
    // on every cycle so editing it or losing the active link takes effect now.
    private func canRetry(_ key: String, now: Date) -> Bool {
        guard let failure = failedAt[key] else { return true }
        let outage = missingRouteChecks >= settings.failoverChecks || activeBadChecks >= settings.failoverChecks ||
            activeChannel.map { !$0.httpOK || $0.status == .offline || $0.effectiveLoss >= settings.emergencyLossThresholdPct } == true
        let pause = outage ? 15 : max(15, settings.antiFlapCooldownSec)
        return now.timeIntervalSince(failure) >= pause
    }

    private func canRoute(_ channel: NetworkChannel, now: Date) -> Bool {
        (isAuthorized || testRoute != nil) && channel.isSwitchable &&
        canRetry(channel.interfaceName, now: now) &&
        settings.links[channel.policyKey]?.allowAutomatic != false
    }

    private func changeRoute(_ channel: NetworkChannel) async -> SwitchOutcome {
        if let testRoute { return await testRoute(channel) }
        return await switcher.switchTo(channel: channel)
    }

    private func chooseRoute(_ channel: NetworkChannel, reason: String) async -> Bool {
        let from = activeChannel?.displayName ?? settings.homeWiFiSSID
        let outcome = await changeRoute(channel)
        handleSwitchOutcome(outcome, fromName: from, toChannel: channel, reason: reason,
                            isHomeFailback: channel.isHomeWiFi)
        if case .success = outcome {
            if channel.isHomeWiFi { radioSession = nil }
            return true
        }
        return false
    }

    private enum Candidate {
        case route(NetworkChannel)
        case associate(WirelessSettings)
    }

    // One ordered plan for every kind of standby. Only the configured entries
    // are eligible. Two independent phones can match a generic USB entry.
    private func candidates(now: Date, fresh: Set<String>) -> [Candidate] {
        var seen = Set<String>()
        var result = [Candidate]()
        for target in settings.backups {
            switch target {
            case .device:
                let matches = channels.filter {
                    target.matches($0) && !$0.isHomeWiFi && !$0.isActive &&
                    fresh.contains($0.interfaceName) && canRoute($0, now: now) &&
                    $0.usableBackup(at: now, settings: settings)
                }.sorted { $0.preferredBackup(over: $1, settings: settings) }
                for channel in matches where seen.insert(channel.interfaceName).inserted {
                    result.append(.route(channel))
                }
            case .wifi(let config):
                guard config.configured(home: settings.homeWiFiSSID),
                      settings.links["ssid:" + config.deviceName]?.allowAutomatic != false,
                      blockedKeychains[target.id] == nil,
                      canRetry(target.id, now: now) else { continue }
                if let associated = channels.first(where: target.matches) {
                    if !associated.isActive && fresh.contains(associated.interfaceName) &&
                        canRoute(associated, now: now) && associated.usableBackup(at: now, settings: settings) &&
                        seen.insert(associated.interfaceName).inserted {
                        result.append(.route(associated))
                    }
                    continue
                }
                if radioSession?.configuration(in: settings) == config { continue }
                if case .failed(let reason) = wifiChecks[target.id], now < nextScan {
                    switch reason {
                    case .noNetwork, .location, .unknownHome, .unknownPhone, .radio, .security, .sameNetwork:
                        continue
                    default: break
                    }
                }
                if !config.usesSavedWiFi && !radio.devices.contains(where: { $0.id == config.deviceID }) { continue }
                result.append(.associate(config))
            }
        }
        return result
    }

    private func manageConnections(_ decision: FailoverDecisionOutput, now: Date, fresh: Set<String>) async -> Bool {
        guard mode == .auto, !isSwitching, !stopped, !sleeping, !networkChanged else { return false }
        let active = activeChannel
        let lost = missingRouteChecks >= settings.failoverChecks
        let home = channels.first(where: { $0.isHomeWiFi && fresh.contains($0.interfaceName) })
        if failingConnection != active?.connectionID {
            activeBadChecks = 0
            failingConnection = active?.connectionID
        }
        if let active {
            guard fresh.contains(active.interfaceName) else { return false }
            if active.kind == .wifi {
                guard let name = radio.currentSSID(), active.ssid?.utf8.elementsEqual(name.utf8) == true,
                      active.isHomeWiFi || WiFiSSID.same(radioSession?.phoneSSID, name) else {
                    clearBackupPrompt()
                    activeBadChecks = 0
                    return false
                }
            } else if !settings.matchesBackupDevice(active) && !active.isHomeWiFi {
                clearBackupPrompt()
                return false
            }
            let bad = !active.httpOK || active.effectiveLoss >= settings.emergencyLossThresholdPct || active.status == .offline
            activeBadChecks = bad ? min(activeBadChecks + 1, settings.failoverChecks) : 0
        } else if !lost { return false }

        let age = now.timeIntervalSince(lastSwitchAt ?? .distantPast)
        let emergency = lost || activeBadChecks >= settings.failoverChecks
        let slow = active.map { ch in
            settings.thresholdPolicy && settings.links[ch.policyKey]?.automaticTests != false &&
            ch.transferEvidence.confirms(.low, at: now, settings: settings)
        } ?? false
        let triggered = (emergency && age >= 15) || (slow && age >= settings.antiFlapCooldownSec)

        // The primary always wins once recovery is confirmed, regardless of
        // where the active backup appears in the list.
        let restored = home.map { ch in
            if ch.limitedHome(settings) {
                return ch.healthyForReturn(settings) && ch.transferEvidence.confirms(.recovered, at: now, settings: settings)
                    && age >= settings.antiFlapCooldownSec
            }
            return decision.isHomeFailback && decision.targetInterface == ch.interfaceName && !emergency
        } ?? false
        if let home, !home.isActive, restored, canRoute(home, now: now) {
            isSwitching = true
            defer { isSwitching = false }
            if await chooseRoute(home, reason: l10n.reasonHomeRecovered) { return true }
        }

        if !triggered {
            if !slow && !emergency { clearBackupPrompt() }
            // With a separate device running, give the radio back to the primary
            // so that it can be sampled in parallel without moving the default route.
            if let session = radioSession, let config = session.configuration(in: settings),
               blockedKeychains[BackupTarget.wifi(config).id] == nil, now >= wirelessCooldown,
               settings.links["ssid:" + session.home]?.allowAutomatic != false,
               let active, WiFiSSID.same(radio.currentSSID(), session.phoneSSID) {
                if active.kind != .wifi {
                    launchRadio {
                        try await self.joinPrimary(session.home, via: config)
                        self.radioSession = nil
                    }
                    return true
                }
                if age >= settings.antiFlapCooldownSec, session.mayReturn(settings, ssid: active.ssid, now: now, mode: mode) {
                    launchRadio { try await self.checkHome(session, manual: false) }
                    return true
                }
            }
            return false
        }

        var plan = candidates(now: now, fresh: fresh)
        // No other usable backup? A reachable, slow home connection can
        // restore service after the active device loses internet completely.
        if emergency, active?.httpOK == false, let home, !home.isActive,
           canRoute(home, now: now), home.usableBackup(at: now, settings: settings, allowSlowHome: true) {
            plan.append(.route(home))
        }
        let reason = slow && !emergency ? settings.lowSpeedReason : l10n.reasonLinkLost
        let failedSession = radioSession
        let original = active?.connectionID
        for (index, candidate) in plan.enumerated() {
            guard mode == .auto, !stopped, !sleeping, !networkChanged,
                  activeChannel?.connectionID == original else { return false }
            switch candidate {
            case .route(let device):
                isSwitching = true
                let ok = await chooseRoute(device, reason: device.isHomeWiFi ? l10n.reasonLinkLost : reason)
                isSwitching = false
                if ok { return true }
            case .associate:
                let remaining = Array(plan[index...])
                launchRadio {
                    try await self.tryAlternatives(remaining, reason: reason, session: failedSession,
                                                   backupDown: emergency, disconnected: lost)
                }
                return true
            }
        }
        if let session = failedSession, let config = session.configuration(in: settings),
           blockedKeychains[BackupTarget.wifi(config).id] == nil, now >= wirelessCooldown,
           settings.links["ssid:" + session.home]?.allowAutomatic != false {
            launchRadio { try await self.checkHome(session, manual: false, backupDown: emergency) }
            return true
        }
        if !emergency && active?.isHomeWiFi != true { return false }
        offerBackupHelp()
        return false
    }
    private func recordWirelessSwitch(from: String, to: String, reason: String) {
        wirelessStatus = reason
        lastManagedDevice = nil
        lastSwitchAt = clock()
        wirelessCooldown = clock().addingTimeInterval(15)
        lastError = nil
        resetStreaks()
        resetEvidence()
        events.insert(SwitchEvent(fromName: from, toName: to, reason: reason), at: 0)
        events = Array(events.prefix(20))
        if injectedRadio == nil { notifier.send(title: l10n.notifSwitchedTitle(to), body: reason) }
    }


    private func tryAlternatives(_ plan: [Candidate], reason: String, session: WirelessSession?,
                                 backupDown: Bool, disconnected: Bool) async throws {
        for option in plan {
            try Task.checkCancellation()
            guard mode == .auto, !stopped, !sleeping else { return }
            switch option {
            case .associate(let config):
                do {
                    try await connectWiFi(config, reason: reason, disconnected: disconnected)
                    return
                } catch {
                    try Task.checkCancellation()
                    let failure = error as? HotspotFailure ?? .verification
                    if failure == .changed { throw failure }
                    rememberFailure(failure, config: config)
                }
            case .route(let device):
                // Association may have taken seconds; a cabled device could
                // have disappeared during that time. Never use a stale probe.
                guard canRoute(device, now: clock()), let item = await discover().first(where: device.matches),
                      item.interfaceName == device.interfaceName else { continue }
                let check = await prober.probeHealth(interface: item.interfaceName,
                                                     targetHost: settings.pingTargetHost, packetCount: 2)
                try Task.checkCancellation()
                guard check.httpOK, (check.ping.packetLossPct < settings.emergencyLossThresholdPct ||
                    (check.ping.avgMs == nil && check.ping.packetLossPct >= 99.9)) else { continue }
                if await chooseRoute(device, reason: reason) { return }
            }
        }
        if let session, let config = session.configuration(in: settings),
           blockedKeychains[BackupTarget.wifi(config).id] == nil, clock() >= wirelessCooldown,
           settings.links["ssid:" + session.home]?.allowAutomatic != false {
            try await checkHome(session, manual: false, backupDown: backupDown)
            return
        }
        offerBackupHelp()
    }

    private func launchRadio(_ operation: @escaping @MainActor () async throws -> Void) {
        guard wirelessTask == nil, !isSwitching else { return }
        scanTask?.cancel()
        scanTask = nil
        isSwitching = true
        wirelessTask = Task { @MainActor in
            defer {
                wirelessTask = nil
                isSwitching = false
                activeBadChecks = 0
                discovery.invalidate()
                if !stopped && !sleeping {
                    networkChanged = true
                    Task { [weak self] in await self?.runProbeCycle(forceSpeedtest: false) }
                }
            }
            if let pending = speedTask { await pending.value }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch is CancellationError {
                wirelessStatus = ""
            } catch {
                guard !Task.isCancelled else { return }
                wirelessStatus = (error as? HotspotFailure)?.message(l10n) ?? error.localizedDescription
                wirelessCooldown = clock().addingTimeInterval(30)
            }
        }
    }

    // Wait for DHCP on the expected SSID and verify HTTPS on that interface.
    // If an independent device is still the default, promote Wi-Fi only after
    // verification. Otherwise a working replacement could never take over.
    private func checkedWiFi(_ ssid: String) async throws -> DiscoveredInterface {
        var probes = 0
        var waitingForRoute = 0
        while waitingForRoute < 20 {
            try Task.checkCancellation()
            if let current = radio.currentSSID(), !current.utf8.elementsEqual(ssid.utf8) { throw HotspotFailure.changed }
            discovery.invalidate()
            let items = await discover()
            let route = items.first(where: { $0.isPrimaryDefaultRoute })
            let otherRoute = route.map { item in
                channels.contains { $0.interfaceName == item.interfaceName && settings.matchesBackupDevice($0) }
            } ?? false
            if let item = items.first(where: {
                $0.kind == .wifi && ($0.isPrimaryDefaultRoute || otherRoute) && $0.ssid?.utf8.elementsEqual(ssid.utf8) == true
            }), !item.ipAddress.hasPrefix("169.254.") {
                probes += 1
                let check = await prober.probeHealth(interface: item.interfaceName,
                    targetHost: settings.pingTargetHost, packetCount: 2)
                try Task.checkCancellation()
                guard radio.currentSSID()?.utf8.elementsEqual(ssid.utf8) == true else { throw HotspotFailure.changed }
                if check.httpOK {
                    if !item.isPrimaryDefaultRoute {
                        let channel = NetworkChannel(interfaceName: item.interfaceName, serviceName: item.serviceName,
                            ipAddress: item.ipAddress, gateway: item.gateway, ssid: ssid, kind: .wifi, customName: nil,
                            isActive: false, isHomeWiFi: WiFiSSID.same(ssid, settings.homeWiFiSSID), status: .healthy,
                            score: 0, avgPingMs: check.ping.avgMs, jitterMs: check.ping.jitterMs,
                            packetLossPct: check.ping.packetLossPct, httpOK: true, ttfbMs: check.ttfbMs, speedMbps: nil,
                            lastSpeedTestAt: nil, lastProbeAt: clock(), history: [])
                        guard canRoute(channel, now: clock()), case .success = await changeRoute(channel) else {
                            throw HotspotFailure.noRoute
                        }
                    }
                    return item
                }
                if probes == 3 { throw HotspotFailure.noInternet }
            } else {
                waitingForRoute += 1
            }
            try await Task.sleep(nanoseconds: injectedRadio == nil ? 650_000_000 : 1_000_000)
        }
        throw HotspotFailure.noRoute
    }

    private func makeSession(phone: String, config: WirelessSettings) -> WirelessSession {
        WirelessSession(phoneSSID: phone, deviceID: config.deviceID, home: settings.homeWiFiSSID,
            nextCheck: clock().addingTimeInterval(Double(settings.retryMinutes) * 60))
    }

    private func joinBackup(_ config: WirelessSettings) async throws -> String {
        try Task.checkCancellation()
        guard settings.wirelessReady, settings.wifiBackups.contains(config),
              config.configured(home: settings.homeWiFiSSID) else { throw HotspotFailure.changed }
        if config.usesSavedWiFi {
            let actual = try await radio.joinSavedPhone(ssid: config.deviceName, useKeychain: settings.allowsKeychain(for: config))
            guard actual.utf8.elementsEqual(config.deviceName.utf8) else { throw HotspotFailure.verification }
            return actual
        }
        return try await radio.joinPhone(id: config.deviceID)
    }

    private func joinPrimary(_ home: String, via config: WirelessSettings) async throws {
        try Task.checkCancellation()
        guard home.utf8.elementsEqual(settings.homeWiFiSSID.utf8) else { throw HotspotFailure.changed }
        do {
            try await radio.joinHome(ssid: home, useKeychain: settings.allowsKeychain(for: config))
        } catch {
            if let failure = error as? HotspotFailure, failure == .keychainDenied || failure == .keychainMissing {
                rememberFailure(failure, config: config)
            }
            throw error
        }
    }

    private func connectWiFi(_ config: WirelessSettings, reason: String, disconnected: Bool = false) async throws {
        let home = settings.homeWiFiSSID
        let current = radio.currentSSID()
        let previous = radioSession
        let priorName = previous?.phoneSSID ?? home
        let from = activeChannel?.connectionName ?? priorName
        guard current?.utf8.elementsEqual(priorName.utf8) == true ||
                (current == nil && ((disconnected && missingRouteChecks >= settings.failoverChecks && activeChannel == nil) ||
                activeChannel.map(settings.matchesBackupDevice) == true)) else {
            throw HotspotFailure.changed
        }
        wirelessStatus = l10n.t("Connecting to ", "Подключаюсь к ") + config.deviceName + "…"
        let name = try await joinBackup(config)
        guard !WiFiSSID.same(name, home) else { throw HotspotFailure.changed }
        do {
            _ = try await checkedWiFi(name)
        } catch {
            if !Task.isCancelled, radio.currentSSID()?.utf8.elementsEqual(name.utf8) == true {
                if let original = previous?.configuration(in: settings) {
                    _ = try await joinBackup(original)
                } else {
                    try await joinPrimary(home, via: config)
                }
            }
            throw error
        }
        let key = BackupTarget.wifi(config).id
        joinFailures.removeValue(forKey: key)
        failedAt.removeValue(forKey: key)
        wifiChecks[key] = .visible
        radioSession = makeSession(phone: name, config: config)
        recordWirelessSwitch(from: from, to: name, reason: reason)
    }

    private func checkHome(_ session: WirelessSession, manual: Bool, backupDown: Bool = false) async throws {
        let current = radio.currentSSID()
        guard let config = session.configuration(in: settings), current?.utf8.elementsEqual(session.phoneSSID.utf8) == true ||
                (backupDown && current == nil && missingRouteChecks >= settings.failoverChecks && activeChannel == nil) else {
            throw HotspotFailure.changed
        }
        let home = session.home
        radioSession = makeSession(phone: session.phoneSSID, config: config)
        wirelessStatus = l10n.t("Checking home Wi-Fi…", "Проверяю основную сеть…")
        do {
            try await joinPrimary(home, via: config)
            let item = try await checkedWiFi(home)
            let key = "ssid:" + home
            let policy = settings.links[key] ?? LinkPolicy()
            // A working but slow home link is preferable to a failed standby.
            if !manual && !backupDown && settings.thresholdPolicy && policy.automaticTests {
                refreshUsage()
                guard policy.dailyMiB == 0 ||
                    (testBytes[key] ?? 0) <= policy.dailyMiB * 1048576 - settings.transferBytes else {
                    throw HotspotFailure.slowHome
                }
                let pair = await prober.probeSpeed(interface: item.interfaceName, sizeKB: settings.speedtestSizeKB)
                accountTransfer(pair, key: key)
                try Task.checkCancellation()
                guard WiFiSSID.same(radio.currentSSID(), home) else { throw HotspotFailure.changed }
                let test = settings.limits.classify(download: pair.failure == nil ? pair.speedMbps : nil,
                                                    upload: pair.uploadFailure == nil ? pair.uploadMbps : nil)
                guard test == .recovered else { throw HotspotFailure.slowHome }
            }
            radioSession = nil
            recordWirelessSwitch(from: session.phoneSSID, to: home, reason: l10n.reasonHomeRecovered)
        } catch {
            // A scan failure usually means we never left the phone. Do not steal a
            // different network selected by the user while the test was running.
            try Task.checkCancellation()
            guard WiFiSSID.same(radio.currentSSID(), home) else { throw error }
            guard !manual && !backupDown else { radioSession = nil; throw error }
            guard session.matches(settings) else { throw HotspotFailure.changed }
            let name = try await joinBackup(config)
            _ = try await checkedWiFi(name)
            radioSession = makeSession(phone: name, config: config)
            recordWirelessSwitch(from: home, to: name, reason: l10n.t("Home Wi-Fi not ready", "Основная сеть пока медленная"))
        }
    }
}

// Readiness is evaluated for each listed target. A visible Wi-Fi has not
// passed an internet check until association, DHCP and HTTPS all succeed.
enum BackupRowState: Equatable { case active, ready, visible, checking, missing }

extension FailoverEngine {
    private func rememberFailure(_ reason: HotspotFailure, config: WirelessSettings) {
        let key = BackupTarget.wifi(config).id
        if reason == .keychainDenied || reason == .keychainMissing {
            if reason == .keychainDenied { settingsStore.deniedWiFiTargets.insert(key) }
            blockedKeychains[key] = reason
        }
        switch reason {
        case .association, .verification, .noRoute, .noInternet: joinFailures[key] = reason
        default: break
        }
        wifiChecks[key] = .failed(reason)
        failedAt[key] = clock()
        nextScan = clock().addingTimeInterval(30)
    }

    private func resetBackupScan() {
        scanTask?.cancel()
        scanTask = nil
        nextScan = .distantPast
        wifiChecks = blockedKeychains.mapValues { .failed($0) }
    }

    private func refreshBackupScan(force: Bool = false) {
        guard settings.wirelessReady, !stopped, !sleeping, !isSwitching,
              scanTask == nil, force || clock() >= nextScan else { return }
        if force && settings.browseHotspots && injectedRadio == nil {
            hotspot.stop()
            hotspot.start()
        }
        let home = settings.homeWiFiSSID
        let candidates = settings.wifiBackups.filter { config in
            config.usesSavedWiFi && config.configured(home: home) &&
            blockedKeychains[BackupTarget.wifi(config).id] == nil &&
            activeChannel?.ssid?.utf8.elementsEqual(config.deviceName.utf8) != true
        }
        nextScan = clock().addingTimeInterval(60)
        guard !candidates.isEmpty else { return }
        let adapter = radio
        scanTask = Task { [weak self] in
            for config in candidates {
                guard !Task.isCancelled else { return }
                let result: WiFiCheck
                do {
                    try await adapter.verifyBackup(home: home, backup: config.deviceName)
                    result = .visible
                } catch {
                    result = .failed(error as? HotspotFailure ?? .scan)
                }
                guard let self, !Task.isCancelled else { return }
                self.wifiChecks[BackupTarget.wifi(config).id] = result
            }
            self?.scanTask = nil
        }
    }

    var backupLabel: String {
        if settings.backups.isEmpty { return l10n.t("None", "Нет") }
        return settings.backups.map { $0.label(l10n) }.joined(separator: ", ")
    }

    private func readyDevice(_ target: BackupTarget) -> NetworkChannel? {
        guard target.wifiConfig == nil, settings.routingPolicy == .preferHome else { return nil }
        let now = clock()
        let ttl = Double(settings.pingIntervalSec * lastBackupMultiplier + 12)
        return channels.filter {
            target.matches($0) && ($0.isActive || canRoute($0, now: now)) &&
            $0.usableBackup(at: now, settings: settings) &&
            now.timeIntervalSince($0.lastProbeAt ?? .distantPast) <= ttl
        }.sorted {
            if $0.isActive != $1.isActive { return $0.isActive }
            return $0.preferredBackup(over: $1, settings: settings)
        }.first
    }

    var readyBackupDevice: NetworkChannel? {
        let ready = settings.backups.compactMap { readyDevice($0) }
        return ready.first(where: { $0.isActive }) ?? ready.first
    }

    private struct Availability {
        var label: String
        var status: String
        var state: BackupRowState
        var why: String?
    }

    private func availability(_ target: BackupTarget) -> Availability {
        let l = l10n
        let name = target.label(l)
        func missing(_ status: String, _ detail: String? = nil) -> Availability {
            Availability(label: name, status: status, state: .missing, why: detail ?? status)
        }
        let unavailable = l.t("Unavailable", "Недоступно")
        let current = activeChannel
        if let active = current, target.matches(active) ||
            (active.kind == .wifi && WiFiSSID.same(active.ssid, radioSession?.phoneSSID) &&
             target.wifiConfig != nil && radioSession?.configuration(in: settings) == target.wifiConfig) {
            guard active.httpOK else { return missing(l.t("No internet", "Нет интернета")) }
            return Availability(label: active.connectionName, status: l.t("In use", "Используется"), state: .active)
        }
        if let config = target.wifiConfig {
            let key = target.id
            if !config.configured(home: settings.homeWiFiSSID) {
                return missing(unavailable, l.t("Choose a different Wi-Fi network.", "Выбери другую сеть Wi-Fi."))
            }
            if settings.links["ssid:" + config.deviceName]?.allowAutomatic == false {
                return missing(l.t("Disabled", "Отключено"), l.t("Switching to this network is disabled.", "Переход на эту сеть отключён."))
            }
            if let error = blockedKeychains[key] ?? joinFailures[key] {
                return missing(l.t("Join failed", "Ошибка подключения"), error.message(l))
            }
            if !config.usesSavedWiFi {
                if case .failed(let reason) = wifiChecks[key], !canRetry(key, now: clock()) {
                    return missing(unavailable, reason.message(l))
                }
                return radio.devices.contains(where: { $0.id == config.deviceID })
                    ? Availability(label: name, status: l.t("Nearby", "Рядом"), state: .visible)
                    : missing(l.t("Not found", "Не найден"), HotspotFailure.noDevice.message(l))
            }
            switch wifiChecks[key] ?? .pending {
            case .pending: return Availability(label: name, status: l.t("Checking…", "Поиск…"), state: .checking)
            case .visible: return Availability(label: name, status: l.t("In range", "В зоне доступа"), state: .visible)
            case .failed(let reason): return missing(l.t("Unavailable", "Недоступна"), reason.message(l))
            }
        }
        if let ready = readyDevice(target) {
            return Availability(label: ready.connectionName, status: l.t("Ready", "Готов"), state: .ready)
        }
        guard let device = channels.first(where: target.matches) else {
            return missing(l.t("Disconnected", "Нет связи"), l.t("Device not connected.", "Устройство не подключено."))
        }
        guard device.httpOK else { return missing(l.t("No internet", "Нет интернета")) }
        if !isAuthorized && testRoute == nil {
            return missing(l.t("Needs access", "Нужен доступ"), l.t("Allow switching in Settings.", "Разреши переход в настройках."))
        }
        if settings.links[device.policyKey]?.allowAutomatic == false {
            return missing(l.t("Disabled", "Отключено"))
        }
        if !canRetry(device.interfaceName, now: clock()) {
            return missing(l.t("Switch failed", "Ошибка переключения"), l.errDeviceRoute)
        }
        return missing(l.t("Not ready", "Не готово"), l.t("Check the device and internet access.", "Проверь устройство и доступ в интернет."))
    }

    func backupRow(_ target: BackupTarget) -> (label: String, status: String, state: BackupRowState) {
        let row = availability(target)
        return (row.label, row.status, row.state)
    }

    private var backupState: (state: BackupRowState, why: String?) {
        guard settings.routingPolicy == .preferHome, !isSwitching else { return (.checking, nil) }
        guard !settings.homeWiFiSSID.isEmpty || !settings.manualHomeInterfaces.isEmpty else {
            return (.missing, l10n.t("Choose the primary network.", "Укажи основную сеть."))
        }
        let rows = settings.backups.map(availability)
        for state in [BackupRowState.active, .ready, .visible, .checking] where rows.contains(where: { $0.state == state }) {
            return (state, nil)
        }
        let message = rows.compactMap { row -> String? in
            guard let why = row.why else { return nil }
            return rows.count == 1 ? why : row.label + " · " + why
        }.joined(separator: "\n")
        return (.missing, rows.isEmpty ? l10n.t("Add a backup in Settings.", "Добавь резерв в настройках.") : message)
    }

    var backupUnavailable: Bool { backupState.state == .missing }
    var backupDetail: String? { backupState.why }
    var backupStatusText: String {
        let l = l10n
        switch backupState.state {
        case .checking: return l.t("Checking backups…", "Проверяю резервы…")
        case .visible: return l.t("Wi-Fi in range. Internet checked on connection.", "Сеть видна. Интернет проверю при подключении.")
        case .ready: return l.t("Backup ready", "Резерв готов")
        case .active: return l.t("Using backup", "Работает резерв")
        case .missing: return l.t("No backup available", "Нет доступных резервов")
        }
    }
}
