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
    var trialMessage: String? {
        let home = settings.homeWiFiSSID
        let backup = settings.wireless.deviceName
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
    @Published private(set) var wifiCheck = WiFiCheck.pending
    private var scanTask: Task<Void, Never>?
    private var keychainFailure: HotspotFailure?
    private var simulatedLocationAccess = false
    @Published private var lastJoinFailure: HotspotFailure?
    private var lastManagedWiFiAt: Date?
    private var missingRouteChecks = 0
    private var nextScan = Date.distantPast
    private var lastBackupPromptAt: Date?
    @Published private var radioSession: WirelessSession?
    private var wirelessTask: Task<Void, Never>?
    private var wirelessCooldown = Date.distantPast
    private var wirelessFailures = 0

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
            if oldValue.routingPolicy != settings.routingPolicy || oldValue.homeWiFiSSID != settings.homeWiFiSSID ||
                oldValue.links != settings.links || oldValue.manualHomeInterfaces != settings.manualHomeInterfaces {
                resetStreaks()
            }
            let changedBackup = oldValue.backupMode != settings.backupMode || oldValue.backupDevice != settings.backupDevice ||
                oldValue.wireless != settings.wireless || oldValue.homeWiFiSSID != settings.homeWiFiSSID ||
                oldValue.routingPolicy != settings.routingPolicy
            if changedBackup || oldValue.limits != settings.limits ||
                oldValue.speedtestIntervalSec != settings.speedtestIntervalSec || oldValue.links != settings.links {
                resetEvidence()
                wirelessTask?.cancel()
                if radioSession?.matches(settings) == false { radioSession = nil }
            }
            if changedBackup {
                lastJoinFailure = nil
                if oldValue.wireless.keychainNetworks != settings.wireless.keychainNetworks {
                    settingsStore.keychainDenied = false
                }
                keychainFailure = settingsStore.keychainDenied && settings.useWiFiKeychain ? .keychainDenied : nil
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
            if oldValue.speedtestIntervalSec != settings.speedtestIntervalSec {
                speedStates = [:]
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
    private var lastSwitchAttemptFailed: Date?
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
        if store.keychainDenied && settings.useWiFiKeychain {
            keychainFailure = .keychainDenied
            wifiCheck = .failed(.keychainDenied)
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
            self.wifiCheck = visible ? .visible : .failed(.noNetwork)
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
                let interval = self.emergencyBadStreak == 1 && self.isAuthorized ? 1 : max(2, self.settings.pingIntervalSec)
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
        wirelessFailures = 0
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
        if userInitiated, keychainFailure != nil {
            settingsStore.keychainDenied = false
            keychainFailure = nil
            trial = nil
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

    public func toggleHomeWiFi(interfaceName: String) {
        guard let ch = channels.first(where: { $0.interfaceName == interfaceName }) else { return }
        if let ssid = ch.ssid, !ssid.isEmpty {
            settings.homeWiFiSSID = settings.homeWiFiSSID == ssid ? "" : ssid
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
        let knownChange = visible != nil && ch.ssid != nil && visible != ch.ssid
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
        let now = Date()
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
            if refreshAll || missingRouteChecks > 0 || emergencyBadStreak > 0 || wirelessFailures > 0 || item.isPrimaryDefaultRoute ||
                currentActive?.needsBackup(at: now, settings: settings) == true ||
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
        let completedAt = Date()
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

        var routeTarget = decision.targetInterface
        if missingRouteChecks >= 2 && completedAt.timeIntervalSince(lastSwitchAt ?? .distantPast) >= 15 {
            routeTarget = updatedChannels.filter {
                settings.matchesBackupDevice($0) && healthResults[$0.interfaceName] != nil &&
                $0.usableBackup(at: completedAt, settings: settings)
            }.sorted { $0.preferredBackup(over: $1, settings: settings) }.first?.interfaceName
        }
        if let targetIface = routeTarget,
           let targetChannel = updatedChannels.first(where: { $0.interfaceName == targetIface }),
           (isAuthorized || testRoute != nil), !isSwitching, completedAt.timeIntervalSince(lastSwitchAttemptFailed ?? .distantPast) >= 15 {
            isSwitching = true
            defer { isSwitching = false }
            let prevName = activeChannel?.displayName ?? settings.homeWiFiSSID
            let outcome: SwitchOutcome
            if let testRoute { outcome = await testRoute(targetChannel) }
            else { outcome = await switcher.switchTo(channel: targetChannel) }
            handleSwitchOutcome(
                outcome,
                fromName: prevName,
                toChannel: targetChannel,
                reason: decision.reason ?? l10n.reasonLinkLost,
                isHomeFailback: decision.isHomeFailback
            )
            if case .success = outcome { return }
        }
        if !stopped && !sleeping && !networkChanged {
            if handleWirelessCycle(now: clock(), fresh: Set(healthResults.keys)) { return }
            scheduleSpeedTests(now: Date(), multiplier: multiplier)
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

    private func testInterval(_ ch: NetworkChannel, multiplier: Int) -> Int {
        let interval = settings.speedtestIntervalSec * (ch.isActive || ch.limitedHome(settings) ? 1 : multiplier)
        if interval > 0 && ch.limitedHome(settings) && ch.transferEvidence.count == 1 &&
            ((ch.isActive && ch.transferEvidence.result == .low) || (!ch.isActive && ch.transferEvidence.result == .recovered)) {
            return min(10, interval)
        }
        return interval
    }

    func linkPolicy(for channel: NetworkChannel) -> LinkPolicy {
        if let configured = settings.links[channel.policyKey] { return configured }
        var policy = LinkPolicy()
        let onHotspot = channel.ssid != nil && (radioSession?.phoneSSID == channel.ssid ||
            (settings.wirelessReady && channel.ssid == settings.wireless.deviceName))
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
            self?.lastDownloadEnded = Date()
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
        let now = Date()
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
            lastSwitchAt = Date()
            lastSwitchAttemptFailed = nil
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
            lastSwitchAttemptFailed = Date()
            lastError = msg
        }
    }

    private func applySettingsToChannels() {
        let updated = channels.map { item -> NetworkChannel in
            var ch = item
            ch.customName = settings.customNamesByKey[ch.policyKey]
            if ch.kind == .wifi, let ssid = ch.ssid, !ssid.isEmpty {
                ch.isHomeWiFi = ssid == settings.homeWiFiSSID
            } else {
                ch.isHomeWiFi = settings.manualHomeInterfaces.contains(ch.interfaceName)
            }
            return ch
        }
        if updated != channels { channels = updated }
    }

    private func isHomeInterface(item: DiscoveredInterface) -> Bool {
        if item.kind == .wifi, let ssid = item.ssid, !ssid.isEmpty {
            return ssid == settings.homeWiFiSSID
        }
        return settings.manualHomeInterfaces.contains(item.interfaceName)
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
        let namedBackup = input.settings.wirelessReady && active.kind == .wifi &&
            active.ssid?.utf8.elementsEqual(input.settings.wireless.deviceName.utf8) == true
        if input.settings.routingPolicy == .preferHome, !input.settings.homeWiFiSSID.isEmpty,
           !active.isHomeWiFi && !namedBackup && !input.settings.matchesBackupDevice(active) {
            return FailoverDecisionOutput(targetInterface: nil, reason: nil, isHomeFailback: false,
                nextEmergencyBadStreak: 0, nextBetterCandidateStreak: [:], nextHomeHealthyStreak: 0)
        }

        let backups = switchable.filter { candidate in
            guard candidate.interfaceName != active.interfaceName,
                  input.settings.links[candidate.policyKey]?.allowAutomatic != false else { return false }
            if input.settings.routingPolicy != .preferHome || candidate.isHomeWiFi { return true }
            if input.settings.homeWiFiSSID.isEmpty && input.settings.backupMode == .automatic { return true }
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
                    if nextHomeStreak >= 3 {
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
                if nextEmergencyStreak >= 2 && !inEmergencyCooldown {
                    if let bestBackup = backups
                        .filter({ candidate in
                            input.freshlyProbedInterfaces.contains(candidate.interfaceName) &&
                            // A working but slow home Wi-Fi is preferable to a failed USB link.
                            candidate.usableBackup(at: input.now, settings: input.settings,
                                                   allowSlowHome: preferHome && !active.httpOK) &&
                            (!active.httpOK || candidate.score >= active.score + 15 ||
                             (preferHome && active.isHomeWiFi && candidate.isUSBPhone))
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
        if managedHome != nil || inCooldown || input.settings.routingPolicy == .failoverOnly || (preferHome && active.isHomeWiFi && stableHome(active)) {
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

// MARK: - One-radio failover. Never switch an unrelated Wi-Fi network.
extension FailoverEngine {
    var canReturnHome: Bool { radioSession?.matches(settings) == true }

    var canTryWiFi: Bool {
        settings.wirelessReady && settings.wireless.usesSavedWiFi && wifiCheck == .visible &&
        activeChannel?.ssid == settings.homeWiFiSSID && !canReturnHome && mode != .locked && !isSwitching
    }

    func tryWiFiAndReturn() {
        guard canTryWiFi, !sleeping, !stopped else { return }
        let home = settings.homeWiFiSSID
        guard radio.currentSSID() == home else { return }
        trial = .connecting
        launchRadio {
            var returning = false
            do {
                try await self.connectPhone(home: home, reason: self.l10n.t("Test switch", "Пробное переключение"))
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
                    if !returning && self.radio.currentSSID() == home {
                        self.rememberJoinFailure(reason)
                        self.wifiCheck = .failed(reason)
                        self.nextScan = self.clock().addingTimeInterval(30)
                    }
                }
                throw error
            }
        }
    }

    func returnHomeNow() {
        guard mode != .locked, !stopped, !sleeping, !isSwitching, let session = radioSession,
              session.matches(settings), radio.currentSSID() == session.phoneSSID else { return }
        launchRadio { try await self.checkHome(session, manual: true) }
    }

    // Discovery omits an interface without an IPv4 address. A recent observation of
    // the managed Wi-Fi is required before acting on an actual disconnection.
    private func observeWiFiPath() {
        let home = settings.homeWiFiSSID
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
            lastManagedWiFiAt = active.kind == .wifi && active.ssid?.utf8.elementsEqual(expected.utf8) == true
                ? clock() : nil
            return
        }
        let name = radio.currentSSID()
        let age = clock().timeIntervalSince(lastManagedWiFiAt ?? .distantPast)
        let recentlyDisconnected = name == nil && !channels.contains(where: { $0.kind == .wifi }) &&
            (injectedRadio != nil || isWiFiLocationAuthorized) && (0...90).contains(age)
        if name?.utf8.elementsEqual(expected.utf8) == true || recentlyDisconnected {
            missingRouteChecks = min(2, missingRouteChecks + 1)
        } else {
            missingRouteChecks = 0
            lastManagedWiFiAt = nil
        }
    }

    private func clearBackupPrompt() {
        if backupPrompt != nil { backupPrompt = nil }
        lastBackupPromptAt = nil
    }

    // Called only after other interfaces and the configured Wi-Fi have been tried.
    // Keep the hint visible but send a single notification per incident.
    private func offerBackupHelp() {
        guard !sleeping, !stopped, mode == .auto, settings.routingPolicy == .preferHome,
              missingRouteChecks >= 2 || (activeChannel?.isHomeWiFi == true && activeChannel?.kind == .wifi &&
                radio.currentSSID()?.utf8.elementsEqual(settings.homeWiFiSSID.utf8) == true) else { return }
        let l = l10n
        let usb = channels.first { settings.matchesBackupDevice($0) && !$0.isActive && $0.isSwitchable &&
            settings.links[$0.policyKey]?.allowAutomatic != false }
        let hint: String
        if settings.backupMode == .wifi {
            hint = l.t("Check the backup network. For a phone, turn on Personal Hotspot.",
                       "Проверь запасную сеть. Если это телефон, включи раздачу Wi-Fi.")
        } else if settings.backupMode == .device {
            hint = l.t("Check the selected device and its connection.", "Проверь подключение выбранного устройства.") + " " + backupLabel
        } else if let usb, usb.httpOK && !isAuthorized && testRoute == nil {
            hint = l.t("Allow USB switching in Settings or turn on the phone’s Wi-Fi hotspot.", "Разреши переход на USB в настройках или включи раздачу Wi-Fi на телефоне.")
        } else if usb != nil {
            hint = l.t("Check USB tethering or enable your phone’s Wi-Fi hotspot.", "Проверь режим модема по USB или включи раздачу Wi-Fi на телефоне.")
        } else {
            hint = l.t("Connect the phone via USB or turn on its Wi-Fi hotspot.", "Подключи телефон кабелем USB или включи на нём раздачу Wi-Fi.")
        }
        if backupPrompt != hint { backupPrompt = hint }
        guard lastBackupPromptAt == nil else { return }
        lastBackupPromptAt = clock()
        if let testHint { testHint(hint) }
        else if injectedRadio == nil {
            notifier.send(title: l.t("No usable backup", "Резервная сеть недоступна"), body: hint)
        }
    }

    private func handleWirelessCycle(now: Date, fresh: Set<String>) -> Bool {
        guard mode == .auto, settings.routingPolicy == .preferHome, !isSwitching,
              !stopped, !sleeping, !settings.homeWiFiSSID.isEmpty else { return false }
        if missingRouteChecks >= 2 {
            guard now >= wirelessCooldown, now.timeIntervalSince(lastSwitchAt ?? .distantPast) >= 15 else { return false }
            if let session = radioSession {
                guard keychainFailure == nil, settings.links["ssid:" + session.home]?.allowAutomatic != false else { return false }
                launchRadio { try await self.checkHome(session, manual: false, backupDown: true) }
                return true
            }
            return requestWirelessBackup(home: settings.homeWiFiSSID, reason: l10n.reasonLinkLost, disconnected: true)
        }
        guard let active = activeChannel, active.kind == .wifi,
              fresh.contains(active.interfaceName), let name = radio.currentSSID(), name == active.ssid else {
            wirelessFailures = 0
            clearBackupPrompt()
            return false
        }
        let bad = !active.httpOK || active.effectiveLoss >= settings.emergencyLossThresholdPct
        wirelessFailures = bad ? min(wirelessFailures + 1, 2) : 0
        if let session = radioSession {
            clearBackupPrompt()
            guard keychainFailure == nil, now >= wirelessCooldown else { return false }
            guard session.matches(settings), name == session.phoneSSID else {
                radioSession = nil
                wirelessStatus = ""
                return false
            }
            if session.mayReturn(settings, ssid: name, now: now, mode: mode) || wirelessFailures >= 2 {
                guard settings.links["ssid:" + session.home]?.allowAutomatic != false else { return false }
                let backupDown = wirelessFailures >= 2 && !active.httpOK
                launchRadio { try await self.checkHome(session, manual: false, backupDown: backupDown) }
                return true
            }
            return false
        }

        guard name.utf8.elementsEqual(settings.homeWiFiSSID.utf8), active.isHomeWiFi else {
            clearBackupPrompt()
            wirelessFailures = 0
            return false
        }
        let slow = active.needsBackup(at: now, settings: settings)
        if !bad && !slow {
            if backupPrompt != nil { wirelessStatus = "" }
            clearBackupPrompt()
            return false
        }
        guard now >= wirelessCooldown, wirelessFailures >= 2 ||
                (slow && now.timeIntervalSince(lastSwitchAt ?? .distantPast) >= settings.antiFlapCooldownSec) else { return false }
        return requestWirelessBackup(home: name, reason: slow ? settings.lowSpeedReason : l10n.reasonLinkLost)
    }

    private func requestWirelessBackup(home: String, reason: String, disconnected: Bool = false) -> Bool {
        guard keychainFailure == nil, settings.wirelessReady,
              settings.links["ssid:" + settings.wireless.deviceName]?.allowAutomatic != false else {
            offerBackupHelp()
            return false
        }
        guard settings.wireless.usesSavedWiFi || radio.devices.contains(where: { $0.id == settings.wireless.deviceID }) else {
            wirelessStatus = HotspotFailure.noDevice.message(l10n)
            offerBackupHelp()
            return false
        }
        launchRadio(outbound: true) {
            try await self.connectPhone(home: home, reason: reason, disconnected: disconnected)
        }
        return true
    }

    private func launchRadio(outbound: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) {
        guard wirelessTask == nil, !isSwitching else { return }
        scanTask?.cancel()
        scanTask = nil
        isSwitching = true
        wirelessTask = Task { @MainActor in
            defer {
                wirelessTask = nil
                isSwitching = false
                wirelessFailures = 0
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
                // Never re-trigger a declined system dialog on a timer.
                if let failure = error as? HotspotFailure, failure == .keychainDenied || failure == .keychainMissing {
                    if failure == .keychainDenied { settingsStore.keychainDenied = true }
                    keychainFailure = failure
                    wifiCheck = .failed(failure)
                }
                if outbound {
                    let failure = error as? HotspotFailure ?? .verification
                    rememberJoinFailure(failure)
                    wifiCheck = .failed(failure)
                    nextScan = clock().addingTimeInterval(30)
                    offerBackupHelp()
                }
            }
        }
    }

    private func recordWirelessSwitch(from: String, to: String, reason: String) {
        wirelessStatus = reason
        lastSwitchAt = clock()
        wirelessCooldown = clock().addingTimeInterval(15)
        lastError = nil
        resetStreaks()
        resetEvidence()
        events.insert(SwitchEvent(fromName: from, toName: to, reason: reason), at: 0)
        events = Array(events.prefix(20))
        if injectedRadio == nil { notifier.send(title: l10n.notifSwitchedTitle(to), body: reason) }
    }

    // Wait for DHCP, the matching SSID and the new physical default route.
    private func checkedWiFi(_ ssid: String) async throws -> DiscoveredInterface {
        // Waiting for DHCP must not consume any of the three HTTPS attempts.
        var probes = 0
        var waitingForRoute = 0
        while waitingForRoute < 20 {
            try Task.checkCancellation()
            if let current = radio.currentSSID(), current != ssid { throw HotspotFailure.changed }
            discovery.invalidate()
            if let item = await discover().first(where: {
                $0.kind == .wifi && $0.isPrimaryDefaultRoute && $0.ssid == ssid
            }), !item.ipAddress.hasPrefix("169.254.") {
                probes += 1
                let check = await prober.probeHealth(interface: item.interfaceName,
                    targetHost: settings.pingTargetHost, packetCount: 2)
                try Task.checkCancellation()
                guard radio.currentSSID() == ssid else { throw HotspotFailure.changed }
                if check.httpOK { return item }
                if probes == 3 { throw HotspotFailure.noInternet }
            } else {
                waitingForRoute += 1
            }
            try await Task.sleep(nanoseconds: injectedRadio == nil ? 650_000_000 : 1_000_000)
        }
        throw HotspotFailure.noRoute
    }

    private func makeSession(phone: String, home: String) -> WirelessSession {
        WirelessSession(phoneSSID: phone, deviceID: settings.wireless.deviceID, home: home,
            nextCheck: clock().addingTimeInterval(Double(settings.wireless.retryMinutes) * 60))
    }

    private func joinSelectedPhone() async throws -> String {
        try Task.checkCancellation()
        let target = settings.wireless
        guard settings.wirelessReady else { throw HotspotFailure.changed }
        if target.usesSavedWiFi {
            let actual = try await radio.joinSavedPhone(ssid: target.deviceName, useKeychain: settings.useWiFiKeychain)
            guard actual.utf8.elementsEqual(target.deviceName.utf8) else { throw HotspotFailure.verification }
            return actual
        }
        return try await radio.joinPhone(id: target.deviceID)
    }

    private func connectPhone(home: String, reason: String, disconnected: Bool = false) async throws {
        let current = radio.currentSSID()
        guard current?.utf8.elementsEqual(home.utf8) == true ||
                (disconnected && current == nil && missingRouteChecks >= 2 && activeChannel == nil) else {
            throw HotspotFailure.changed
        }
        wirelessStatus = l10n.t("Connecting to backup Wi-Fi…", "Подключаю запасной Wi-Fi…")
        let name = try await joinSelectedPhone()
        guard name != home else { throw HotspotFailure.changed }
        do {
            _ = try await checkedWiFi(name)
        } catch {
            if !Task.isCancelled, radio.currentSSID() == name {
                try await radio.joinHome(ssid: home, useKeychain: settings.useWiFiKeychain &&
                    home.utf8.elementsEqual(settings.homeWiFiSSID.utf8))
            }
            throw error
        }
        lastJoinFailure = nil
        radioSession = makeSession(phone: name, home: home)
        recordWirelessSwitch(from: home, to: name, reason: reason)
    }

    private func checkHome(_ session: WirelessSession, manual: Bool, backupDown: Bool = false) async throws {
        let current = radio.currentSSID()
        guard session.matches(settings), current?.utf8.elementsEqual(session.phoneSSID.utf8) == true ||
                (backupDown && current == nil && missingRouteChecks >= 2 && activeChannel == nil) else {
            throw HotspotFailure.changed
        }
        let home = session.home
        radioSession = makeSession(phone: session.phoneSSID, home: home)
        wirelessStatus = l10n.t("Checking home Wi-Fi…", "Проверяю основную сеть…")
        do {
            try await radio.joinHome(ssid: home, useKeychain: settings.useWiFiKeychain)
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
                guard radio.currentSSID() == home else { throw HotspotFailure.changed }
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
            guard radio.currentSSID() == home else { throw error }
            guard !manual && !backupDown else { radioSession = nil; throw error }
            guard session.matches(settings) else { throw HotspotFailure.changed }
            let name = try await joinSelectedPhone()
            _ = try await checkedWiFi(name)
            radioSession = makeSession(phone: name, home: home)
            recordWirelessSwitch(from: home, to: name, reason: l10n.t("Home Wi-Fi not ready", "Основная сеть пока медленная"))
        }
    }
}

// Standby checks never change the active route. A visible saved Wi-Fi network
// still needs DHCP and HTTPS verification after association.
extension FailoverEngine {
    // A successful radio scan alone cannot clear a failed association or internet check.
    private func rememberJoinFailure(_ reason: HotspotFailure) {
        switch reason {
        case .association, .verification, .noRoute, .noInternet: lastJoinFailure = reason
        default: break
        }
    }

    private func resetBackupScan() {
        scanTask?.cancel()
        scanTask = nil
        nextScan = .distantPast
        wifiCheck = .pending
    }

    private func refreshBackupScan(force: Bool = false) {
        if let keychainFailure { wifiCheck = .failed(keychainFailure); return }
        guard settings.wirelessReady, !stopped, !sleeping, !isSwitching,
              !canReturnHome, activeChannel?.ssid != settings.wireless.deviceName,
              scanTask == nil, force || clock() >= nextScan else { return }
        guard settings.wireless.usesSavedWiFi else {
            if force && injectedRadio == nil {
                hotspot.stop()
                hotspot.start()
            }
            return
        }
        let home = settings.homeWiFiSSID
        let name = settings.wireless.deviceName
        nextScan = clock().addingTimeInterval(60)
        let adapter = radio
        scanTask = Task { [weak self] in
            let result: WiFiCheck
            do {
                try await adapter.verifyBackup(home: home, backup: name)
                result = .visible
            } catch {
                result = .failed(error as? HotspotFailure ?? .scan)
            }
            guard let self, !Task.isCancelled else { return }
            self.scanTask = nil
            self.wifiCheck = result
        }
    }

    var backupLabel: String {
        let wifi = settings.wireless.deviceName
        switch settings.backupMode {
        case .wifi: return wifi.isEmpty ? "Wi-Fi" : wifi
        case .automatic: return settings.wirelessReady ? "USB → " + wifi : "USB"
        case .device:
            switch settings.backupDevice {
            case "usb:iphone": return "iPhone USB"
            case "usb:android": return "Android USB"
            default:
                return channels.first(where: settings.matchesBackupDevice)?.displayName ??
                    settings.backupDevice.split(separator: ":", maxSplits: 1).last.map(String.init) ?? "USB"
            }
        }
    }

    private enum BackupState {
        case checking, connected, ready, visible, missing(String)
    }

    var readyBackupDevice: NetworkChannel? {
        guard settings.routingPolicy == .preferHome else { return nil }
        let now = clock()
        let ttl = Double(settings.pingIntervalSec * lastBackupMultiplier + 12)
        let canSwitch = (isAuthorized || testRoute != nil) &&
            now.timeIntervalSince(lastSwitchAttemptFailed ?? .distantPast) >= 15
        return channels.filter {
            settings.matchesBackupDevice($0) && ($0.isActive || canSwitch) &&
            $0.usableBackup(at: now, settings: settings) &&
            now.timeIntervalSince($0.lastProbeAt ?? .distantPast) <= ttl
        }.sorted {
            if $0.isActive != $1.isActive { return $0.isActive }
            return $0.preferredBackup(over: $1, settings: settings)
        }.first
    }

    private var backupState: BackupState {
        let l = l10n
        guard settings.routingPolicy == .preferHome else { return .checking }
        if isSwitching { return .checking }
        let devices = channels.filter(settings.matchesBackupDevice)
        if let active = activeChannel,
           settings.matchesBackupDevice(active) ||
            (settings.wirelessReady && active.kind == .wifi && (active.ssid == settings.wireless.deviceName ||
                (canReturnHome && active.ssid == radioSession?.phoneSSID))) {
            return active.httpOK ? .connected : .missing(l.t("No internet access.", "Нет доступа к интернету."))
        }
        guard !settings.homeWiFiSSID.isEmpty || !settings.manualHomeInterfaces.isEmpty else {
            return .missing(l.t("Choose the primary network.", "Укажи основную сеть."))
        }
        let permitted = isAuthorized || testRoute != nil
        let now = clock()
        if readyBackupDevice != nil { return .ready }
        if canReturnHome && missingRouteChecks >= 2 { return .missing(HotspotFailure.noRoute.message(l)) }
        if settings.wirelessReady {
            guard settings.links["ssid:" + settings.wireless.deviceName]?.allowAutomatic != false else {
                return .missing(l.t("Switching to this network is disabled.", "Переход на эту сеть отключён."))
            }
            if !settings.wireless.usesSavedWiFi {
                if case .failed(let reason) = wifiCheck, now < nextScan { return .missing(reason.message(l)) }
                return radio.devices.contains(where: { $0.id == settings.wireless.deviceID }) ?
                    .visible : .missing(HotspotFailure.noDevice.message(l))
            }
            switch wifiCheck {
            case .pending: return .checking
            case .visible:
                if let lastJoinFailure { return .missing(lastJoinFailure.message(l)) }
                return .visible
            case .failed(let reason): return .missing(reason.message(l))
            }
        }
        if settings.backupMode == .wifi {
            return .missing(l.t("Choose a different saved network.", "Выбери другую сохранённую сеть."))
        }
        if devices.isEmpty {
            return .missing(l.t("Device not connected.", "Устройство не подключено."))
        }
        if !permitted {
            return .missing(l.t("Allow switching in Settings.", "Разреши переключение в настройках."))
        }
        return .missing(l.t("Check the device and internet access.", "Проверь устройство и доступ в интернет."))
    }

    var backupUnavailable: Bool {
        if case .missing = backupState { return true }
        return false
    }
    var backupDetail: String? {
        if case .missing(let why) = backupState { return why }
        return nil
    }
    var backupStatusText: String {
        let l = l10n
        switch backupState {
        case .checking: return l.t("Checking backup…", "Проверяю резерв…")
        case .visible: return l.t("Wi-Fi found. Internet will be checked on connection.", "Сеть видна. Интернет проверю при подключении.")
        case .ready: return l.t("Device ready", "Устройство готово")
        case .connected: return l.t("Using backup", "Работает резерв")
        case .missing: return l.t("Backup unavailable", "Резерв недоступен")
        }
    }
}
