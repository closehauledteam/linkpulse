import Foundation

func testTransferPolicy() {
    testMenuBarState()
    let now = Date(timeIntervalSinceReferenceDate: 700_000_000)
    var config = AppSettings.default
    config.homeWiFiSSID = "TP-Link_AFAC"
    config.speedtestIntervalSec = 30
    config.limits = SpeedLimits(enabled: true, down: 10, up: 3, recoveryDown: 15, recoveryUp: 5)
    let limits = config.limits

    expect(limits.classify(download: 10, upload: 3) == .between, "At the minimum, stay on the current route")
    expect(limits.classify(download: 9.9, upload: 50) == .low, "Download alone can trigger failover")
    expect(limits.classify(download: 100, upload: 2.9) == .low, "Upload alone can trigger failover")
    expect(limits.classify(download: nil, upload: 1) == .low &&
           limits.classify(download: 1, upload: nil) == .low, "One known slow direction is sufficient")
    for bad in [nil, 0, -1, Double.nan, Double.infinity] as [Double?] {
        expect(limits.classify(download: bad, upload: 10) == .unknown &&
               limits.classify(download: 50, upload: bad) == .unknown,
               "Missing or invalid data cannot satisfy a recovery threshold")
    }
    expect(limits.classify(download: 15, upload: 5) == .recovered, "Both exact recovery thresholds qualify")
    expect(limits.classify(download: 15, upload: 4.9) == .between &&
           limits.classify(download: 14.9, upload: 5) == .between, "Both directions required for recovery")
    var single = limits
    single.down = 0
    expect(single.classify(download: nil, upload: 5) == .recovered, "Download threshold can be disabled")
    single = limits
    single.up = 0
    expect(single.classify(download: 15, upload: nil) == .recovered, "Upload threshold can be disabled")
    single.down = 0
    expect(!single.active && single.classify(download: 2, upload: 1) == .unknown, "Zero limits disable automatic comparisons")
    var disabled = limits
    disabled.enabled = false
    expect(disabled.classify(download: 1, upload: 1) == .unknown, "Disabled limits ignore slow transfers")

    var evidence = SpeedEvidence()
    evidence.record(.low, at: now, settings: config)
    evidence.record(.low, at: now, settings: config)
    evidence.record(.low, at: now.addingTimeInterval(-1), settings: config)
    expect(evidence.count == 1, "Duplicate and out-of-order results never increment the streak")
    let later = now.addingTimeInterval(30)
    evidence.record(.low, at: later, settings: config)
    expect(evidence.confirms(.low, at: later, settings: config), "A fresh second distinct result confirms a low speed")
    expect(!evidence.confirms(.low, at: now, settings: config), "A future timestamp cannot trigger failover")
    let stale = later.addingTimeInterval(120)
    expect(!evidence.confirms(.low, at: stale, settings: config), "Stale speed evidence expires")
    evidence.record(.low, at: stale, settings: config)
    expect(evidence.count == 1, "A long measurement gap resets the streak")
    evidence.record(.unknown, at: stale.addingTimeInterval(1), settings: config)
    evidence.record(.low, at: stale.addingTimeInterval(2), settings: config)
    expect(evidence.count == 1, "Missing transfer results break the consecutive streak")

    let phone = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB,
                            isActive: false, speed: 80)
    func home(_ down: Double?, _ up: Double?, count: Int = 2, age: Double = 0) -> NetworkChannel {
        let timestamp = now.addingTimeInterval(-age)
        var channel = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true,
                                  isHome: true, speed: down)
        channel.lastProbeAt = now
        channel.lastSpeedTestAt = down == nil ? nil : timestamp
        channel.uploadMbps = up
        channel.lastUploadTestAt = up == nil ? nil : timestamp
        for offset in (0..<count).reversed() {
            channel.transferEvidence.record(limits.classify(download: down, upload: up),
                                            at: timestamp.addingTimeInterval(-30 * Double(offset)), settings: config)
        }
        return channel
    }
    func decision(_ wifi: NetworkChannel, backup: NetworkChannel? = nil, onPhone: Bool = false,
                  settings: AppSettings? = nil, mode: FailoverMode = .auto, switched: Date? = nil,
                  fresh: Set<String> = ["en0", "en5"], others: [NetworkChannel] = [],
                  emergencyStreak: Int = 0) -> FailoverDecisionOutput {
        var local = wifi
        var mobile = backup ?? phone
        local.isActive = !onPhone
        mobile.isActive = onPhone
        mobile.lastProbeAt = now
        mobile.lastSpeedTestAt = now
        mobile.lastUploadTestAt = now
        mobile.uploadMbps = 20
        return FailoverEngine.evaluateFailoverDecision(.init(
            mode: mode, channels: [local, mobile] + others,
            activeInterface: onPhone ? mobile.interfaceName : local.interfaceName,
            freshlyProbedInterfaces: fresh, emergencyBadStreak: emergencyStreak, betterCandidateStreak: [:],
            homeHealthyStreak: 0, lastSwitchAt: switched, now: now, settings: settings ?? config))
    }
    let slow = home(100, 1)
    var selected = config
    selected.routingPolicy = .preferHome
    selected.wireless = .init(enabled: true, deviceID: HotspotDevice.savedNetworkID,
                              deviceName: "Backup Wi-Fi", retryMinutes: 5)
    var ethernet = makeChannel(iface: "en6", service: "Ethernet", kind: .ethernet,
                               isActive: false, score: 100, speed: 500)
    var android = makeChannel(iface: "en7", service: "Android USB", kind: .androidUSB,
                              isActive: false, score: 75, speed: 50)
    ethernet.lastProbeAt = now
    android.lastProbeAt = now
    let allFresh: Set<String> = ["en0", "en5", "en6", "en7"]
    selected.links[ethernet.policyKey, default: LinkPolicy()].priority = 5
    for mode in [BackupMode.automatic, .wifi] {
        selected.backupMode = mode
        expect(selected.wirelessReady, "Configured Wi-Fi is available in automatic and Wi-Fi modes")
        var incomplete = selected
        incomplete.wireless.enabled = false
        expect(!incomplete.wirelessReady, "Disabled wireless backup stays inactive")
        incomplete = selected
        incomplete.homeWiFiSSID = ""
        expect(!incomplete.wirelessReady, "Wireless switching requires an explicit home SSID")
        incomplete = selected
        incomplete.wireless.deviceName = ""
        expect(!incomplete.wirelessReady, "Wireless switching requires an explicit backup SSID")
    }
    selected.backupMode = .automatic
    expect(decision(slow, settings: selected, fresh: allFresh, others: [ethernet]).targetInterface == "en5",
           "A healthy USB phone takes precedence over higher-scoring Ethernet")
    expect(decision(slow, backup: ethernet, settings: selected, fresh: allFresh, others: [android]).targetInterface == "en7",
           "Android USB is preferred regardless of discovery order")
    expect(decision(slow, backup: ethernet, settings: selected, fresh: allFresh).targetInterface == nil,
           "Automatic mode with an explicit home SSID never silently chooses Ethernet")
    selected.backupMode = .wifi
    expect(decision(slow, settings: selected, fresh: allFresh, others: [ethernet, android]).targetInterface == nil,
           "Wi-Fi mode leaves the handoff to the wireless adapter even with USB and Ethernet present")
    selected.backupMode = .device
    selected.backupDevice = "usb:iphone"
    expect(!selected.wirelessReady, "Device-only mode ignores previously configured wireless backup")
    expect(selected.matchesBackupDevice(phone) && !selected.matchesBackupDevice(android) &&
           !selected.matchesBackupDevice(ethernet), "The iPhone selector matches only iPhone USB")
    expect(decision(slow, settings: selected, fresh: allFresh, others: [ethernet, android]).targetInterface == "en5",
           "Use only the selected iPhone")
    expect(decision(slow, backup: android, settings: selected, fresh: allFresh, others: [ethernet]).targetInterface == nil,
           "An absent selected phone never falls back to another device")
    selected.backupDevice = "usb:android"
    expect(selected.matchesBackupDevice(android) && !selected.matchesBackupDevice(phone) &&
           decision(slow, settings: selected, fresh: allFresh, others: [android]).targetInterface == "en7",
           "An explicitly selected Android wins over a higher-scoring iPhone")
    selected.backupDevice = "svc:Ethernet"
    expect(selected.matchesBackupDevice(ethernet) && !selected.matchesBackupDevice(phone) &&
           decision(slow, settings: selected, fresh: allFresh, others: [ethernet]).targetInterface == "en6",
           "Select the exact service policy key when requested")
    let fromDevice = decision(home(15, 5), backup: ethernet, onPhone: true, settings: selected, fresh: allFresh)
    expect(fromDevice.targetInterface == "en0" && fromDevice.isHomeFailback,
           "Device-only mode allows the recovered home network")
    selected.backupDevice = "svc:Ether"
    expect(!selected.matchesBackupDevice(ethernet) &&
           decision(slow, backup: ethernet, settings: selected, fresh: allFresh).targetInterface == nil,
           "A partial service key cannot authorize a different backup")
    expect(decision(slow).targetInterface == "en5", "Low upload switches even with fast download and good ping")
    expect(decision(home(5, 15)).targetInterface == "en5", "Low download independently selects the USB backup")
    expect(decision(home(nil, 1)).targetInterface == "en5" &&
           decision(home(1, nil)).targetInterface == "en5", "Either confirmed low result suffices despite other missing probe")
    expect(decision(home(100, 1, count: 1)).targetInterface == nil, "First speed dip is tolerated")
    expect(decision(home(100, nil)).targetInterface == nil &&
           decision(home(100, 1, age: 120)).targetInterface == nil, "Unknown or stale measurements do not force a switch")
    expect(decision(slow, mode: .paused).targetInterface == nil &&
           decision(slow, mode: .locked).targetInterface == nil, "Pause and Lock suppress speed-based switches")
    expect(decision(slow, switched: now.addingTimeInterval(-1)).targetInterface == nil, "Anti-flap cooldown applies to slow links")
    expect(decision(slow, fresh: ["en0"]).targetInterface == nil, "Only a freshly probed USB backup can be selected")
    var unavailable = phone
    unavailable.httpOK = false
    expect(decision(slow, backup: unavailable).targetInterface == nil, "Never select a backup without internet confirmation")
    unavailable.httpOK = true
    unavailable.packetLossPct = 95
    expect(decision(slow, backup: unavailable).targetInterface == nil, "Never select a backup with severe packet loss")
    var optedOut = config
    optedOut.links[phone.policyKey, default: LinkPolicy()].allowAutomatic = false
    expect(decision(slow, settings: optedOut).targetInterface == nil, "No automatic transfer to an excluded backup")
    var elsewhere = slow
    elsewhere.isHomeWiFi = false
    expect(decision(elsewhere).targetInterface == nil, "Home thresholds do not apply on other networks")
    var manual = config
    manual.speedtestIntervalSec = 0
    expect(!slow.needsBackup(at: now, settings: manual), "Manual tests alone do not enable speed rules")
    let restored = decision(home(15, 5), onPhone: true)
    expect(restored.targetInterface == "en0" && restored.isHomeFailback, "Two fresh recovered readings restore home")
    expect(decision(home(15, 5, count: 1), onPhone: true).targetInterface == nil &&
           decision(home(15, 4), onPhone: true).targetInterface == nil, "No early return after one test or a partial recovery")
    var unhealthy = home(15, 5)
    unhealthy.httpOK = false
    expect(decision(unhealthy, onPhone: true).targetInterface == nil, "A recovered throughput needs healthy internet")

    var failedUSB = phone
    failedUSB.httpOK = false
    failedUSB.status = .offline
    let emergencyReturn = decision(slow, backup: failedUSB, onPhone: true, emergencyStreak: 1)
    expect(emergencyReturn.targetInterface == "en0" && emergencyReturn.isHomeFailback,
           "Two USB internet failures restore even a slow working home Wi-Fi")
    expect(decision(slow, backup: failedUSB, onPhone: true).targetInterface == nil &&
           decision(slow, backup: unavailable, onPhone: true, emergencyStreak: 1).targetInterface == nil,
           "One failed USB probe or packet loss alone cannot force a slow home return")
    var lossyHome = slow
    lossyHome.packetLossPct = 95
    var excludedHome = config
    excludedHome.links[slow.policyKey, default: LinkPolicy()].allowAutomatic = false
    expect(decision(unhealthy, backup: failedUSB, onPhone: true, emergencyStreak: 1).targetInterface == nil &&
           decision(lossyHome, backup: failedUSB, onPhone: true, emergencyStreak: 1).targetInterface == nil &&
           decision(slow, backup: failedUSB, onPhone: true, settings: excludedHome, emergencyStreak: 1).targetInterface == nil &&
           decision(slow, backup: failedUSB, onPhone: true, fresh: ["en5"], emergencyStreak: 1).targetInterface == nil,
           "Emergency home return requires fresh working internet, acceptable loss and permission")
    var slowUSB = phone
    slowUSB.transferEvidence = slow.transferEvidence
    expect(!slowUSB.usableBackup(at: now, settings: config, allowSlowHome: true),
           "Emergency exception does not admit a slow non-home backup")

    config.wireless = WirelessSettings(enabled: true, deviceID: "device-a", deviceName: "Phone", retryMinutes: 7)
    let session = WirelessSession(phoneSSID: "Phone", deviceID: "device-a", home: config.homeWiFiSSID, nextCheck: now)
    expect(!session.mayReturn(config, ssid: "Phone", now: now.addingTimeInterval(-1), mode: .auto) &&
           session.mayReturn(config, ssid: "Phone", now: now, mode: .auto), "Hotspot recovery waits for the scheduled check")
    expect(!session.mayReturn(config, ssid: "Other", now: now, mode: .auto) &&
           !session.mayReturn(config, ssid: nil, now: now, mode: .auto), "An unrelated or hidden SSID is not our session")
    expect(!session.mayReturn(config, ssid: "Phone", now: now, mode: .paused) &&
           !session.mayReturn(config, ssid: "Phone", now: now, mode: .locked), "Pause and Lock suppress wireless return")
    var changed = config
    changed.wireless.deviceID = "device-b"
    expect(!session.matches(changed), "The same phone name cannot substitute for a different device identifier")
    changed = config
    changed.homeWiFiSSID = "Other"
    expect(!session.matches(changed), "Changing home invalidates a wireless session")
    expect(!config.wireless.configured(home: "<redacted>") && !config.wireless.configured(home: "Phone") &&
           !config.wireless.configured(home: ""), "Require an explicit distinct home SSID")
    config.limits.up = 2.5
    func roundTrip(_ value: AppSettings) -> AppSettings? {
        try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(value))
    }
    expect(roundTrip(config) == config, "Thresholds, retry interval and selected phone survive reload")
    var saved = config
    saved.wireless.deviceID = HotspotDevice.savedNetworkID
    let wifiSession = WirelessSession(phoneSSID: "Phone", deviceID: HotspotDevice.savedNetworkID,
                                      home: saved.homeWiFiSSID, nextCheck: now)
    expect(wifiSession.matches(saved) && !saved.wireless.needsDiscovery && config.wireless.needsDiscovery,
           "Only Instant Hotspot needs a discovered Apple device")
    expect(roundTrip(saved) == saved, "Saved network mode survives a settings reload")
    saved.wireless.deviceName = "Other"
    expect(!wifiSession.matches(saved), "Renaming a saved hotspot invalidates the old session")
    saved.wireless.deviceName = saved.homeWiFiSSID
    expect(!saved.wirelessReady, "Do not switch between identical Wi-Fi names")
    for ssid in ["", "  ", "<redacted>", "bad\nname", "a\0b", "-flag", String(repeating: "é", count: 17)] {
        saved.wireless.deviceName = ssid
        expect(!saved.wirelessReady, "Reject invalid saved network names before scanning")
    }
    saved.wireless.deviceName = String(repeating: "é", count: 16)
    expect(saved.wirelessReady, "Allow up to 32 UTF-8 bytes")
    config.limits.recoveryUp = 1
    config.wireless.retryMinutes = 0
    let sanitized = roundTrip(config)
    expect(sanitized?.limits.recoveryUp == 2.5 && sanitized?.wireless.retryMinutes == 1,
           "Decoding enforces hysteresis and bounds the retry period")
}

private func testMenuBarState() {
    var wifi = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true)
    wifi.customName = "Alias"
    var config = AppSettings.default
    config.language = .ru
    func status(_ active: NetworkChannel?, missing: Bool = false, switching: Bool = false) -> MenuBarState {
        MenuBarState(active: active, mode: .auto, settings: config, missingBackup: missing, switching: switching)
    }
    expect(status(wifi).title.hasPrefix("TP-Link_AFAC"), "Menu bar identifies the Wi-Fi network rather than the adapter or an alias")
    for option in [MenuMetric.minimal, .automatic, .connection, .score, .combined, .latency] {
        config.menuMetric = option
        config.compactMenuBar = true
        let absent = status(wifi, missing: true)
        expect(absent.indicator == .backupMissing && absent.title == wifi.ssid,
               "Missing backup forces a warning and the active SSID in \(option) mode")
    }
    config.menuMetric = .minimal
    expect(status(wifi).title.isEmpty && status(wifi).indicator == .normal, "A restored backup clears the override")
    let usb = makeChannel(iface: "en5", service: "USB", kind: .iphoneUSB, isActive: true)
    expect(status(usb, missing: true).title == "iPhone USB", "Physical backup is named accurately")
    wifi.status = .offline
    expect(status(wifi, missing: true).indicator == .offline && status(wifi).title == wifi.ssid,
           "An offline current connection keeps the SSID and takes priority")
    expect(status(nil).title == "Нет сети" && status(nil, switching: true).indicator == .idle,
           "No current route never shows a previous SSID")
    expect(MenuBarState.shortName("A\nB") == "AB" && MenuBarState.shortName("WirelessNetworkName-Guest").hasSuffix("-Guest"),
           "Long network names preserve the distinguishing suffix and cannot introduce line breaks")
}
