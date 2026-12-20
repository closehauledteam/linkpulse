import Foundation

@MainActor
private final class SimulatedRadio: HotspotRouting {
    var devices = [HotspotDevice(id: "42", name: "Phone")]
    var savedRequests: [String] = []
    var backupKeychainFlags: [Bool] = []
    var homeKeychainFlags: [Bool] = []
    var wifiProblem: HotspotFailure?
    var absent: Set<String> = []
    var failuresOnJoin: [String: HotspotFailure] = [:]
    var offline: Set<String> = []
    var usbOnline = true
    var checks: [String: Int] = [:]
    var missingBackup = false
    var missingPrimaryIP = false
    var missingSSID = false
    var usb = false
    var usbInterface = "en5"
    var usbActive = false
    var scanCount = 0
    var routeDelay = 0
    var missingRoutes = 0
    var httpsFailures = 0
    var backupChecks = 0
    func httpsOK(_ interface: String) -> Bool {
        // The adapter can remain present when its upstream fails.
        if interface == usbInterface { return usbOnline }
        checks[ssid, default: 0] += 1
        if offline.contains(ssid) { return false }
        guard ssid == "Phone" else { return true }
        backupChecks += 1
        return backupChecks > httpsFailures
    }
    func verifyBackup(home: String, backup: String) async throws {
        scanCount += 1
        if absent.contains(backup) { throw HotspotFailure.noNetwork }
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
        if absent.contains(ssid) { throw HotspotFailure.noNetwork }
        if let failure = failuresOnJoin[ssid] { throw failure }
        guard ssid == "Phone" || ssid == "Second" else { throw HotspotFailure.unknownPhone }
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
            networks.append(DiscoveredInterface(interfaceName: usbInterface, serviceName: "iPhone USB",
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
    func slowDown() { upload = 1 }
    func restore() { upload = 8 }
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult {
        let online = await radio?.httpsOK(interface) ?? true
        return .init(interfaceName: interface,
              ping: .init(transmitted: 2, received: 2, packetLossPct: 0, minMs: 15, avgMs: 20, maxMs: 25, jitterMs: 4),
              httpOK: online, ttfbMs: online ? 35 : nil)
    }
    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult {
        let ssid = await radio?.currentSSID() ?? "Home"
        return .init(interfaceName: interface, speedMbps: 80, bytesDownloaded: 1024,
                     uploadMbps: interface == "en0" && ssid == "Home" ? upload : 10, bytesUploaded: 512)
    }
}

@MainActor
func testWirelessFlow() async {
    expect(AppSettings.default.wifiBackups.isEmpty &&
           !AppSettings.default.allowsKeychain(for: WirelessSettings(enabled: true, deviceName: "Phone")),
           "New settings have no saved Keychain consent")
    await exerciseBackup(saved: false)
    await exerciseBackup(saved: true)
    await exerciseBackup(saved: true, lowPower: true)
    await testBackupSelection()
    await testFailedRouteCooldown()
    await testUSBReconnection()
    for failure in TimingFailure.allCases {
        await testSwitchTiming(failure, checks: 1)
        await testSwitchTiming(failure, checks: 3)
    }
    for scenario in OrderedFailover.allCases {
        await testOrderedFailover(scenario)
    }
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

private enum TimingFailure: CaseIterable { case lowUpload, lostInternet, lostRoute }

@MainActor
private func testUSBReconnection() async {
    let suite = "LinkPulse.Replug.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.backups = [.device("usb:iphone")]
    prefs.antiFlapCooldownSec = 45
    prefs.failoverChecks = 2
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    mock.time = Date(timeIntervalSinceReferenceDate: 2_000_000_000)
    let transfer = SimulatedTransfer(radio: mock)
    var routes: [String] = []
    let engine = FailoverEngine(store: store, prober: transfer, powerMode: { false },
        radio: mock, clock: { mock.time }, testRoute: { channel in
            routes.append(channel.interfaceName)
            mock.usbActive = channel.isUSBPhone
            return .success
        }, testHint: { _ in }, discover: { mock.discover() })
    defer { engine.stop() }
    func tick(_ seconds: TimeInterval) async {
        mock.time.addTimeInterval(seconds)
        await engine.runProbeCycle(forceSpeedtest: false)
        for _ in 0..<500 {
            if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        expect(false, "USB reconnection did not settle")
    }

    await tick(0)
    await tick(10)
    await tick(1)
    expect(routes.isEmpty && engine.backupUnavailable, "A missing cable flags the USB backup as unavailable")
    mock.usb = true
    mock.usbOnline = false
    await tick(1)
    expect(routes.isEmpty && engine.backupUnavailable, "A USB address alone cannot initiate failover")
    mock.usbOnline = true
    await tick(2)
    await tick(2)
    expect(routes == ["en5"] && engine.activeChannel?.isUSBPhone == true && !engine.backupUnavailable,
           "A newly reachable USB modem takes over while the primary is still slow")

    // macOS falls back to Wi-Fi when the cable is removed. Reconnecting
    // the same phone can allocate a different interface number.
    mock.usb = false
    mock.usbActive = false
    await tick(5)
    expect(engine.activeChannel?.ssid == "Home" && engine.backupUnavailable &&
           !engine.channels.contains(where: { $0.isUSBPhone }),
           "Unplugging the active modem removes its stale availability")
    mock.usbInterface = "en24"
    mock.usb = true
    await tick(5)
    expect(routes == ["en5"], "Replugging during the pause cannot cause rapid switching")
    await tick(46)
    await tick(10)
    await tick(1)
    expect(routes == ["en5", "en24"] && engine.activeChannel?.interfaceName == "en24",
           "The configured USB family follows a reconnected device on its new interface")
    await transfer.restore()
    await tick(61)
    await tick(10)
    await tick(1)
    expect(routes == ["en5", "en24", "en0"] && engine.activeChannel?.ssid == "Home" &&
           engine.settings.backups == prefs.backups && !mock.usbActive,
           "After a cable cycle the restored primary wins without editing the backup list")
}

@MainActor
private func testFailedRouteCooldown() async {
    let suite = "LinkPulse.RouteCooldown.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.backups = [.device("usb:any")]
    prefs.antiFlapCooldownSec = 120
    prefs.failoverChecks = 2
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    mock.time = Date(timeIntervalSinceReferenceDate: 2_000_000_000)
    mock.usb = true
    var secondUSB = false
    var attempts: [String] = []
    let engine = FailoverEngine(store: store, prober: SimulatedTransfer(radio: mock), powerMode: { false },
        radio: mock, clock: { mock.time }, testRoute: { channel in
            attempts.append(channel.interfaceName)
            return .failed("Route unavailable")
        }, discover: {
            var interfaces = mock.discover()
            if secondUSB {
                interfaces.append(.init(interfaceName: "en6", serviceName: "Second USB", hardwarePort: "iPhone USB",
                    ipAddress: "172.20.11.3", gateway: "172.20.11.1", ssid: nil, kind: .iphoneUSB,
                    isPrimaryDefaultRoute: false))
            }
            return interfaces
        })
    defer { engine.stop() }
    func tick(_ seconds: TimeInterval) async {
        mock.time.addTimeInterval(seconds)
        await engine.runProbeCycle(forceSpeedtest: false)
        for _ in 0..<500 {
            if !engine.isRunningSpeedtest { return }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        expect(false, "Simulated USB retry probe did not settle")
    }

    await tick(0)
    await tick(10)
    await tick(1)
    expect(attempts == ["en5"] && engine.events.isEmpty,
           "A failed USB route is attempted once after two low uploads and is not logged as a switch")
    let l = L10n(lang: prefs.language)
    expect(engine.backupPrompt?.contains(l.errDeviceRoute) == true &&
           engine.backupDetail?.contains(l.errDeviceRoute) == true && engine.backupUnavailable,
           "A reachable phone with a rejected system route shows a switching error instead of a cable prompt")
    secondUSB = true
    await tick(16)
    expect(engine.activeChannel?.needsBackup(at: mock.time, settings: engine.settings) == true &&
           engine.channels.first(where: { $0.interfaceName == "en5" })?.httpOK == true &&
           attempts == ["en5", "en6"],
           "At +16s the 120s pause blocks only the failed route while a new USB target is eligible")
    mock.offline = ["Home"]
    await tick(1)
    expect(attempts == ["en5", "en6"], "One failed HTTPS probe is not a confirmed outage")
    await tick(1)
    expect(attempts == ["en5", "en6", "en5"] && engine.activeChannel?.ssid == "Home" && engine.events.isEmpty,
           "After two failed HTTPS probes the working USB link is eligible again before the normal pause expires")
}

@MainActor
private func testSwitchTiming(_ failure: TimingFailure, checks: Int) async {
    let suite = "LinkPulse.Timing.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.backups = [.wifi(.init(enabled: true, deviceName: "Phone"))]
    prefs.failoverChecks = checks
    prefs.retryMinutes = failure == .lostInternet ? 5 : 1
    prefs.antiFlapCooldownSec = failure == .lostInternet ? 45 : 120
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    // Keep transfer timestamps on the injected clock even when the real clock advances.
    mock.time = Date(timeIntervalSinceReferenceDate: 2_000_000_000)
    let transfers = SimulatedTransfer(radio: mock)
    await transfers.restore()
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { false },
        radio: mock, clock: { mock.time }, discover: { mock.discover() })
    defer { engine.stop() }

    func tick(_ seconds: TimeInterval) async {
        mock.time.addTimeInterval(seconds)
        await engine.runProbeCycle(forceSpeedtest: false)
        // A successful radio change queues a separate rediscovery task.
        for _ in 0..<500 {
            if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing &&
                engine.activeChannel?.ssid == mock.discover().first(where: { $0.isPrimaryDefaultRoute })?.ssid {
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        expect(false, "\(failure): simulated probe did not settle")
    }
    func sample(bad: Bool, after seconds: TimeInterval) async {
        switch failure {
        case .lowUpload:
            if bad { await transfers.slowDown() } else { await transfers.restore() }
        case .lostInternet:
            mock.offline = bad ? ["Home"] : []
        case .lostRoute:
            mock.missingPrimaryIP = bad
            mock.missingSSID = bad
        }
        await tick(seconds)
        if failure == .lowUpload {
            // The next health cycle consumes the asynchronous speed test once.
            await tick(1)
        }
    }

    await tick(0)
    if checks == 3 {
        await sample(bad: true, after: 30)
        await sample(bad: true, after: 9)
        expect(mock.log.isEmpty, "\(failure): two failures do not meet a three-check threshold")
        await sample(bad: false, after: 9)
    }
    await sample(bad: true, after: 30)
    if checks == 3 {
        await sample(bad: true, after: 9)
        expect(mock.log.isEmpty, "\(failure): a healthy sample resets the failure streak")
        await sample(bad: true, after: 9)
    }
    expect(mock.log == ["Phone"] && engine.canReturnHome,
           "\(failure): switch on exactly \(checks) consecutive failures without forcing a test")

    guard checks == 1 else { return }
    mock.missingPrimaryIP = false
    mock.missingSSID = false
    mock.offline = []
    await transfers.restore()
    switch failure {
    case .lostInternet:
        await tick(30)
        engine.settings.retryMinutes = 1
        await tick(29)
        expect(mock.log == ["Phone"], "Shortening the Wi-Fi interval does not trigger an early recheck")
        await tick(1)
        expect(mock.log == ["Phone", "Home"], "An edited recheck interval includes time already spent on Wi-Fi backup")
    case .lowUpload:
        await tick(60)
        await tick(59)
        expect(mock.log == ["Phone"], "A working Wi-Fi backup is not interrupted during the configured cooldown")
        await tick(1)
        expect(mock.log == ["Phone", "Home"], "An overdue Wi-Fi recheck runs when the cooldown expires")
    case .lostRoute:
        mock.offline = ["Phone"]
        await tick(14)
        expect(mock.log == ["Phone"], "A failed backup still respects the emergency guard")
        await tick(1)
        expect(mock.log == ["Phone", "Home"], "A failed backup can be replaced after 15 seconds despite a longer cooldown")
    }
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
    let phone = WirelessSettings(enabled: true, deviceName: "Phone")
    prefs.backups = [.wifi(phone)]
    if optIn { prefs.setKeychain(true, for: phone) }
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
    expect(engine.settings.allowsKeychain(for: engine.settings.wifiBackups[0]) == optIn &&
           mock.backupKeychainFlags == [optIn] &&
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
        expect(!engine.settings.allowsKeychain(for: engine.settings.wifiBackups[0]) &&
               store.loadSettings().wifiBackups.first?.keychainNetworks == nil,
               "Even a case-only change to the primary SSID invalidates the consent")
        engine.settings = prefs
        var updated = engine.settings.wifiBackups[0]
        expect(engine.settings.allowsKeychain(for: updated), "The original saved pair carries its own explicit consent")
        updated.deviceName = "phone"
        engine.settings.backups[0] = .wifi(updated)
        expect(!engine.settings.allowsKeychain(for: engine.settings.wifiBackups[0]) &&
               store.loadSettings().wifiBackups.first?.keychainNetworks == nil,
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
    let phone = WirelessSettings(enabled: true, deviceName: "Phone")
    prefs.backups = [.device("usb:any"), .wifi(phone)]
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
    engine.settings.backups = [.wifi(phone)]
    await tick()
    expect(engine.canTryWiFi && !engine.backupUnavailable && engine.wifiCheck == .visible,
           "A saved, visible standby can be tested without claiming internet access")
    expect(mock.savedRequests.isEmpty && mock.backupKeychainFlags.isEmpty && mock.homeKeychainFlags.isEmpty,
           "A negative scan skips association and Keychain altogether")
    mock.backupKeychainFlags.removeAll()
    engine.tryWiFiAndReturn()
    await settle()
    expect(mock.log == ["Phone", "Home"] && mock.ssid == "Home" && engine.trialMessage?.contains("→") == true,
           "A manual test verifies the backup and returns to the original network")
    expect(!engine.settings.allowsKeychain(for: phone) && mock.backupKeychainFlags == [false] &&
           mock.homeKeychainFlags == [false], "A manual round trip never uses Keychain by default")
    engine.settings.backups = [.device("usb:iphone")]
    await settle()
    expect(engine.backupUnavailable && engine.backupLabel == "iPhone USB" && engine.backupPrompt == nil,
           "Absent selected device remains highlighted even with another network visible")
    mock.usb = true
    await tick()
    expect(!engine.backupUnavailable && hints.count == 1, "An available device clears the standby warning silently")
    engine.settings.backups = [.device("usb:android")]
    expect(engine.backupUnavailable, "A different connected phone does not satisfy the selected device")
    expect(store.loadSettings().backups == [.device("usb:android")],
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
    let phone = WirelessSettings(enabled: true, deviceName: "Phone")
    prefs.backups = [.wifi(phone)]
    prefs.retryMinutes = 1
    if !saved {
        prefs.setKeychain(true, for: phone)
        var hotspot = prefs.wifiBackups[0]
        hotspot.deviceID = "42"
        prefs.backups = [.wifi(hotspot)]
        prefs.setKeychain(true, for: hotspot)
        expect(!prefs.allowsKeychain(for: hotspot) && prefs.wifiBackups[0].keychainNetworks == nil,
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
    prefs.backups = [.device("usb:any"), .wifi(.init(enabled: true, deviceName: "Phone"))]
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
    prefs.backups = [.device("usb:iphone")]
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

private enum OrderedFailover: CaseIterable {
    case absentWiFi, offlineWiFi, deniedWiFi, wifiBeforeUSB, failedWiFiToUSB, failedUSBRoute, lostUSBInternet, lostBackupWiFi
}

@MainActor
private func testOrderedFailover(_ scenario: OrderedFailover) async {
    let suite = "LinkPulse.Ordered.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    let mock = SimulatedRadio()
    let transfers = SimulatedTransfer(radio: mock)
    let first = WirelessSettings(enabled: true, deviceName: "Phone")
    let next = WirelessSettings(enabled: true, deviceName: "Second")
    let usb = BackupTarget.device("usb:iphone")
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.retryMinutes = 1
    prefs.backups = [.wifi(first), .wifi(next)]
    switch scenario {
    case .lostBackupWiFi: break
    case .absentWiFi:
        mock.absent = ["Phone"]
    case .offlineWiFi:
        mock.offline = ["Phone"]
    case .deniedWiFi:
        prefs.setKeychain(true, for: first)
        mock.failuresOnJoin["Phone"] = .keychainDenied
    case .wifiBeforeUSB, .failedWiFiToUSB:
        mock.usb = true
        prefs.backups = [.wifi(first), usb]
        if scenario == .failedWiFiToUSB { mock.failuresOnJoin["Phone"] = .association }
    case .failedUSBRoute, .lostUSBInternet:
        mock.usb = true
        prefs.backups = [usb, .wifi(first)]
    }
    store.saveSettings(prefs)
    var routes: [String] = []
    var hints: [String] = []
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { false },
        radio: mock, clock: { mock.time }, testRoute: { channel in
            routes.append(channel.interfaceName)
            if scenario == .failedUSBRoute && channel.isUSBPhone { return .failed("Route unavailable") }
            mock.usbActive = channel.isUSBPhone
            return .success
        }, testHint: { hints.append($0) }, discover: { mock.discover() })
    defer { engine.stop() }

    // After two low measurements, failover must progress on ordinary monitoring cycles.
    func tick(force: Bool = false) async {
        mock.time = max(Date(), mock.time.addingTimeInterval(1))
        await engine.runProbeCycle(forceSpeedtest: force)
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 5_000_000)
            if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing { break }
        }
    }
    await tick()
    expect(engine.activeChannel?.ssid == "Home" && routes.isEmpty && mock.savedRequests.isEmpty,
           "\(scenario): a single low result does not change connections")
    await tick(force: true)
    for _ in 0..<5 {
        await tick()
        if mock.usbActive || (engine.canReturnHome && engine.activeChannel?.ssid != "Home") { break }
    }

    switch scenario {
    case .absentWiFi, .offlineWiFi, .deniedWiFi:
        expect(engine.activeChannel?.ssid == "Second" && engine.canReturnHome &&
               engine.events.map(\.toName) == ["Second"] && (mock.checks["Second"] ?? 0) > 0,
               "\(scenario): only the working second Wi-Fi becomes a verified backup")
        if scenario == .absentWiFi {
            expect(mock.savedRequests == ["Second"], "Skip an out-of-range network without first attempting association")
        }
        if scenario == .offlineWiFi {
            expect(mock.savedRequests == ["Phone", "Second"] && (mock.checks["Phone"] ?? 0) >= 3,
                   "A visible network without internet is skipped after failed HTTPS verification")
        }
        if scenario == .deniedWiFi {
            expect(mock.savedRequests == ["Phone", "Second"] && mock.backupKeychainFlags == [true, false],
                   "Keychain denial on one SSID does not block or authorize the next SSID")
        }
    case .lostBackupWiFi:
        expect(engine.activeChannel?.ssid == "Phone", "The first healthy listed Wi-Fi is used")
        mock.offline.formUnion(["Phone", "Home"])
        mock.time.addTimeInterval(46)
        await tick()
        expect(mock.savedRequests == ["Phone"], "One failed probe cannot displace an active Wi-Fi backup")
        await tick()
        expect(engine.activeChannel?.ssid == "Second" && engine.activeChannel?.httpOK == true &&
               mock.savedRequests == ["Phone", "Second"] && engine.canReturnHome,
               "When the active Wi-Fi backup stops working, try another one")
    case .wifiBeforeUSB:
        expect(mock.savedRequests == ["Phone"] && engine.activeChannel?.ssid == "Phone" &&
               engine.canReturnHome && routes.isEmpty,
               "Wi-Fi listed first beats an available USB device")
    case .failedWiFiToUSB:
        expect(mock.savedRequests == ["Phone"] && routes == ["en5"] && mock.usbActive &&
               engine.activeChannel?.isUSBPhone == true && !engine.canReturnHome,
               "After a Wi-Fi association failure the next eligible USB device takes over")
    case .failedUSBRoute:
        expect(routes == ["en5"] && mock.savedRequests == ["Phone"] && engine.canReturnHome &&
               engine.activeChannel?.ssid == "Phone" && engine.events.map(\.toName) == ["Phone"],
               "An unconfirmed USB route fails over to Wi-Fi without logging a successful USB switch")
    case .lostUSBInternet:
        expect(mock.usbActive && routes == ["en5"] && mock.savedRequests.isEmpty,
               "A healthy USB device listed first wins before Wi-Fi")
        // The cable remains plugged in and its interface still owns the route.
        mock.usbOnline = false
        mock.offline = ["Home"]
        mock.time.addTimeInterval(46)
        await tick()
        expect(mock.usbActive && mock.savedRequests.isEmpty, "A single transient USB failure is tolerated")
        for _ in 0..<5 {
            await tick()
            if !mock.usbActive && engine.activeChannel?.ssid == "Phone" { break }
        }
        expect(mock.usb && !mock.usbActive && routes == ["en5", "en0"] &&
               mock.savedRequests == ["Phone"] && engine.activeChannel?.ssid == "Phone" &&
               engine.activeChannel?.httpOK == true && engine.canReturnHome,
               "Two failed USB internet checks trigger the next Wi-Fi while the cable remains connected")
    }
    expect(hints.isEmpty && engine.backupPrompt == nil && !engine.backupUnavailable,
           "\(scenario): no unavailable-backup warning while an alternative works")

    mock.offline.remove("Home")
    await transfers.restore()
    mock.time.addTimeInterval(61)
    if scenario == .failedWiFiToUSB {
        // With two simultaneously connected interfaces, home needs two fresh measurements.
        await tick(force: true)
        expect(mock.usbActive, "One recovered transfer cannot displace working USB")
        await tick(force: true)
    }
    await tick()
    expect(engine.activeChannel?.ssid == "Home" && engine.activeChannel?.httpOK == true &&
           !mock.usbActive && !engine.canReturnHome && engine.events.first?.toName == "Home",
           "\(scenario): recovery returns automatically to the original primary")
    if scenario == .deniedWiFi {
        expect(mock.homeKeychainFlags == [false] && mock.backupKeychainFlags == [true, false],
               "Returning from the second SSID cannot reuse the first pair's Keychain consent")
    }
}
