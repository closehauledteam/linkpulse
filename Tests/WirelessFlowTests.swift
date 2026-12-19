import Foundation

@MainActor
private final class SimulatedRadio: HotspotRouting {
    var devices = [HotspotDevice(id: "42", name: "Phone")]
    var savedRequests: [String] = []
    var wifiProblem: HotspotFailure?
    var usb = false
    var usbActive = false
    var scanCount = 0
    func verifyBackup(home: String, backup: String) async throws {
        scanCount += 1
        if let wifiProblem { throw wifiProblem }
    }
    var ssid = "Home"
    var time = Date()
    var log: [String] = []
    func currentSSID() -> String? { ssid }
    func joinPhone(id: String) async throws -> String {
        guard id == "42", !devices.isEmpty else { throw HotspotFailure.noDevice }
        ssid = "Phone"
        log.append(ssid)
        return ssid
    }
    func joinSavedPhone(ssid: String) async throws -> String {
        savedRequests.append(ssid)
        if let wifiProblem { throw wifiProblem }
        guard ssid == "Phone" else { throw HotspotFailure.unknownPhone }
        self.ssid = ssid
        log.append(ssid)
        return ssid
    }
    func joinHome(ssid: String) async throws {
        guard ssid == "Home" else { throw HotspotFailure.unknownHome }
        self.ssid = ssid
        log.append(ssid)
    }
    func discover() -> [DiscoveredInterface] {
        var networks = [DiscoveredInterface(interfaceName: "en0", serviceName: "Wi-Fi", hardwarePort: "Wi-Fi",
            ipAddress: ssid == "Home" ? "192.168.0.2" : "172.20.10.2",
            gateway: ssid == "Home" ? "192.168.0.1" : "172.20.10.1", ssid: ssid,
            kind: .wifi, isPrimaryDefaultRoute: !usbActive)]
        if usb {
            networks.append(DiscoveredInterface(interfaceName: "en5", serviceName: "iPhone USB",
                hardwarePort: "iPhone USB", ipAddress: "172.20.10.3", gateway: "172.20.10.1",
                ssid: nil, kind: .iphoneUSB, isPrimaryDefaultRoute: usbActive))
        }
        return networks
    }
}

private actor SimulatedTransfer: ChannelProbing {
    var upload = 1.0
    func restore() { upload = 8 }
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult {
        .init(interfaceName: interface,
              ping: .init(transmitted: 2, received: 2, packetLossPct: 0, minMs: 15, avgMs: 20, maxMs: 25, jitterMs: 4),
              httpOK: true, ttfbMs: 35)
    }
    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult {
        .init(interfaceName: interface, speedMbps: 80, bytesDownloaded: 1024, uploadMbps: interface == "en0" ? upload : 10, bytesUploaded: 512)
    }
}

@MainActor
func testWirelessFlow() async {
    await exerciseBackup(saved: false)
    await exerciseBackup(saved: true)
    await testBackupSelection()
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
    engine.tryWiFiAndReturn()
    await settle()
    expect(mock.log == ["Phone", "Home"] && mock.ssid == "Home" && engine.trialMessage?.contains("→") == true,
           "A manual test verifies the backup and returns to the original network")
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
private func exerciseBackup(saved: Bool) async {
    let suite = "LinkPulse.WirelessTests.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.wireless = .init(enabled: true, deviceID: saved ? HotspotDevice.savedNetworkID : "42",
                           deviceName: "Phone", retryMinutes: 1)
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
    if saved { mock.devices = [] }
    let transfers = SimulatedTransfer()
    let engine = FailoverEngine(store: store, prober: transfers, powerMode: { false },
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
    expect(mock.savedRequests == (saved ? ["Phone", "Phone"] : []),
           "Use the selected backup method on the first attempt and retry")
}
