import Foundation

@MainActor
private final class CustomRadio: HotspotRouting {
    let devices = [HotspotDevice]()
    var now = Date(timeIntervalSinceReferenceDate: 2_000_000_000)
    var ssid: String?
    var joined: [Data] = []

    func currentSSID() -> String? { ssid }
    func joinPhone(id: String) async throws -> String { throw HotspotFailure.noDevice }
    func verifyBackup(home: String, backup: String) async throws {
        if Data(home.utf8) == Data(backup.utf8) { throw HotspotFailure.sameNetwork }
    }

    func joinSavedPhone(ssid: String, useKeychain: Bool) async throws -> String {
        self.ssid = ssid
        joined.append(Data(ssid.utf8))
        return ssid
    }

    func joinHome(ssid: String, useKeychain: Bool) async throws {
        self.ssid = ssid
        joined.append(Data(ssid.utf8))
    }

    func discover() -> [DiscoveredInterface] {
        [.init(interfaceName: "en17", serviceName: "Local Wi-Fi", hardwarePort: "Wi-Fi",
               ipAddress: "192.0.2.5", gateway: "192.0.2.1", ssid: ssid,
               kind: .wifi, isPrimaryDefaultRoute: true)]
    }
}

private actor CustomProber: ChannelProbing {
    var upload = 1.0
    func restore() { upload = 8 }
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult {
        .init(interfaceName: interface,
              ping: .init(transmitted: 2, received: 2, packetLossPct: 0, minMs: 15, avgMs: 20,
                          maxMs: 25, jitterMs: 4),
              httpOK: true, ttfbMs: 35)
    }
    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult {
        .init(interfaceName: interface, speedMbps: 80, bytesDownloaded: 1024, uploadMbps: upload,
              bytesUploaded: 512)
    }
}

@MainActor
func testCustomSSIDs() async {
    let names = WiFiSSID.uniqueNames(["Café", "Cafe\u{301}", "Café", "CAFÉ"])
    expect(names.map { Data($0.utf8) } == ["Café", "Cafe\u{301}", "CAFÉ"].map { Data($0.utf8) },
           "Only byte-for-byte duplicates disappear from the saved Wi-Fi menu")
    for (primary, reserve) in [("Сеть на даче", "Точка 5 ГГц"),
                               ("Café", "Cafe\u{301}"), ("  Work #1 ", "Guest's (5G) ")] {
        let suite = "LinkPulse.SSIDs.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        var prefs = AppSettings.default
        prefs.homeWiFiSSID = primary
        prefs.retryMinutes = 1
        prefs.manualHomeInterfaces = ["en17"]
        let backup = BackupTarget.wifi(.init(enabled: true, deviceName: reserve))
        expect(prefs.canAdd(backup), "A distinct backup SSID can be added")
        prefs.backups = [backup]
        expect(!prefs.canAdd(backup) && !prefs.canAdd(.wifi(.init(enabled: true, deviceName: primary))),
               "Neither the primary nor a duplicate can be added as another backup")
        store.saveSettings(prefs)

        let radio = CustomRadio()
        let prober = CustomProber()
        let engine = FailoverEngine(store: SettingsStore(defaults: defaults), prober: prober,
            powerMode: { false }, radio: radio, clock: { radio.now }, discover: { radio.discover() })
        defer { engine.stop() }
        let homeBytes = Data(primary.utf8)
        let backupBytes = Data(reserve.utf8)
        expect(Data(engine.settings.homeWiFiSSID.utf8) == homeBytes && engine.settings.backups == [backup],
               "Reloading settings preserves each SSID, including whitespace and Unicode spelling")

        func tick(_ seconds: TimeInterval, force: Bool = false) async {
            radio.now.addTimeInterval(seconds)
            await engine.runProbeCycle(forceSpeedtest: force)
            for _ in 0..<500 {
                if !engine.isSwitching && !engine.isRunningSpeedtest && !engine.isProbing &&
                   engine.activeChannel?.ssid.map({ Data($0.utf8) }) == radio.ssid.map({ Data($0.utf8) }) {
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000)
            }
            expect(false, "Custom Wi-Fi rediscovery did not settle")
        }

        await tick(0)
        expect(engine.activeChannel?.isHomeWiFi == false,
               "An unknown SSID never inherits home status from a saved interface number")
        engine.toggleHomeWiFi(interfaceName: "en17")
        expect(engine.settings.manualHomeInterfaces == ["en17"] && Data(engine.settings.homeWiFiSSID.utf8) == homeBytes,
               "An unknown Wi-Fi cannot be promoted or assigned by its interface number")
        radio.ssid = primary
        await tick(1, force: true)
        expect(engine.activeChannel?.isHomeWiFi == true && radio.joined.isEmpty,
               "The primary SSID is recognized and one low speed measurement does not switch")
        await tick(10, force: true)
        await tick(1)
        expect(radio.joined == [backupBytes] && engine.canReturnHome && engine.activeChannel?.isHomeWiFi == false,
               "Confirmed poor upload moves to the chosen backup by exact SSID")
        engine.settings.language = .ru
        expect(engine.activeChannel.map { engine.homeSelectionIssue(for: $0) != nil } == true,
               "The house button explains why a configured backup cannot become the primary")
        engine.toggleHomeWiFi(interfaceName: "en17")
        let saved = store.loadSettings()
        expect(Data(saved.homeWiFiSSID.utf8) == homeBytes && saved.backups == [backup] &&
               engine.activeChannel?.isHomeWiFi == false,
               "The house action on a backup preserves both selected networks")
        await prober.restore()
        await tick(61)
        expect(radio.joined == [backupBytes, homeBytes] && !engine.canReturnHome &&
               engine.activeChannel?.isHomeWiFi == true,
               "A recovered primary reconnects with its exact original SSID")
    }
}
