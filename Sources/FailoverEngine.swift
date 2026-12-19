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
    private var radio: HotspotRouting { injectedRadio ?? hotspot }
    private var clock: () -> Date = Date.init
    @Published private(set) var wirelessStatus = ""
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
            if oldValue.limits != settings.limits || oldValue.homeWiFiSSID != settings.homeWiFiSSID ||
                oldValue.routingPolicy != settings.routingPolicy || oldValue.wireless != settings.wireless ||
                oldValue.speedtestIntervalSec != settings.speedtestIntervalSec || oldValue.links != settings.links {
                resetEvidence()
                wirelessTask?.cancel()
                if radioSession?.matches(settings) == false { radioSession = nil }
            }
            if oldValue.wireless.enabled != settings.wireless.enabled && injectedRadio == nil {
                if settings.wireless.enabled && injectedRadio == nil { hotspot.start() }
                else { hotspot.stop(); wirelessStatus = "" }
            }
            if oldValue.saveHistory && !settings.saveHistory { clearHistory() }
            if oldValue.speedtestIntervalSec != settings.speedtestIntervalSec {
                speedStates = [:]
            }
            settingsStore.saveSettings(settings)
            applySettingsToChannels()
        }
    }

    public var l10n: L10n {
        L10n(lang: settings.language)
    }

    public var isWiFiLocationAuthorized: Bool {
        discovery.isWiFiLocationAuthorized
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
            wirelessTask?.cancel()
            speedTask?.cancel()
        } else {
            discovery.invalidate()
            if let until = lockUntil, until <= Date() { setMode(.auto) }
            checkBackups()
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
         discover: (@MainActor () async -> [DiscoveredInterface])? = nil) {
        self.injectedRadio = radio
        self.clock = clock
        self.settingsStore = store
        self.settings = store.loadSettings()
        self.prober = prober
        self.powerMode = powerMode
        self.switcher = RouteSwitcher(settingsStore: store)
        self.discover = discover ?? { [discovery] in await discovery.discoverActiveInterfaces().interfaces }
    }

    public init(
        demoChannels: [NetworkChannel],
        demoEvents: [SwitchEvent] = [],
        mode: FailoverMode = .auto,
        isAuthorized: Bool = true,
        settings: AppSettings = .default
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
    }

    public func start() {
        stopped = false
        if settings.wireless.enabled && injectedRadio == nil { hotspot.start() }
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
                self.lastError = self.l10n.t("Network restoration pending", "Очікується відновлення мережі")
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
                if !Task.isCancelled { self?.setMode(.auto) }
            }
        }
    }

    private func resetEvidence() {
        wirelessFailures = 0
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
            lastError = l10n.t("Network restoration pending", "Очікується відновлення мережі")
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
            lastError = l10n.t("Could not restore network settings", "Не вдалося відновити налаштування мережі")
            return
        }
        _ = await switcher.removeSudoersRule()
        isAuthorized = switcher.refreshAuthorization()
    }

    public func checkBackups() {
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
            if refreshAll || emergencyBadStreak > 0 || item.isPrimaryDefaultRoute ||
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

        if let targetIface = decision.targetInterface,
           let targetChannel = updatedChannels.first(where: { $0.interfaceName == targetIface }),
           isAuthorized, !isSwitching, completedAt.timeIntervalSince(lastSwitchAttemptFailed ?? .distantPast) >= 15 {
            isSwitching = true
            defer { isSwitching = false }
            let prevName = updatedChannels.first(where: { $0.isActive })?.displayName ?? "—"
            let outcome = await switcher.switchTo(channel: targetChannel)
            handleSwitchOutcome(
                outcome,
                fromName: prevName,
                toChannel: targetChannel,
                reason: decision.reason ?? l10n.reasonAutoSwitch,
                isHomeFailback: decision.isHomeFailback
            )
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
            (settings.wireless.enabled && channel.ssid == settings.wireless.deviceName))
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
            // One initial attempt on the active connection is allowed in Low Power Mode.
            else if !manual && lowPower && !(ch.isActive && state.lastAttempt == nil) { state.phase = .power }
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

        let backups = switchable.filter {
            $0.interfaceName != active.interfaceName && input.settings.links[$0.policyKey]?.allowAutomatic != false
        }
        let preferHome = input.settings.routingPolicy == .preferHome
        func stableHome(_ ch: NetworkChannel) -> Bool {
            ch.httpOK && ch.effectiveLoss <= 2 && ch.score >= 60 &&
                (ch.avgPingMs ?? ch.ttfbMs ?? 999) < (ch.icmpUnavailable ? 600 : 150) &&
                (ch.freshSpeed(at: input.now, settings: input.settings) ?? 0) >= 3
        }

        let managedHome = switchable.first { $0.limitedHome(input.settings) }
        let cooling = input.now.timeIntervalSince(input.lastSwitchAt ?? .distantPast) < input.settings.antiFlapCooldownSec
        // Never interpret repeated health checks of the same speed sample as confirmations.
        if let home = managedHome, !cooling, input.freshlyProbedInterfaces.contains(home.interfaceName) {
            var target: NetworkChannel?
            let atHome = active.interfaceName == home.interfaceName
            if atHome && home.needsBackup(at: input.now, settings: input.settings) {
                target = backups.filter { candidate in
                    candidate.httpOK && candidate.status != .offline &&
                    input.freshlyProbedInterfaces.contains(candidate.interfaceName) &&
                    candidate.effectiveLoss < input.settings.emergencyLossThresholdPct &&
                    !(candidate.transferEvidence.recent(input.now, input.settings) && candidate.transferEvidence.result == .low)
                }.sorted {
                    let p1 = input.settings.links[$0.policyKey]?.priority ?? 0
                    let p2 = input.settings.links[$1.policyKey]?.priority ?? 0
                    return p1 == p2 ? $0.score > $1.score : p1 > p2
                }.first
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
                            candidate.httpOK && candidate.status != .offline &&
                            candidate.effectiveLoss < input.settings.emergencyLossThresholdPct &&
                            (!active.httpOK || candidate.score >= active.score + 15)
                        })
                        .sorted(by: {
                            let left = input.settings.links[$0.policyKey]?.priority ?? 0
                            let right = input.settings.links[$1.policyKey]?.priority ?? 0
                            return left == right ? $0.score > $1.score : left > right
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

    func returnHomeNow() {
        guard mode != .locked, !stopped, !sleeping, !isSwitching, let session = radioSession,
              session.matches(settings), radio.currentSSID() == session.phoneSSID else { return }
        launchRadio { try await self.checkHome(session, manual: true) }
    }

    private func handleWirelessCycle(now: Date, fresh: Set<String>) -> Bool {
        guard settings.wirelessReady, mode == .auto, !isSwitching,
              !stopped, !sleeping, now >= wirelessCooldown else { return false }
        let current = radio.currentSSID()
        guard let active = activeChannel, active.kind == .wifi,
              fresh.contains(active.interfaceName), let name = current, name == active.ssid else {
            wirelessFailures = 0
            return false
        }
        let bad = !active.httpOK || active.effectiveLoss >= settings.emergencyLossThresholdPct
        wirelessFailures = bad ? min(wirelessFailures + 1, 2) : 0
        if let session = radioSession {
            guard session.matches(settings), name == session.phoneSSID else {
                radioSession = nil
                wirelessStatus = ""
                return false
            }
            if session.mayReturn(settings, ssid: name, now: now, mode: mode) || wirelessFailures >= 2 {
                guard settings.links["ssid:" + session.home]?.allowAutomatic != false else { return false }
                launchRadio { try await self.checkHome(session, manual: false) }
                return true
            }
            return false
        }

        guard name == settings.homeWiFiSSID, active.isHomeWiFi,
              settings.links["ssid:" + settings.wireless.deviceName]?.allowAutomatic != false else { return false }
        let slow = active.needsBackup(at: now, settings: settings)
        guard wirelessFailures >= 2 || (slow && now.timeIntervalSince(lastSwitchAt ?? .distantPast) >= settings.antiFlapCooldownSec)
        else { return false }
        guard radio.devices.contains(where: { $0.id == settings.wireless.deviceID }) else {
            wirelessStatus = HotspotFailure.noDevice.localizedDescription
            return false
        }
        let reason = slow ? settings.lowSpeedReason : l10n.reasonLinkLost
        launchRadio { try await self.connectPhone(home: name, reason: reason) }
        return true
    }

    private func launchRadio(_ operation: @escaping @MainActor () async throws -> Void) {
        guard wirelessTask == nil, !isSwitching else { return }
        isSwitching = true
        wirelessTask = Task { @MainActor in
            defer {
                wirelessTask = nil
                isSwitching = false
                wirelessFailures = 0
                discovery.invalidate()
                if !stopped && !sleeping { checkBackups() }
            }
            if let pending = speedTask { await pending.value }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch is CancellationError {
                wirelessStatus = ""
            } catch {
                wirelessStatus = error.localizedDescription
                wirelessCooldown = clock().addingTimeInterval(30)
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
        for attempt in 0..<12 {
            try Task.checkCancellation()
            if let current = radio.currentSSID(), current != ssid { throw HotspotFailure.changed }
            discovery.invalidate()
            if let item = await discover().first(where: {
                $0.kind == .wifi && $0.isPrimaryDefaultRoute && $0.ssid == ssid
            }), !item.ipAddress.hasPrefix("169.254.") {
                let check = await prober.probeHealth(interface: item.interfaceName,
                    targetHost: settings.pingTargetHost, packetCount: 2)
                try Task.checkCancellation()
                guard radio.currentSSID() == ssid else { throw HotspotFailure.changed }
                if check.httpOK { return item }
                if attempt >= 2 { break }
            }
            try await Task.sleep(nanoseconds: 650_000_000)
        }
        throw HotspotFailure.verification
    }

    private func makeSession(phone: String, home: String) -> WirelessSession {
        WirelessSession(phoneSSID: phone, deviceID: settings.wireless.deviceID, home: home,
            nextCheck: clock().addingTimeInterval(Double(settings.wireless.retryMinutes) * 60))
    }

    private func connectPhone(home: String, reason: String) async throws {
        guard radio.currentSSID() == home else { throw HotspotFailure.changed }
        wirelessStatus = l10n.t("Connecting to iPhone…", "З’єднання з iPhone…")
        let name = try await radio.joinPhone(id: settings.wireless.deviceID)
        guard name != home else { throw HotspotFailure.changed }
        do {
            _ = try await checkedWiFi(name)
        } catch {
            if !Task.isCancelled, radio.currentSSID() == name {
                try await radio.joinHome(ssid: home)
            }
            throw error
        }
        radioSession = makeSession(phone: name, home: home)
        recordWirelessSwitch(from: home, to: name, reason: reason)
    }

    private func checkHome(_ session: WirelessSession, manual: Bool) async throws {
        guard session.matches(settings), radio.currentSSID() == session.phoneSSID else { throw HotspotFailure.changed }
        let home = session.home
        radioSession = makeSession(phone: session.phoneSSID, home: home)
        wirelessStatus = l10n.t("Checking home Wi-Fi…", "Перевірка домашнього Wi-Fi…")
        do {
            try await radio.joinHome(ssid: home)
            let item = try await checkedWiFi(home)
            let key = "ssid:" + home
            let policy = settings.links[key] ?? LinkPolicy()
            if !manual && settings.thresholdPolicy && policy.automaticTests {
                refreshUsage()
                guard !lowPower, policy.dailyMiB == 0 ||
                    (testBytes[key] ?? 0) <= policy.dailyMiB * 1048576 - settings.transferBytes else {
                    throw HotspotFailure.verification
                }
                let pair = await prober.probeSpeed(interface: item.interfaceName, sizeKB: settings.speedtestSizeKB)
                accountTransfer(pair, key: key)
                try Task.checkCancellation()
                guard radio.currentSSID() == home else { throw HotspotFailure.changed }
                let test = settings.limits.classify(download: pair.failure == nil ? pair.speedMbps : nil,
                                                    upload: pair.uploadFailure == nil ? pair.uploadMbps : nil)
                guard test == .recovered else { throw HotspotFailure.verification }
            }
            radioSession = nil
            recordWirelessSwitch(from: session.phoneSSID, to: home, reason: l10n.reasonHomeRecovered)
        } catch {
            // A scan failure usually means we never left the phone. Do not steal a
            // different network selected by the user while the test was running.
            try Task.checkCancellation()
            guard radio.currentSSID() == home else { throw error }
            guard !manual else { radioSession = nil; throw error }
            let name = try await radio.joinPhone(id: session.deviceID)
            _ = try await checkedWiFi(name)
            radioSession = makeSession(phone: name, home: home)
            recordWirelessSwitch(from: home, to: name, reason: l10n.t("Home Wi-Fi not ready", "Домашня мережа ще не готова"))
        }
    }
}
