import Foundation

@MainActor
private final class SimulatedRadio: HotspotRouting {
    let devices = [HotspotDevice(id: "42", name: "Phone")]
    var ssid = "Home"
    var time = Date()
    var log: [String] = []
    func currentSSID() -> String? { ssid }
    func joinPhone(id: String) async throws -> String {
        guard id == "42" else { throw HotspotFailure.noDevice }
        ssid = "Phone"
        log.append(ssid)
        return ssid
    }
    func joinHome(ssid: String) async throws {
        guard ssid == "Home" else { throw HotspotFailure.unknownHome }
        self.ssid = ssid
        log.append(ssid)
    }
    func discover() -> [DiscoveredInterface] {
        [DiscoveredInterface(interfaceName: "en0", serviceName: "Wi-Fi", hardwarePort: "Wi-Fi",
            ipAddress: ssid == "Home" ? "192.168.0.2" : "172.20.10.2",
            gateway: ssid == "Home" ? "192.168.0.1" : "172.20.10.1", ssid: ssid,
            kind: .wifi, isPrimaryDefaultRoute: true)]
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
        .init(interfaceName: interface, speedMbps: 80, bytesDownloaded: 1024, uploadMbps: upload, bytesUploaded: 512)
    }
}

@MainActor
func testWirelessFlow() async {
    let suite = "LinkPulse.WirelessTests.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    var prefs = AppSettings.default
    prefs.homeWiFiSSID = "Home"
    prefs.wireless = .init(enabled: true, deviceID: "42", deviceName: "Phone", retryMinutes: 1)
    store.saveSettings(prefs)
    let mock = SimulatedRadio()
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
}
