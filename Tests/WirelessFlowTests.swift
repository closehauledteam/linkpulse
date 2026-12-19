import Foundation

@MainActor
private final class SimulatedRadio: HotspotRouting {
    var devices = [HotspotDevice(id: "42", name: "Phone")]
    var savedRequests: [String] = []
    var backupKeychainFlags: [Bool] = []
    var homeKeychainFlags: [Bool] = []
    var wifiProblem: HotspotFailure?
    var missingBackup = false
    var missingPrimaryIP = false
    var missingSSID = false
    var usb = false
    var usbActive = false
    var scanCount = 0
    var routeDelay = 0
    var missingRoutes = 0
    var httpsFailures = 0
    var backupChecks = 0
    func httpsOK() -> Bool {
        // Both networks share en0. Home probes must not consume backup failures.
        guard ssid == "Phone" else { return true }
        backupChecks += 1
        return backupChecks > httpsFailures
    }
    func verifyBackup(home: String, backup: String) async throws {
        scanCount += 1
        if let wifiProblem { throw wifiProblem }
    }
    var ssid = "Home"
    var time = Date()
    var log: [String] = []
    func currentSSID() -> String? {
        if (missingSSID && ssid == "Home") || (missingBackup && ssid == "Phone") { return nil }
        return ssid
    }
    func joinPhone(id: String) async throws -> String {
        guard id == "42", !devices.isEmpty else { throw HotspotFailure.noDevice }
        ssid = "Phone"
        log.append(ssid)
        return ssid
    }
    func joinSavedPhone(ssid: String, useKeychain: Bool) async throws -> String {
        backupKeychainFlags.append(useKeychain)
        savedRequests.append(ssid)
        if let wifiProblem { throw wifiProblem }
        guard ssid == "Phone" else { throw HotspotFailure.unknownPhone }
        self.ssid = ssid
        log.append(ssid)
        return ssid
    }
    func joinHome(ssid: String, useKeychain: Bool) async throws {
        homeKeychainFlags.append(useKeychain)
        guard ssid == "Home" else { throw HotspotFailure.unknownHome }
        self.ssid = ssid
        log.append(ssid)
    }
    func discover() -> [DiscoveredInterface] {
        let waitingForRoute = ssid == "Phone" && missingRoutes < routeDelay
        if waitingForRoute { missingRoutes += 1 }
        var networks = [DiscoveredInterface(interfaceName: "en0", serviceName: "Wi-Fi", hardwarePort: "Wi-Fi",
            ipAddress: ssid == "Home" ? "192.168.0.2" : "172.20.10.2",
            gateway: ssid == "Home" ? "192.168.0.1" : "172.20.10.1", ssid: ssid,
            kind: .wifi, isPrimaryDefaultRoute: !usbActive && !waitingForRoute)]
        if (ssid == "Home" && missingPrimaryIP) || (ssid == "Phone" && missingBackup) { networks.removeAll() }
        if usb {
            networks.append(DiscoveredInterface(interfaceName: "en5", serviceName: "iPhone USB",
                hardwarePort: "iPhone USB", ipAddress: "172.20.10.3", gateway: "172.20.10.1",
                ssid: nil, kind: .iphoneUSB, isPrimaryDefaultRoute: usbActive))
        }
        return networks
    }
}

private actor SimulatedTransfer: ChannelProbing {
    private let radio: SimulatedRadio?
    init(radio: SimulatedRadio? = nil) { self.radio = radio }
    var upload = 1.0
    func restore() { upload = 8 }
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult {
        let online = await radio?.httpsOK() ?? true
        return .init(interfaceName: interface,
              ping: .init(transmitted: 2, received: 2, packetLossPct: 0, minMs: 15, avgMs: 20, maxMs: 25, jitterMs: 4),
              httpOK: online, ttfbMs: online ? 35 : nil)
    }
    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult {
        .init(interfaceName: interface, speedMbps: 80, bytesDownloaded: 1024, uploadMbps: interface == "en0" ? upload : 10, bytesUploaded: 512)
    }
}

@MainActor
func testWirelessFlow() async {
    expect(AppSettings.default.wireless.keychainNetworks == nil && !AppSettings.default.useWiFiKeychain,
           "New settings have no saved Keychain consent")
    await exerciseBackup(saved: false)
    await exerciseBackup(saved: true)
    await exerciseBackup(saved: true, lowPower: true)
    await testBackupSelection()
    await testMissingPath(usb: false, missingSSID: false)
    await testMissingPath(usb: false, missingSSID: true)
    await testMissingPath(usb: true, missingSSID: true)
    testDeviceAvailability()
    await trialSavedWiFi(joinFailure: .association, expecting: .association)
    await trialSavedWiFi(joinFailure: .keychainDenied, optIn: true, expecting: .keychainDenied)
    await trialSavedWiFi(routeDelay: 20, expecting: .noRoute)
    await trialSavedWiFi(routeDelay: 4, httpsFailures: 2, optIn: true, expecting: nil)
    await trialSavedWiFi(httpsFailures: 3, optIn: true, expecting: .noInternet)
}

@MainActor
private func trialSavedWiFi(joinFailure: HotspotFailure? = nil, routeDelay: Int = 0,
                            httpsFailures: Int = 0, optIn: Bool = false, expecting failure: HotspotFailure?) async {
    let suite = "LinkPulse.Trial.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.language = .ru
    prefs.homeWiFiSSID = "Home"
    prefs.backupMode = .wifi
    prefs.wireless = .init(enabled: true, deviceID: HotspotDevice.savedNetworkID, deviceName: "Phone")
    if optIn { prefs.useWiFiKeychain = true }
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    mock.routeDelay = routeDelay
    mock.httpsFailures = httpsFailures
    let transfers = SimulatedTransfer(radio: mock)
    await transfers.restore()
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { false },
                                radio: mock, clock: { mock.time }, discover: { mock.discover() })
    defer { engine.stop() }
    await engine.runProbeCycle(forceSpeedtest: false)
    for _ in 0..<120 {
        if engine.canTryWiFi && !engine.isRunningSpeedtest { break }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    // Let discovery succeed, then fail only the actual association if requested.
    mock.wifiProblem = joinFailure
    engine.tryWiFiAndReturn()
    for _ in 0..<200 {
        try? await Task.sleep(nanoseconds: 5_000_000)
        if !engine.isSwitching && !engine.isProbing && !engine.isRunningSpeedtest { break }
    }
    let stage = failure.map { String(describing: $0) } ?? "delayed success"
    expect(mock.savedRequests == ["Phone"] && mock.ssid == "Home" &&
           !engine.canReturnHome && !engine.isSwitching && engine.activeChannel?.ssid == "Home",
           "Trial \(stage) finishes on the original Wi-Fi without a pending session")
    expect(mock.log == (joinFailure == nil ? ["Phone", "Home"] : []),
           "Trial \(stage) restores Home only after associating with Phone")
    expect(engine.settings.useWiFiKeychain == optIn && mock.backupKeychainFlags == [optIn] &&
           mock.homeKeychainFlags == (joinFailure == nil ? [optIn] : []),
           "Trial \(stage) respects the saved pair's Keychain choice on each leg, including rollback")
    expect(mock.missingRoutes == routeDelay && mock.backupChecks == (httpsFailures > 0 ? 3 : 0),
           "Trial \(stage) counts route waits and backup HTTPS attempts separately")
    if let failure {
        let reason = failure.message(L10n(lang: .ru))
        expect(engine.events.isEmpty && engine.wifiCheck == .failed(failure) && engine.backupUnavailable,
               "Trial \(stage) keeps a failure warning without recording a verified switch")
        expect(engine.trialMessage?.contains(reason) == true && engine.backupDetail?.contains(reason) == true,
               "Trial \(stage) shows the specific Russian failure reason")
        if failure == .keychainDenied {
            mock.wifiProblem = nil
            mock.time.addTimeInterval(90)
            engine.checkBackups(userInitiated: false)
            try? await Task.sleep(nanoseconds: 50_000_000)
            expect(engine.wifiCheck == .failed(.keychainDenied) && mock.scanCount == 1,
                   "A wake or background refresh cannot silently retry a denied request")
            let relaunched = FailoverEngine(store: store, prober: transfers, radio: mock, discover: { mock.discover() })
            expect(relaunched.wifiCheck == .failed(.keychainDenied) && relaunched.backupUnavailable,
                   "A restart preserves a denied Keychain request for the configured Wi-Fi pair")
            relaunched.stop()
        }
        if failure == .association || failure == .noInternet {
            mock.wifiProblem = nil
            mock.time.addTimeInterval(65)
            await engine.runProbeCycle(forceSpeedtest: false)
            try? await Task.sleep(nanoseconds: 50_000_000)
            expect(engine.wifiCheck == .visible && engine.backupUnavailable && engine.canTryWiFi,
                   "A visible SSID cannot clear a failed trial without verifying connectivity")
        }
        engine.settings.language = .en
        expect(engine.trialMessage?.contains(failure.message(engine.l10n)) == true,
               "Trial \(stage) updates its result after changing language")
    } else {
        expect(engine.events.map(\.toName) == ["Home", "Phone"] && !engine.backupUnavailable &&
               engine.trialMessage?.contains("Home → Phone → Home") == true,
               "The third HTTPS attempt succeeds after four route waits and the trial returns home")
        engine.settings.homeWiFiSSID = "home"
        expect(!engine.settings.useWiFiKeychain && store.loadSettings().wireless.keychainNetworks == nil,
               "Even a case-only change to the primary SSID invalidates the consent")
        engine.settings = prefs
        expect(engine.settings.useWiFiKeychain, "The original saved pair carries its own explicit consent")
        engine.settings.wireless.deviceName = "phone"
        expect(!engine.settings.useWiFiKeychain && store.loadSettings().wireless.keychainNetworks == nil,
               "Even a case-only change to the backup SSID invalidates the consent")
    }
}

@MainActor
private func testBackupSelection() async {
    let suite = "LinkPulse.Priority.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.language = .ru
    prefs.wireless = .init(enabled: true, deviceID: HotspotDevice.savedNetworkID, deviceName: "Phone")
    let mock = SimulatedRadio()
    let transfers = SimulatedTransfer()
    mock.wifiProblem = .noNetwork
    store.saveSettings(prefs)
    var hints: [String] = []
    var wired: [String] = []
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { false },
        radio: mock, clock: { mock.time }, testRoute: { channel in
            wired.append(channel.interfaceName)
            mock.usbActive = channel.isUSBPhone
            return .success
        }, testHint: { hints.append($0) }, discover: { mock.discover() })
    defer { engine.stop() }
    func settle() async {
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing { break }
        }
        mock.time = max(mock.time, Date())
    }
    func tick(force: Bool = false) async {
        await engine.runProbeCycle(forceSpeedtest: force)
        await settle()
    }
    await tick()
    expect(engine.backupUnavailable && engine.backupDetail != nil && hints.isEmpty,
           "Show a missing standby before the second low result without sending any notification")
    await tick(force: true)
    await tick()
    expect(mock.log.isEmpty && engine.backupPrompt != nil && hints.count == 1 && hints[0].contains("USB"),
           "An unreachable saved network offers cable or hotspot help after confirmed degradation")
    await tick()
    expect(hints.count == 1 && mock.scanCount == 1, "Avoid repeated notifications and repeated background scans")
    mock.usb = true
    await tick()
    expect(wired == ["en5"] && mock.log.isEmpty && engine.backupPrompt == nil && !engine.backupUnavailable,
           "Plugging in a working USB phone resolves the alert without waiting for a Wi-Fi retry")
    mock.usb = false
    mock.usbActive = false
    mock.wifiProblem = nil
    await transfers.restore()
    engine.settings.backupMode = .wifi
    await tick()
    expect(engine.canTryWiFi && !engine.backupUnavailable && engine.wifiCheck == .visible,
           "A saved, visible standby can be tested without claiming internet access")
    expect(mock.backupKeychainFlags == [false] && mock.homeKeychainFlags.isEmpty,
           "The earlier unreachable backup attempt had no Keychain consent")
    mock.backupKeychainFlags.removeAll()
    engine.tryWiFiAndReturn()
    await settle()
    expect(mock.log == ["Phone", "Home"] && mock.ssid == "Home" && engine.trialMessage?.contains("→") == true,
           "A manual test verifies the backup and returns to the original network")
    expect(!engine.settings.useWiFiKeychain && mock.backupKeychainFlags == [false] &&
           mock.homeKeychainFlags == [false], "A manual round trip never uses Keychain by default")
    engine.settings.backupMode = .device
    await settle()
    expect(engine.backupUnavailable && engine.backupLabel == "iPhone USB" && engine.backupPrompt == nil,
           "Absent selected device remains highlighted even with another network visible")
    mock.usb = true
    await tick()
    expect(!engine.backupUnavailable && hints.count == 1, "An available device clears the standby warning silently")
    engine.settings.backupDevice = "usb:android"
    expect(engine.backupUnavailable, "A different connected phone does not satisfy the selected device")
    expect(store.loadSettings().backupDevice == "usb:android" && store.loadSettings().backupMode == .device,
           "Selection survives relaunch")
}

@MainActor
private func exerciseBackup(saved: Bool, lowPower: Bool = false) async {
    let suite = "LinkPulse.WirelessTests.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.wireless = .init(enabled: true, deviceID: HotspotDevice.savedNetworkID,
                           deviceName: "Phone", retryMinutes: 1)
    if !saved {
        prefs.useWiFiKeychain = true
        prefs.wireless.deviceID = "42"
        prefs.useWiFiKeychain = true
        expect(!prefs.useWiFiKeychain && prefs.wireless.keychainNetworks == nil,
               "An Instant Hotspot with the same name cannot inherit or enable saved Wi-Fi consent")
    }
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    if saved { mock.devices = [] }
    let transfers = SimulatedTransfer()
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { lowPower },
                                radio: mock, clock: { mock.time }, discover: { mock.discover() })
    defer { engine.stop() }
    func tick(force: Bool = false) async {
        mock.time = max(mock.time, Date())
        await engine.runProbeCycle(forceSpeedtest: force)
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing { break }
        }
        mock.time = max(mock.time, Date())
    }
    await tick()
    expect(engine.activeChannel?.uploadMbps == 1 && engine.activeChannel?.speedMbps == 80,
           "Upload and download reach the live channel")
    await tick()
    expect(mock.log.isEmpty, "A health-only cycle cannot confirm a low upload")
    if lowPower {
        expect(engine.activeChannel.map { engine.speedStates[$0.historyID]?.phase == .scheduled } == true,
               "Low power preserves scheduled tests for a primary network with automatic speed limits")
    }
    await tick(force: true)
    expect(engine.testBytes["ssid:Home"] == 3072, "Charge both directions to the originating network")
    await tick()
    expect(mock.log == ["Phone"] && engine.canReturnHome && engine.activeChannel?.ssid == "Phone",
           "Two low uploads start a verified wireless session without sudo")
    expect(engine.testBytes["ssid:Phone"] == nil, "Scheduled mobile speed tests are off by default")
    mock.time.addTimeInterval(61)
    await tick()
    expect(mock.log == ["Phone", "Home", "Phone"] && engine.canReturnHome,
           "A failed recovery test rejoins the same hotspot")
    await transfers.restore()
    engine.setMode(.paused)
    mock.time.addTimeInterval(61)
    await tick()
    expect(mock.log.count == 3, "Pause blocks even an overdue wireless recheck")
    engine.setMode(.auto)
    await tick()
    expect(mock.log == ["Phone", "Home", "Phone", "Home"] && !engine.canReturnHome &&
           engine.activeChannel?.ssid == "Home", "Both recovered measurements confirm home Wi-Fi")
    if saved && !lowPower {
        engine.setAutomaticSwitching(false)
        let relaunched = FailoverEngine(store: store, prober: transfers, radio: mock, discover: { mock.discover() })
        expect(relaunched.mode == .paused, "Monitoring only survives a restart")
        relaunched.setMode(.locked)
        relaunched.unlockConnection()
        expect(relaunched.mode == .paused, "Unlocking preserves the user's monitoring preference")
        relaunched.setAutomaticSwitching(true)
        expect(!store.monitoringOnly && relaunched.mode == .auto, "The dashboard switch restores auto mode persistently")
        relaunched.stop()
    }
    expect(mock.savedRequests == (saved ? ["Phone", "Phone"] : []),
           "Use the selected backup method on the first attempt and retry")
    if !saved {
        expect(mock.backupKeychainFlags.isEmpty && mock.homeKeychainFlags == [false, false],
               "Instant Hotspot never permits Keychain use on failover, retry or return")
    }
}

@MainActor
private func testMissingPath(usb: Bool, missingSSID: Bool) async {
    let suite = "LinkPulse.NoRoute.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.wireless = .init(enabled: true, deviceName: "Phone")
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    let transfers = SimulatedTransfer(radio: mock)
    await transfers.restore()
    var wired: [String] = []
    let engine = FailoverEngine(store: store, prober: transfers, radio: mock, clock: { mock.time },
        testRoute: { channel in
            wired.append(channel.interfaceName)
            mock.usbActive = true
            return .success
        }, discover: { mock.discover() })
    defer { engine.stop() }
    func tick() async {
        mock.time = max(mock.time, Date())
        await engine.runProbeCycle(forceSpeedtest: false)
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            if !engine.isSwitching && !engine.isProbing && !engine.isRunningSpeedtest { break }
        }
    }
    mock.missingPrimaryIP = true
    mock.missingSSID = true
    await tick()
    await tick()
    expect(mock.log.isEmpty, "Do not switch from an unidentified location on startup")
    mock.missingPrimaryIP = false
    mock.missingSSID = false
    await tick()
    mock.missingPrimaryIP = true
    mock.missingSSID = true
    mock.time.addTimeInterval(120)
    await tick()
    await tick()
    expect(mock.log.isEmpty, "An old home observation cannot trigger failover after travel")
    mock.missingPrimaryIP = false
    mock.missingSSID = false
    mock.time = Date()
    await tick()
    mock.usb = usb
    mock.missingPrimaryIP = true
    mock.missingSSID = missingSSID
    await tick()
    expect(mock.log.isEmpty && wired.isEmpty, "A momentary loss of the primary address is tolerated")
    await tick()
    if usb {
        expect(wired == ["en5"] && mock.log.isEmpty && engine.readyBackupDevice?.isActive == true,
               "An available USB device wins when the primary IP and SSID disappear")
    } else {
        expect(mock.log == ["Phone"] && engine.canReturnHome && engine.activeChannel?.ssid == "Phone",
               "Confirmed primary IP loss can switch to selected Wi-Fi even after disassociation")
        if missingSSID {
            mock.missingSSID = false
            mock.missingPrimaryIP = false
            mock.missingBackup = true
            mock.time.addTimeInterval(16)
            await tick()
            await tick()
            expect(mock.log == ["Phone", "Home"] && !engine.canReturnHome && engine.activeChannel?.ssid == "Home",
                   "A disappearing wireless standby triggers an early return to a working primary")
        } else {
            mock.ssid = "Other Wi-Fi"
            await tick()
            expect(!engine.canReturnHome && mock.log == ["Phone"], "A manual network change cancels failback immediately")
        }
    }
}

@MainActor
private func testDeviceAvailability() {
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.backupMode = .device
    let phone = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB, isActive: false)
    let guest = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true, status: .offline, httpOK: false)
    let denied = FailoverEngine(demoChannels: [guest, phone], isAuthorized: false, settings: prefs)
    expect(denied.readyBackupDevice == nil && denied.backupUnavailable, "A connected but unauthorized USB device is not ready")
    let usable = FailoverEngine(demoChannels: [guest, phone], isAuthorized: true, settings: prefs)
    expect(usable.readyBackupDevice?.interfaceName == "en5" && !usable.backupUnavailable, "UI and engine agree on the available authorized USB device")
    let decision = FailoverEngine.evaluateFailoverDecision(.init(mode: .auto, channels: [guest, phone],
        activeInterface: guest.interfaceName, emergencyBadStreak: 1, betterCandidateStreak: [:],
        homeHealthyStreak: 0, lastSwitchAt: nil, now: Date(), settings: prefs))
    expect(decision.targetInterface == nil, "An unrelated broken Wi-Fi does not trigger a named home's USB policy")
}
