import Foundation

@main
struct TestRunner {
    static func main() async {
        await runAllTests()
    }
}

var failures = 0

func expect(_ condition: @autoclosure () -> Bool, _ message: String, line: Int = #line) {
    if !condition() {
        failures += 1
        fputs("FAIL [line \(line)]: \(message)\n", stderr)
    } else {
        print("PASS: \(message)")
    }
}

func makeChannel(
    iface: String,
    service: String?,
    kind: ChannelKind,
    isActive: Bool,
    isHome: Bool = false,
    status: ChannelStatus = .healthy,
    score: Int = 80,
    ping: Double? = 35,
    loss: Double = 0,
    httpOK: Bool = true,
    speed: Double? = 10.0,
    gateway: String? = "10.0.0.1"
) -> NetworkChannel {
    NetworkChannel(
        interfaceName: iface,
        serviceName: service,
        ipAddress: "10.0.0.2",
        gateway: gateway,
        ssid: kind == .wifi ? "TP-Link_AFAC" : nil,
        kind: kind,
        customName: nil,
        isActive: isActive,
        isHomeWiFi: isHome,
        status: status,
        score: score,
        avgPingMs: ping,
        jitterMs: 5,
        packetLossPct: loss,
        httpOK: httpOK,
        ttfbMs: 120,
        speedMbps: speed,
        lastSpeedTestAt: Date(),
        lastProbeAt: Date(),
        history: []
    )
}

func runAllTests() async {
    // Pin original regression scenarios to the legacy relative-speed policy.
    var originalSettings = AppSettings.default
    originalSettings.limits.enabled = false
    testTransferPolicy()
    testUploadProbes()
    await runHotspotAdapterTests()
    await testWirelessFlow()
    await testFullServiceOrder()
    await testServiceNames()
    testDeviceDiscovery()
    await testCustomSSIDs()


// 1. Test parseNetworkServiceOrder
let serviceOutput = """
An asterisk (*) denotes that a network service is disabled.
(1) iPhone USB
(Hardware Port: iPhone USB, Device: en5)

(2) Wi-Fi
(Hardware Port: Wi-Fi, Device: en0)

(*) Bluetooth PAN
(Hardware Port: Bluetooth PAN, Device: en3)

(3) Thunderbolt Bridge
(Hardware Port: Thunderbolt Bridge, Device: bridge0)
"""
let parsedServices = NetworkDiscovery.parseNetworkServiceOrder(serviceOutput)
expect(parsedServices.count == 4, "parseNetworkServiceOrder parses all 4 entries")
expect(parsedServices[0].name == "iPhone USB" && parsedServices[0].device == "en5" && parsedServices[0].isEnabled, "parses service with spaces (iPhone USB)")
expect(parsedServices[2].name == "Bluetooth PAN" && !parsedServices[2].isEnabled, "marks (*) service as disabled")

// 2. Test parseRoutingGateways
let netstatOutput = """
Routing tables

Internet:
Destination        Gateway            Flags               Netif Expire
default            10.129.136.41      UGScg                 en0
default            172.20.10.1        UGScIg                en5
10.129.136/24      link#11            UCS                   en0
"""
let parsedRoutes = NetworkDiscovery.parseRoutingGateways(netstatOutput)
expect(parsedRoutes.defaultInterface == "en0", "detects unscoped default interface en0")
expect(parsedRoutes.gatewaysByInterface["en5"] == "172.20.10.1", "extracts scoped gateway for en5")

// 3. Test parsePingOutput (healthy, partial loss, 100% loss)
let pingHealthy = """
PING 1.1.1.1 (1.1.1.1): 56 data bytes
--- 1.1.1.1 ping statistics ---
4 packets transmitted, 4 packets received, 0.0% packet loss
round-trip min/avg/max/stddev = 28.551/57.895/241.717/61.756 ms
"""
let p1 = InterfaceProber.parsePingOutput(pingHealthy)
expect(p1.packetLossPct == 0.0 && p1.avgMs == 57.895 && p1.jitterMs == 61.756, "parses healthy ping stats")

let pingLoss = """
4 packets transmitted, 3 packets received, 25.0% packet loss
round-trip min/avg/max/stddev = 30.0/40.0/50.0/8.0 ms
"""
let p2 = InterfaceProber.parsePingOutput(pingLoss)
expect(p2.packetLossPct == 25.0 && p2.received == 3, "parses 25% packet loss")

let pingDead = """
4 packets transmitted, 0 packets received, 100.0% packet loss
"""
let p3 = InterfaceProber.parsePingOutput(pingDead)
expect(p3.packetLossPct == 100.0 && p3.avgMs == nil, "parses 100% packet loss")

// 4. Test computeHealthScore
let goodScore = InterfaceProber.computeHealthScore(avgPingMs: 35, jitterMs: 5, packetLossPct: 0, httpOK: true, speedMbps: 15.0)
let badScore = InterfaceProber.computeHealthScore(avgPingMs: 140, jitterMs: 70, packetLossPct: 20, httpOK: true, speedMbps: 0.25)
let deadScore = InterfaceProber.computeHealthScore(avgPingMs: nil, jitterMs: nil, packetLossPct: 100, httpOK: false, speedMbps: 0)
expect(goodScore > 80, "high speed + low ping gives high score (\(goodScore))")
expect(badScore < 30, "0.25 Mbps + 20% loss gives low score (\(badScore))")
expect(deadScore == 0, "dead link gives score 0")

// 5. Test Emergency Failover (2 consecutive bad cycles)
let wifiDead = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true, isHome: true, status: .offline, score: 0, ping: nil, loss: 100, httpOK: false, speed: 0)
let iphoneGood = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB, isActive: false, status: .healthy, score: 85, ping: 35, loss: 0, httpOK: true, speed: 12.0)

let em1 = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [wifiDead, iphoneGood],
    activeInterface: "en0",
    emergencyBadStreak: 0,
    betterCandidateStreak: [:],
    homeHealthyStreak: 0,
    lastSwitchAt: nil,
    now: Date(),
    settings: originalSettings
))
expect(em1.targetInterface == nil && em1.nextEmergencyBadStreak == 1, "emergency waits for 2nd bad cycle before switching")

let em2 = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [wifiDead, iphoneGood],
    activeInterface: "en0",
    emergencyBadStreak: em1.nextEmergencyBadStreak,
    betterCandidateStreak: [:],
    homeHealthyStreak: 0,
    lastSwitchAt: nil,
    now: Date(),
    settings: originalSettings
))
expect(em2.targetInterface == "en5", "emergency switches to iPhone USB on 2nd bad cycle")

// 6. Test Lock mode suppresses switching
let lockedOut = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .locked,
    channels: [wifiDead, iphoneGood],
    activeInterface: "en0",
    emergencyBadStreak: 5,
    betterCandidateStreak: [:],
    homeHealthyStreak: 0,
    lastSwitchAt: nil,
    now: Date(),
    settings: originalSettings
))
expect(lockedOut.targetInterface == nil, "locked mode suppresses auto failover")

// 7. Test Smart Upgrade anti-flap cooldown & 4-cycle streak
let s24Slow = makeChannel(iface: "feth0", service: nil, kind: .androidUSB, isActive: true, status: .degraded, score: 40, ping: 90, loss: 5, httpOK: true, speed: 0.8)
let now = Date()
let cooldownBlocked = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [s24Slow, iphoneGood],
    activeInterface: "feth0",
    emergencyBadStreak: 0,
    betterCandidateStreak: ["en5": 3],
    homeHealthyStreak: 0,
    lastSwitchAt: now.addingTimeInterval(-15),
    now: now,
    settings: originalSettings
))
expect(cooldownBlocked.targetInterface == nil, "anti-flap cooldown blocks switch within 45s")

let upgradeAllowed = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [s24Slow, iphoneGood],
    activeInterface: "feth0",
    emergencyBadStreak: 0,
    betterCandidateStreak: ["en5": 3],
    homeHealthyStreak: 0,
    lastSwitchAt: now.addingTimeInterval(-60),
    now: now,
    settings: originalSettings
))
expect(upgradeAllowed.targetInterface == "en5", "smart upgrade triggers on 4th better cycle after cooldown")

// 8. Test Home Wi-Fi Priority Failback (3 stable cycles)
let wifiRecovered = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: false, isHome: true, status: .healthy, score: 90, ping: 20, loss: 0, httpOK: true, speed: 35.0)
let iphoneActive = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB, isActive: true, status: .healthy, score: 85, ping: 35, loss: 0, httpOK: true, speed: 12.0)

let fb = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [wifiRecovered, iphoneActive],
    activeInterface: "en5",
    emergencyBadStreak: 0,
    betterCandidateStreak: [:],
    homeHealthyStreak: 2,
    lastSwitchAt: now.addingTimeInterval(-10),
    now: now,
    settings: originalSettings
))
expect(fb.targetInterface == nil && fb.nextHomeHealthyStreak == 3,
       "a healthy primary waits for the configured pause even without speed thresholds")
let resumed = FailoverEngine.evaluateFailoverDecision(.init(
    mode: .auto, channels: [wifiRecovered, iphoneActive], activeInterface: "en5",
    emergencyBadStreak: 0, betterCandidateStreak: [:], homeHealthyStreak: fb.nextHomeHealthyStreak,
    lastSwitchAt: now.addingTimeInterval(-originalSettings.antiFlapCooldownSec),
    now: now, settings: originalSettings))
expect(resumed.targetInterface == "en0" && resumed.isHomeFailback,
       "a healthy home connection wins when the configured pause expires")

// 9. Test Emergency anti-ping-pong cooldown (15s) & refusing equally broken backup
let emCooldownBlocked = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [wifiDead, iphoneGood],
    activeInterface: "en0",
    emergencyBadStreak: 1,
    betterCandidateStreak: [:],
    homeHealthyStreak: 0,
    lastSwitchAt: now.addingTimeInterval(-8),
    now: now,
    settings: originalSettings
))
expect(emCooldownBlocked.targetInterface == nil, "emergency cooldown blocks switch within 15s")

let iphoneAlsoBad = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB, isActive: false, status: .degraded, score: 10, ping: 900, loss: 50, httpOK: false, speed: nil)
let wifiDegraded = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true, isHome: true, status: .degraded, score: 15, ping: 100, loss: 30, httpOK: false, speed: 0.2)
let noEqualBadSwitch = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(
    mode: .auto,
    channels: [wifiDegraded, iphoneAlsoBad],
    activeInterface: "en0",
    emergencyBadStreak: 1,
    betterCandidateStreak: [:],
    homeHealthyStreak: 0,
    lastSwitchAt: now.addingTimeInterval(-30),
    now: now,
    settings: originalSettings
))
expect(noEqualBadSwitch.targetInterface == nil, "refuses to emergency-switch to equally broken backup")

// 10. Test non-zero degraded score on 0%-loss ping when HTTP transiently times out
let transientHttpTimeoutScore = InterfaceProber.computeHealthScore(avgPingMs: 45, jitterMs: 10, packetLossPct: 0, httpOK: false, speedMbps: nil)
expect(transientHttpTimeoutScore >= 10, "0%-loss ping with transient HTTP timeout stays non-zero (\(transientHttpTimeoutScore))")

// 11. Test depersonalized default settings
expect(AppSettings.default.homeWiFiSSID == "", "default homeWiFiSSID is depersonalized (empty)")

// 12. Test HealthColor continuous RGB interpolation
let c0 = HealthColor.rgb(forScore: 0)
let c50 = HealthColor.rgb(forScore: 50)
let c100 = HealthColor.rgb(forScore: 100)
expect(c0.r > 0.9 && c0.g < 0.35, "HealthColor score 0 is red")
expect(c50.r > 0.8 && c50.g > 0.5, "HealthColor score 50 is warm amber/orange")
expect(c100.g > 0.7 && c100.b > 0.5, "HealthColor score 100 is emerald-cyan")

// 13. Test adaptive backup probe multiplier
expect(FailoverEngine.backupProbeIntervalMultiplier(activeScore: 85, activeLossPct: 0, adaptiveEnabled: true) == 4, "adaptive multiplier is 4x when healthy")
expect(FailoverEngine.backupProbeIntervalMultiplier(activeScore: 55, activeLossPct: 2, adaptiveEnabled: true) == 2, "adaptive multiplier is 2x when degraded")
expect(FailoverEngine.backupProbeIntervalMultiplier(activeScore: 25, activeLossPct: 0, adaptiveEnabled: true) == 1, "adaptive multiplier is 1x when poor")
expect(FailoverEngine.backupProbeIntervalMultiplier(activeScore: 85, activeLossPct: 0, adaptiveEnabled: false) == 1, "adaptive multiplier is 1x when disabled")

// 14. Test backward-compatible AppSettings decoding from legacy JSON
let legacyJSON = """
{"homeWiFiSSID":"MyRouter","speedtestIntervalSec":120,"compactMenuBar":true,"emergencyLossThresholdPct":25,"smartUpgradeScoreDelta":20,"antiFlapCooldownSec":45,"customNamesByKey":{},"manualHomeInterfaces":[]}
""".data(using: .utf8)!
let decodedLegacy = try? JSONDecoder().decode(AppSettings.self, from: legacyJSON)
expect(decodedLegacy != nil && decodedLegacy?.pingIntervalSec == 5 && decodedLegacy?.speedtestSizeKB == 512 && decodedLegacy?.homeWiFiSSID == "MyRouter", "legacy AppSettings JSON decodes with new defaults")

// 15. Test SettingsPreset application
let eco = AppSettings.default.applyingPreset(.eco)
let maxP = AppSettings.default.applyingPreset(.max)
expect(eco.pingIntervalSec == 10 && eco.speedtestSizeKB == 256 && eco.adaptiveBackupProbing, "eco preset applies expected values")
expect(maxP.pingIntervalSec == 3 && maxP.speedtestSizeKB == 1024 && !maxP.adaptiveBackupProbing, "max preset applies expected values")

// 16. Test Localization (EN default + RU distinct strings)
expect(AppSettings.default.language == .en, "default language is English (.en)")
expect(decodedLegacy?.language == .en, "legacy AppSettings JSON defaults language to .en")
expect(AppLanguage.allCases == [.en, .ru], "Language picker offers English and Russian")
let oldLanguageData = Data(#"{"language":"uk","homeWiFiSSID":"MyRouter"}"#.utf8)
let migratedSettings = try? JSONDecoder().decode(AppSettings.self, from: oldLanguageData)
expect(migratedSettings?.language == .ru && migratedSettings?.homeWiFiSSID == "MyRouter",
       "Legacy language choice migrates to Russian without losing network settings")
let encodedLanguage = try? JSONEncoder().encode(migratedSettings?.language)
expect(encodedLanguage == Data(#""ru""#.utf8), "Migrated language saves with the Russian code")
let lEn = L10n(lang: .en)
let lRu = L10n(lang: .ru)
expect(!lEn.settingsTitle.isEmpty && !lRu.settingsTitle.isEmpty && lEn.settingsTitle != lRu.settingsTitle, "EN and RU localizations have distinct non-empty strings")
expect(!lEn.quitAndRestore.isEmpty && !lRu.quitAndRestore.isEmpty && lEn.quitAndRestore != lRu.quitAndRestore, "EN and RU quit button strings differ")

// 17. Test stale backup/home data does NOT advance streaks when omitted from freshlyProbedInterfaces
let staleNow = Date()
let staleActive = makeChannel(iface: "en5", service: "iPhone USB", kind: .iphoneUSB, isActive: true, score: 50, speed: 5.0)
let staleHome = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: false, isHome: true, score: 92, ping: 15, loss: 0, httpOK: true, speed: 20.0)
let staleDecision = FailoverEngine.evaluateFailoverDecision(
    FailoverDecisionInput(
        mode: .auto,
        channels: [staleActive, staleHome],
        activeInterface: "en5",
        freshlyProbedInterfaces: ["en5"],
        emergencyBadStreak: 0,
        betterCandidateStreak: ["en0": 3],
        homeHealthyStreak: 2,
        lastSwitchAt: staleNow.addingTimeInterval(-120),
        now: staleNow,
        settings: originalSettings
    )
)
expect(staleDecision.targetInterface == nil, "stale backup/home metrics do not trigger switch")
expect(staleDecision.nextHomeHealthyStreak == 2, "stale homeHealthyStreak stays unchanged at 2")
expect(staleDecision.nextBetterCandidateStreak["en0"] == 3, "stale betterCandidateStreak stays unchanged at 3")

let freshDecision = FailoverEngine.evaluateFailoverDecision(
    FailoverDecisionInput(
        mode: .auto,
        channels: [staleActive, staleHome],
        activeInterface: "en5",
        freshlyProbedInterfaces: ["en5", "en0"],
        emergencyBadStreak: 0,
        betterCandidateStreak: ["en0": 3],
        homeHealthyStreak: 2,
        lastSwitchAt: staleNow.addingTimeInterval(-120),
        now: staleNow,
        settings: originalSettings
    )
)
expect(freshDecision.targetInterface == "en0" && freshDecision.isHomeFailback, "fresh home probe advances streak and triggers failback")

// 18. Test VPN interface exclusion & classification
expect(NetworkDiscovery.isVPNInterface("utun0") && NetworkDiscovery.isVPNInterface("ipsec0") && NetworkDiscovery.isVPNInterface("ppp0"), "isVPNInterface detects utun/ipsec/ppp")
expect(!NetworkDiscovery.isVPNInterface("en0") && !NetworkDiscovery.isVPNInterface("feth0"), "isVPNInterface allows en0 and feth0")
expect(NetworkDiscovery.classifyInterface(interfaceName: "utun3", serviceName: nil, hardwarePort: nil) != .androidUSB, "utun3 is not classified as Android USB")
expect(NetworkDiscovery.classifyInterface(interfaceName: "feth0", serviceName: nil, hardwarePort: nil) == .androidUSB, "feth0 remains classified as Android USB")

// 19. Test active physical interface resolution under full-tunnel VPN
let vpnServices = [
    NetworkServiceEntry(index: 1, name: "Wi-Fi", hardwarePort: "Wi-Fi", device: "en0", isEnabled: true),
    NetworkServiceEntry(index: 2, name: "iPhone USB", hardwarePort: "iPhone USB", device: "en5", isEnabled: true)
]
let resolvedUnderVPN = NetworkDiscovery.resolveActivePhysicalInterface(
    routingDefault: "utun3",
    scPrimaryInterface: "en0",
    enabledServices: vpnServices,
    activeIPv4: ["en0": "192.168.1.10", "en5": "172.20.10.2"]
)
expect(resolvedUnderVPN == "en0", "resolveActivePhysicalInterface ignores utun3 and resolves en0")

let resolvedFromOrder = NetworkDiscovery.resolveActivePhysicalInterface(
    routingDefault: "utun3",
    scPrimaryInterface: "utun3",
    enabledServices: vpnServices,
    activeIPv4: ["en5": "172.20.10.2"]
)
expect(resolvedFromOrder == "en5", "resolveActivePhysicalInterface falls back to service order when scPrimary is VPN")

// 20. Test ShellRunner handles >128 KB stdout without pipe deadlock
let largeSync = ShellRunner.runSync(
    executable: "/bin/sh",
    arguments: ["-c", "head -c 150000 /dev/zero | tr '\\0' 'A'"],
    timeout: 5.0
)
expect(!largeSync.timedOut && largeSync.exitCode == 0 && largeSync.stdout.count == 150000, "ShellRunner.runSync reads 150KB without deadlock")

let largeAsyncRes = await ShellRunner.run(
    executable: "/bin/sh",
    arguments: ["-c", "head -c 150000 /dev/zero | tr '\\0' 'B'"],
    timeout: 5.0
)
expect(!largeAsyncRes.timedOut && largeAsyncRes.exitCode == 0 && largeAsyncRes.stdout.count == 150000, "ShellRunner.run reads 150KB without deadlock")

// 21. Test NotificationManager.appleScriptArguments safely passes malicious strings via argv
let evilTitle = "Wi-Fi\" & do shell script \"id"
let evilBody = "Switched \\\"to\\\" link"
let osaArgs = NotificationManager.appleScriptArguments(title: evilTitle, body: evilBody)
let dashIdx = osaArgs.firstIndex(of: "--")
expect(dashIdx != nil && osaArgs.count == dashIdx! + 3 && osaArgs[dashIdx! + 1] == evilBody && osaArgs[dashIdx! + 2] == evilTitle, "NotificationManager passes title/body safely via argv after --")
expect(!osaArgs[..<(dashIdx ?? 0)].contains(where: { $0.contains("shell script") }), "osascript script body contains no interpolated payload")


let blockedScore = InterfaceProber.computeHealthScore(avgPingMs: nil, jitterMs: nil, packetLossPct: 100, httpOK: true, speedMbps: 20)
expect(InterfaceProber.classifyStatus(score: blockedScore, httpOK: true, packetLossPct: 100, avgPingMs: nil) == .healthy, "ICMP filtering does not imply outage")
expect(!InterfaceProber.parseCurlTrace("302 0.05").httpOK, "redirect is not connectivity confirmation")
let clean = ProbeSample(timestamp: now, avgPingMs: 35, jitterMs: 1, packetLossPct: 0, httpOK: true, ttfbMs: 55, speedMbps: nil, score: 90)
expect(FailoverEngine.windowLoss(raw: 25, history: [clean,clean,clean,clean], now: now) == 5, "smooth a single lost packet")
expect(FailoverEngine.windowLoss(raw: 100, history: [clean], now: now) == 100, "full outage bypasses smoothing")
expect(FailoverEngine.windowLoss(raw: 25, history: [clean], now: now.addingTimeInterval(60)) == 25, "ignore expired samples")
let slowHome = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true, isHome: true, score: 45, speed: 1)
func decide(_ active: NetworkChannel, _ backup: NetworkChannel, _ policy: RoutingPolicy = .preferHome,
            fresh: Bool = true, automatic: Bool = true) -> String? {
    var settings = originalSettings
    settings.routingPolicy = policy
    settings.links[backup.policyKey, default: LinkPolicy()].allowAutomatic = automatic
    return FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(mode: .auto, channels: [active, backup],
        activeInterface: active.interfaceName, freshlyProbedInterfaces: fresh ? [active.interfaceName, backup.interfaceName] : [active.interfaceName],
        emergencyBadStreak: 1, betterCandidateStreak: [backup.interfaceName: 3], homeHealthyStreak: 2,
        lastSwitchAt: nil, now: now, settings: settings)).targetInterface
}
expect(decide(slowHome, iphoneGood) == "en5" && decide(iphoneActive, slowHome) == nil, "no slow home oscillation")
var fast = iphoneGood
fast.score = 98
fast.speedMbps = 90
var decent = wifiRecovered
decent.score = 72
decent.speedMbps = 5
expect(decide(decent, fast) == nil && decide(fast, decent) == "en0", "home priority is consistent in both directions")
expect(decide(decent, fast, .bestQuality) == "en5" && decide(fast, decent, .bestQuality) == nil, "quality ignores home flag")
expect(decide(slowHome, iphoneGood, .failoverOnly) == nil && decide(wifiDead, iphoneGood, .failoverOnly) == "en5", "failover only skips upgrades")
expect(decide(wifiDead, iphoneGood, fresh: false) == nil, "emergency rejects stale backups")
expect(decide(wifiDead, iphoneGood, automatic: false) == nil, "excluded backup cannot be auto-selected")
var activeName = "en0"
var upgradeStreaks: [String: Int] = [:]
var homeStreak = 0
var changed: Date?
var switches: [String] = []
for i in 0...20 {
    let time = now.addingTimeInterval(Double(i * 20))
    let result = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(mode: .auto,
        channels: [slowHome, fast], activeInterface: activeName, emergencyBadStreak: 0,
        betterCandidateStreak: upgradeStreaks, homeHealthyStreak: homeStreak,
        lastSwitchAt: changed, now: time, settings: originalSettings))
    upgradeStreaks = result.nextBetterCandidateStreak
    homeStreak = result.nextHomeHealthyStreak
    if let target = result.targetInterface {
        activeName = target
        changed = time
        switches.append(target)
    }
}
expect(switches == ["en5"], "21 unchanged observations produce one upgrade and no bounce")
var preferred = AppSettings.default
let androidGood = makeChannel(iface: "feth0", service: nil, kind: .androidUSB, isActive: false, score: 71)
preferred.links[androidGood.policyKey, default: LinkPolicy()].priority = 5
let priorityDecision = FailoverEngine.evaluateFailoverDecision(FailoverDecisionInput(mode: .auto,
    channels: [wifiDead, iphoneGood, androidGood], activeInterface: "en0", emergencyBadStreak: 1,
    betterCandidateStreak: [:], homeHealthyStreak: 0, lastSwitchAt: nil, now: now, settings: preferred))
expect(priorityDecision.targetInterface == "feth0", "priority selects among viable emergency links")
let filtered = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: true,
    score: blockedScore, ping: nil, loss: 100, httpOK: true, speed: 20)
expect(decide(filtered, iphoneGood, .failoverOnly) == nil, "blocked ICMP does not cause emergency switch")
expect(decide(wifiDead, filtered, .failoverOnly) == nil, "skip duplicate active interface")
let prefixedRoutes = NetworkDiscovery.parseRoutingGateways("default 10.0.0.1 UGScI en0\ndefault 10.0.0.2 UGSc en0")
expect(prefixedRoutes.gatewaysByInterface["en0"] == "10.0.0.2", "unscoped gateway wins over earlier scoped gateway")
var testSettings = AppSettings.default
testSettings.speedtestIntervalSec = 0
func scheduled(_ manual: Bool, _ used: Int = 0) -> Bool {
    FailoverEngine.shouldTest(iphoneGood, settings: testSettings, manual: manual, used: used, last: nil, now: now, multiplier: 4)
}
expect(!scheduled(false) && scheduled(true), "manual mode blocks automatic startup test")
testSettings.speedtestIntervalSec = 120
testSettings.links[iphoneGood.policyKey, default: LinkPolicy()].dailyMiB = 1
expect(scheduled(false, 262144) && !scheduled(false, 262145), "respect combined download and upload budget")
testSettings.links[iphoneGood.policyKey]?.automaticTests = false
expect(!scheduled(false) && scheduled(true), "per-link test opt out")
expect((try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(testSettings))) == testSettings, "link preferences survive restart")

let suite = "LinkPulseTests.\(UUID())"
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let store = SettingsStore(defaults: defaults)
var order = ["iPhone USB", "Wi-Fi"]
var failWrite = true
var writes = 0
var underlying = "en0"
var gateway = "192.168.1.1"
var followOrder = false
var permitted = true
let routes = RouteSwitcher(settingsStore: store) { executable, args, _ in
    var out = ""
    var code: Int32 = 0
    if args.contains("-l") {
        code = permitted ? 0 : 1
    } else if executable == "/usr/sbin/netstat" {
        out = "default \(gateway) UGScg \(underlying)"
    } else if args.contains("/sbin/route"), let gw = args.last {
        gateway = gw
        underlying = gw == "192.168.1.1" ? "en0" : "feth0"
    } else if executable == "/usr/sbin/networksetup" {
        out = order.enumerated().map { "(\($0.offset + 1)) \($0.element)\n(Hardware Port: \($0.element), Device: \($0.element == "Wi-Fi" ? "en0" : "en5"))" }.joined(separator: "\n")
    } else if args.contains("-ordernetworkservices") && !args.contains("-l") {
        writes += 1
        if failWrite { code = 1 } else { order = Array(args.dropFirst(3)) }
        if followOrder { underlying = order.first == "Wi-Fi" ? "en0" : "en5" }
    }
    return CommandResult(exitCode: code, stdout: out, stderr: "", timedOut: false)
}
expect(routes.restoreOriginalOrderSync() && writes == 0, "monitoring alone never changes order")
store.saveOriginalServiceOrder(["Wi-Fi","iPhone USB"])
defaults.set(order, forKey: "LinkPulse.appliedOrder")
expect(!routes.restoreOriginalOrderSync() && store.loadOriginalServiceOrder() != nil, "failed restoration keeps recovery data")
failWrite = false
expect(routes.restoreOriginalOrderSync() && order.first == "Wi-Fi" && store.loadOriginalServiceOrder() == nil, "successful retry verifies order and clears journal")
store.saveOriginalServiceOrder(["iPhone USB","Wi-Fi"])
defaults.set(["iPhone USB","Wi-Fi"], forKey: "LinkPulse.appliedOrder")
expect(routes.restoreOriginalOrderSync() && writes == 2 && order.first == "Wi-Fi", "do not overwrite external reorder")


func switched(_ result: SwitchOutcome) -> Bool {
    if case .success = result { return true }
    return false
}
let unconfirmed = await routes.switchTo(channel: iphoneGood)
expect(!switched(unconfirmed) && order.first == "Wi-Fi", "unconfirmed route rolls back instead of reporting success")
followOrder = true
let confirmed = await routes.switchTo(channel: iphoneGood)
expect(switched(confirmed) && underlying == "en5" && store.loadOriginalServiceOrder()?.first == "Wi-Fi", "confirmed switch saves original order")
let restarted = RouteSwitcher(settingsStore: store, run: { executable, args, timeout in
    if executable == "/usr/sbin/networksetup" {
        let text = order.enumerated().map { "(\($0.offset + 1)) \($0.element)\n(Hardware Port: \($0.element), Device: \($0.element == "Wi-Fi" ? "en0" : "en5"))" }.joined(separator: "\n")
        return CommandResult(exitCode: 0, stdout: text, stderr: "", timedOut: false)
    }
    if !args.contains("-l") { order = Array(args.dropFirst(3)); underlying = "en0" }
    return CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
})
let recovered = await restarted.recover()
expect(recovered && order.first == "Wi-Fi", "restart recovers interrupted override")
let bridge = await routes.switchTo(channel: s24Slow)
expect(switched(bridge) && underlying == "feth0" && store.loadDidOverrideDefaultRoute(), "USB bridge gateway verified")
expect(routes.restoreOriginalOrderSync() && gateway == "192.168.1.1" && !store.loadDidOverrideDefaultRoute(), "USB gateway restored and verified")
permitted = false
routes.invalidateAuthorizationCache()
let beforeDenied = writes
let denied = await routes.switchTo(channel: iphoneGood)
expect(!switched(denied) && writes == beforeDenied, "no mutation without authorization")
expect(NetworkDiscovery.receiveMbps(before: 0, after: 6_250_000, elapsed: 5) == 10, "passive receive rate uses elapsed time")
expect(NetworkDiscovery.receiveMbps(before: 25, after: 0, elapsed: 5) == nil, "ignore reset byte counters")
expect(NetworkDiscovery.receiveMbps(before: 0, after: 200_000, elapsed: 3600) == nil, "ignore sleep intervals")
let cancelStart = Date()
let sleeper = Task { await ShellRunner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 6) }
try? await Task.sleep(nanoseconds: 100_000_000)
sleeper.cancel()
let cancelled = await sleeper.value
expect(cancelled.exitCode != 0 && Date().timeIntervalSince(cancelStart) < 3, "cancellation stops child process")

let invalidStats = InterfaceProber.parsePingOutput("round-trip min/avg/max/stddev = 10/20/30/-nan ms")
expect(invalidStats.avgMs == 20 && invalidStats.jitterMs == nil, "NaN jitter preserves valid latency")
for bad in ["nan","inf","-inf","-1","1e300"] {
    let stats = InterfaceProber.parsePingOutput("round-trip min/avg/max/stddev = 1/2/3/\(bad) ms")
    expect(stats.jitterMs == nil && stats.maxMs == 3, "reject invalid jitter \(bad)")
    expect(InterfaceProber.parseCurlSpeed("200 \(bad) 120000 1").bytes == 0, "reject invalid payload \(bad)")
    expect(InterfaceProber.parseCurlTrace("200 \(bad)").ttfbMs == nil, "reject invalid timing \(bad)")
}
let weird: [Double] = [.nan, -.infinity, .infinity, 1e300, -1, 0.42]
expect(ElapsedTime.format(since: now.addingTimeInterval(-65), now: now) == "01:05", "elapsed attempt minutes and seconds")
expect(ElapsedTime.format(since: now.addingTimeInterval(-3661), now: now) == "1:01:01", "elapsed attempt includes hours")
expect(ElapsedTime.format(since: now.addingTimeInterval(10), now: now) == "00:00", "future attempt clamps to zero")
let cleaned = SparklineView(points: weird.map { ChartPoint(timestamp: now, value: $0) }, isLowerBetter: true, end: now).points
expect(cleaned.count == 1 && cleaned.first?.value == 0.42, "plot excludes invalid values without losing fractional jitter")
let dense = (0..<30000).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0)), value: $0 == 777 ? 1000 : 2) }
let dayPlot = SparklineView(points: dense, isLowerBetter: true, period: 86400, end: now.addingTimeInterval(30000))
let compressed = dayPlot.points
expect(compressed.first == dense.first && compressed.last == dense.last &&
    zip(compressed, compressed.dropFirst()).allSatisfy { $0.timestamp < $1.timestamp }, "ordered endpoints without duplicate extrema")
expect(abs(dayPlot.average - (2 + 998.0 / 30000)) < 0.000001, "average uses all valid raw samples")
let recent = ChartPoint(timestamp: now.addingTimeInterval(-120), value: 12)
let latest = ChartPoint(timestamp: now, value: 16)
for (period, divisions) in [(300,5), (900,5), (3600,4), (86400,4)] {
    let first = ChartPoint(timestamp: now.addingTimeInterval(-Double(period)), value: 5)
    let outside = ChartPoint(timestamp: first.timestamp.addingTimeInterval(-1), value: 900)
    let future = ChartPoint(timestamp: now.addingTimeInterval(1), value: 900)
    let plot = SparklineView(points: [latest, recent, outside, future, first], isLowerBetter: false, period: period, end: now)
    let range = plot.window
    expect(plot.points == [first, recent, latest] && plot.average == 11, "inclusive window and clean statistics \(period)")
    expect(range.fraction(first.timestamp) == 0 && range.fraction(now) == 1 &&
        abs(range.fraction(recent.timestamp) - (1 - 120.0 / Double(period))) < 0.000001, "real time scale \(period)")
    expect(range.divisions == divisions && range.label(divisions, L10n(lang: .en)) == "Now", "time grid \(period)")
    expect(plot.startsSegment(2), "large sample gap breaks line \(period)")
}
let sparsePlot = SparklineView(points: [recent, latest], isLowerBetter: false, isSpeedUnit: true, end: now, sampleInterval: 120)
expect(!sparsePlot.startsSegment(1), "normal speed test interval connects points")
let smoothPlot = SparklineView(points: (0..<5).map {
    ChartPoint(timestamp: now.addingTimeInterval(Double($0 - 4)), value: Double($0))
}, isLowerBetter: true, end: now)
let tracePoints = [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 2), CGPoint(x: 2, y: 90), CGPoint(x: 3, y: 4), CGPoint(x: 4, y: 4)]
expect(smoothPlot.tangent(tracePoints, at: 2) == 0 && smoothPlot.tangent(tracePoints, at: 3) == 0 &&
       (0...2).contains(smoothPlot.tangent(tracePoints, at: 1)), "smooth line preserves extrema and flat measurements")
let flat = Array(repeating: latest, count: 2000)
expect(SparklineView(points: flat, isLowerBetter: true, end: now).points.count <= 4, "coincident end timestamps have bounded cost")
expect(compressed.count <= 360 && compressed.contains { $0.value == 1000 }, "24h plot preserves spikes within render budget")
var retry = SpeedTestState()
for delay in [30,60,300] {
    retry.finish(error: .timeout, now: now, manual: false, interval: 300)
    expect(retry.next == now.addingTimeInterval(Double(delay)), "retry/backoff \(delay)s")
}
retry.finish(error: nil, now: now, manual: false, interval: 300)
expect(retry.failures == 0 && retry.error == nil, "successful download resets retry state")
var unknown = slowHome
unknown.speedMbps = nil
unknown.lastSpeedTestAt = nil
expect(decide(unknown, fast, .bestQuality) == nil, "cannot upgrade from unmeasured link")
var expired = wifiRecovered
expired.lastSpeedTestAt = now.addingTimeInterval(-9000)
expired.speedHistory = [ChartPoint(timestamp: now, value: 99)]
expect(decide(iphoneActive, expired) == nil, "stale archive cannot trigger home return")
var freshBackup = iphoneGood
freshBackup.speedMbps = nil
expect(decide(wifiDead, freshBackup, .failoverOnly) == "en5", "emergency accepts fresh HTTPS without speed")
await testPersistence()
await testMonitoring(store)
await testChartAnchorsAndRelativeTime()
testRouteTracer()
if failures > 0 {
    fputs("Total failures: \(failures)\n", stderr)
    exit(1)
}
print("ALL TESTS PASSED!")
}

private func testFullServiceOrder() async {
    let suite = "LinkPulse.ServiceOrder.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    func entry(_ name: String, _ id: String, enabled: Bool = true) -> NetworkServiceEntry {
        .init(index: 1, name: name, hardwarePort: name, device: id, isEnabled: enabled)
    }
    let initial = [entry("Adapter", "en3"), entry("Wi-Fi", "en0"), entry("iPhone USB", "en6"),
                   entry("Inactive VPN", "", enabled: false), entry("VPN", "")]
    var services = initial
    var writes: [[String]] = []
    var pending: [String] = []
    var routeReads = 0
    let route = RouteSwitcher(settingsStore: store, services: { services }, run: { executable, args, _ in
        var text = ""
        if executable == "/usr/sbin/netstat" {
            routeReads += 1
            let current = services.first?.device == "en6" ? "en6" : "en0"
            text = "default 192.0.2.1 UGScg " + (pending.isEmpty ? current : pending.removeFirst())
        } else if args.contains("-ordernetworkservices") && !args.contains("-l") {
            let names = Array(args.dropFirst(3))
            writes.append(names)
            services = names.compactMap { name in services.first(where: { $0.name == name }) }
            if names.first == "iPhone USB" {
                routeReads = 0
                pending = ["en6", "en0", "en0"]
            }
        }
        return CommandResult(exitCode: 0, stdout: text, stderr: "", timedOut: false)
    })
    let phone = makeChannel(iface: "en6", service: "iPhone USB USB", kind: .iphoneUSB, isActive: false)
    let switched = await route.switchTo(channel: phone)
    if case .success = switched {
        expect(writes == [["iPhone USB", "Adapter", "Wi-Fi", "Inactive VPN", "VPN"]] &&
               services[3].isEnabled == false,
               "Use the BSD device's service name while retaining unrelated and disabled services")
    } else {
        expect(false, "A unique interface resolves a localized display name")
    }
    expect(routeReads >= 6 && pending.isEmpty, "A momentary matching USB route does not count as a stable switch")
    let home = makeChannel(iface: "en0", service: "Wi-Fi", kind: .wifi, isActive: false, isHome: true)
    if case .success = await route.switchTo(channel: home) {
        expect(services == initial && store.loadOriginalServiceOrder() == nil,
               "Automatic failback restores the exact order including disconnected services")
    } else {
        expect(false, "Return from USB to the original interface")
    }
    if case .success = await route.switchTo(channel: phone) {
        expect(routeReads >= 6 && pending.isEmpty, "Consecutive USB switches also verify stability")
    } else {
        expect(false, "USB remains selectable after a complete return")
    }
    expect(route.restoreOriginalOrderSync() && services == initial, "Restore the complete original service order")
    services.append(entry("Second address", "en6"))
    let count = writes.count
    let ambiguous = await route.switchTo(channel: phone)
    if case .failed = ambiguous {
        expect(writes.count == count, "Do not change ambiguous service orders")
    } else {
        expect(false, "Two eligible services on one BSD device must not be guessed")
    }
}

private actor SimulatedProber: ChannelProbing {
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult {
        HealthProbeResult(interfaceName: interface,
            ping: PingStats(transmitted: 4, received: 4, packetLossPct: 0, minMs: 10, avgMs: 12, maxMs: 14, jitterMs: 1),
            httpOK: true, ttfbMs: 50)
    }

    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult {
        try? await Task.sleep(nanoseconds: 300_000_000)
        return SpeedProbeResult(interfaceName: interface, speedMbps: 20, bytesDownloaded: 1024)
    }
}

@MainActor
private func testMonitoring(_ store: SettingsStore) async {
    var settings = AppSettings.default
    settings.speedtestIntervalSec = 0
    store.saveSettings(settings)
    var name: String? = "Network A"
    let engine = FailoverEngine(store: store, prober: SimulatedProber()) {
        [DiscoveredInterface(interfaceName: "en0", serviceName: "Wi-Fi", hardwarePort: "Wi-Fi",
            ipAddress: "192.168.1.2", gateway: "192.168.1.1", ssid: name, kind: .wifi, isPrimaryDefaultRoute: true)]
    }
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(!engine.isRunningSpeedtest && engine.activeChannel?.speedMbps == nil, "startup respects Manual")
    await engine.runProbeCycle(forceSpeedtest: true)
    expect(engine.isRunningSpeedtest && !engine.isProbing, "manual speed test runs outside health cycle")
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(engine.isRunningSpeedtest && engine.activeChannel?.history.count == 3, "health cycles continue while downloading")
    let keyA = engine.activeChannel?.historyID
    name = "Network B"
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(engine.activeChannel?.history.count == 1, "SSID change resets history on same device")
    try? await Task.sleep(nanoseconds: 500_000_000)
    expect(engine.activeChannel?.speedMbps == nil && engine.testBytes["ssid:Network A"] == 1024, "late speed result is only billed to original connection")
    await engine.runProbeCycle(forceSpeedtest: true)
    try? await Task.sleep(nanoseconds: 500_000_000)
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(engine.activeChannel?.speedHistory.count == 1 && engine.activeChannel?.speedMbps == 20, "only actual downloads create speed points")
    engine.setSleeping(true)
    let samples = engine.activeChannel?.history.count
    await engine.runProbeCycle(forceSpeedtest: true)
    expect(!engine.isRunningSpeedtest && engine.activeChannel?.history.count == samples, "sleep suspends checks")
    engine.setSleeping(false)
    try? await Task.sleep(nanoseconds: 100_000_000)
    expect(engine.activeChannel?.history.count == (samples ?? 0) + 1, "wake refreshes connections")
    let keyB = engine.activeChannel?.historyID
    expect(keyA != keyB, "different SSIDs on identical subnets have separate archives")
    engine.wifiLinkChanged("en0", ssid: name)
    expect(engine.activeChannel?.speedMbps == 20, "same visible SSID preserves measurements")
    await engine.runProbeCycle(forceSpeedtest: true)
    name = "Network A"
    engine.wifiLinkChanged("en0", ssid: name)
    expect(engine.activeChannel == nil, "old Wi-Fi disappears before debounced discovery")
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(engine.activeChannel?.historyID == keyA && engine.activeChannel?.lastSpeedTestAt == nil &&
           engine.activeChannel?.speedHistory.isEmpty == true, "return to A starts fresh with A archive only")
    name = "Network B"
    await engine.runProbeCycle(forceSpeedtest: false)
    try? await Task.sleep(nanoseconds: 500_000_000)
    expect(engine.activeChannel?.speedMbps == nil && engine.activeChannel?.speedHistory.isEmpty == true &&
           keyB.flatMap { engine.speedStates[$0] }?.lastAttempt == nil, "B to A to B rejects late result from first B session")
    name = nil
    await engine.runProbeCycle(forceSpeedtest: true)
    try? await Task.sleep(nanoseconds: 500_000_000)
    let anonymousKey = engine.activeChannel?.historyID
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(anonymousKey != nil && anonymousKey == engine.activeChannel?.historyID &&
           engine.activeChannel?.speedMbps == 20, "anonymous history remains stable during normal probes")
    engine.wifiLinkChanged("en0", ssid: nil)
    engine.wifiLinkChanged("en0", ssid: nil, active: true)
    expect(engine.activeChannel?.historyID == anonymousKey && engine.activeChannel?.speedMbps == 20,
           "ordinary Wi-Fi events preserve hidden network measurements")
    engine.wifiLinkChanged("en0", ssid: nil, active: false)
    await engine.runProbeCycle(forceSpeedtest: false)
    expect(engine.activeChannel?.historyID != anonymousKey && engine.activeChannel?.speedMbps == nil &&
           engine.activeChannel?.history.count == 1 && engine.activeChannel?.speedHistory.isEmpty == true,
           "hidden SSIDs sharing IP and gateway are isolated after link change")
    if let a = keyA, let b = keyB, let first = anonymousKey, let second = engine.activeChannel?.historyID,
       let probe = engine.activeChannel?.history.last {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = TelemetryStore(directory: dir)
        archive.append([(a, probe.timestamp, probe, nil), (a, probe.timestamp, nil, 21),
                        (first, probe.timestamp, probe, nil), (first, probe.timestamp, nil, 42)])
        let restored = await archive.read(a, since: .distantPast)
        let other = await archive.read(b, since: .distantPast)
        let hidden = await archive.read(second, since: .distantPast)
        expect(restored.probes.count == 1 && restored.speeds.first?.value == 21, "returning SSID can read its own SQLite samples")
        expect(other.probes.isEmpty && other.speeds.isEmpty, "other SSID cannot see A probes or speeds in SQLite")
        expect(hidden.probes.isEmpty && hidden.speeds.isEmpty, "anonymous link cannot inherit prior SQLite samples")
    } else { expect(false, "Wi-Fi session keys available for archive test") }
    engine.setSleeping(true)
    let beforeWake = engine.activeChannel?.historyID
    engine.setSleeping(false)
    try? await Task.sleep(nanoseconds: 100_000_000)
    expect(engine.activeChannel != nil && beforeWake == engine.activeChannel?.historyID, "hidden Wi-Fi history survives sleep without disconnect")
    engine.stop()

    var ecoSettings = AppSettings.default
    ecoSettings.speedtestIntervalSec = 300
    store.saveSettings(ecoSettings)
    let eco = FailoverEngine(store: store, prober: SimulatedProber(), powerMode: { true }) {
        [DiscoveredInterface(interfaceName: "en0", serviceName: "Wi-Fi", hardwarePort: "Wi-Fi",
            ipAddress: "192.168.1.2", gateway: "192.168.1.1", ssid: "Eco test", kind: .wifi, isPrimaryDefaultRoute: true)]
    }
    await eco.runProbeCycle(forceSpeedtest: false)
    expect(eco.isRunningSpeedtest, "low power permits first active connection speed test")
    try? await Task.sleep(nanoseconds: 500_000_000)
    await eco.runProbeCycle(forceSpeedtest: false)
    expect(eco.activeChannel?.speedMbps == 20 && eco.activeChannel?.speedHistory.count == 1 &&
           !eco.isRunningSpeedtest && eco.speedStates[eco.activeChannel!.historyID]?.phase == .power,
           "low power preserves first result and pauses subsequent automatic tests")
    eco.stop()

    store.saveSettings(settings)
    let pair = FailoverEngine(store: store, prober: SimulatedProber()) {
        ["en0", "en5"].map { name in
            DiscoveredInterface(interfaceName: name, serviceName: name, hardwarePort: name,
                ipAddress: "192.168.1.2", gateway: "192.168.1.1", ssid: nil,
                kind: .ethernet, isPrimaryDefaultRoute: name == "en0")
        }
    }
    await pair.runProbeCycle(forceSpeedtest: false)
    if let active = pair.activeChannel { pair.testSpeed(active) }
    try? await Task.sleep(nanoseconds: 550_000_000)
    expect(pair.activeChannel?.speedHistory.count == 1 && pair.channels.last?.speedHistory.isEmpty == true,
           "Test now downloads only on the selected interface")
    pair.stop()
}

private func testPersistence() async {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date()
    let sample = ProbeSample(timestamp: now, avgPingMs: 18, jitterMs: 0.2, packetLossPct: 0,
                             httpOK: true, ttfbMs: 90, speedMbps: nil, score: 75)
    let first = TelemetryStore(directory: dir)
    first.append([("a", now, sample, nil), ("a", now, nil, 25), ("b", now, nil, 10),
                  ("a", now.addingTimeInterval(-90000), nil, 90)])
    let current = await first.read("a", since: .distantPast)
    expect(current.probes.count == 1 && current.speeds.map(\.value) == [25], "history respects identity and 24 hour expiry")
    let restored = TelemetryStore(directory: dir)
    let series = await restored.read("b", since: .distantPast)
    expect(series.speeds.first?.value == 10, "second database connection reads saved speed")
    restored.clear()
    let empty = await restored.read("b", since: .distantPast)
    expect(empty.speeds.isEmpty, "history clears")
    let badDir = dir.appendingPathComponent("bad")
    try? FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
    try? Data(repeating: 255, count: 4096).write(to: badDir.appendingPathComponent("history.sqlite"))
    let broken = TelemetryStore(directory: badDir)
    let fallback = await broken.read("a", since: .distantPast)
    expect(fallback.probes.isEmpty, "corrupt database falls back to live samples")
    let logger = Diagnostics(directory: dir)
    logger.start { _ in }
    logger.log("chart jitter points 3")
    let report = await logger.report()
    expect(report.contains("chart jitter points 3"), "report includes recent diagnostics")
    let log = dir.appendingPathComponent("events-0.log")
    try? Data(repeating: 65, count: 999999).write(to: log)
    logger.log("rotate")
    let rotated = await logger.report(full: true)
    expect(rotated.contains("rotate") && FileManager.default.fileExists(atPath: dir.appendingPathComponent("events-1.log").path),
           "diagnostics rotate at one megabyte")
    logger.clear()
    let cleared = await logger.report(full: true)
    expect(!cleared.contains("rotate") && cleared.count < 512, "clear diagnostics removes rotated files")
    logger.stop()
    expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("session").path), "clean exit removes session marker")
    let ips = """
    {}
    {"pid":123,"procName":"LinkPulse","exception":{"type":"EXC_BREAKPOINT"},"faultingThread":0,"threads":[{"frames":[{"imageIndex":0,"imageOffset":392956,"symbol":"SparklineView.formatVal(_:)"}]}],"path":"/Users/private","ssid":"private","ip":"192.168.0.1"}
    """
    let summary = Diagnostics.summary(Data(ips.utf8), pid: 123)
    expect(summary == "EXC_BREAKPOINT\nLinkPulse + 392956 SparklineView.formatVal(_:)", "report includes only permitted crash details")
    expect(Diagnostics.summary(Data(ips.utf8), pid: 999) == nil, "ignore unrelated crash reports")
}

private func testChartAnchorsAndRelativeTime() async {
    let now = Date()
    let en = L10n(lang: .en)
    let ru = L10n(lang: .ru)
    expect(RelativeTime.formatAgo(since: now.addingTimeInterval(-24), now: now, l10n: en) == "24s ago", "relative ago seconds EN")
    expect(RelativeTime.formatAgo(since: now.addingTimeInterval(-305), now: now, l10n: ru) == "5 мин назад", "relative ago minutes RU")
    expect(RelativeTime.formatAgo(since: now.addingTimeInterval(-4320), now: now, l10n: en) == "1h 12m ago", "relative ago hours+minutes EN")
    expect(RelativeTime.formatAgo(since: now.addingTimeInterval(15), now: now, l10n: en) == "0s ago", "relative ago clamps future to 0s")
    expect(RelativeTime.formatUntil(now.addingTimeInterval(245), now: now, l10n: en) == "in 4m", "relative until minutes EN")
    expect(RelativeTime.formatUntil(now.addingTimeInterval(3600), now: now, l10n: ru) == "через 1 ч", "relative until exact hour RU")

    let legacyJSON = #"{"language":"en","homeWiFiSSID":"","speedtestIntervalSec":120,"speedtestSizeKB":512,"pingIntervalSec":5,"pingPacketCount":4,"pingTargetHost":"1.1.1.1","adaptiveBackupProbing":true,"compactMenuBar":false,"emergencyLossThresholdPct":20,"smartUpgradeScoreDelta":20,"antiFlapCooldownSec":45,"customNamesByKey":{},"manualHomeInterfaces":[]}"#
    let decoded = try? JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
    expect(decoded?.enableRouteDiagnostics == false, "legacy settings decode enableRouteDiagnostics as false")

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = TelemetryStore(directory: dir)
    let oldProbe = ProbeSample(timestamp: now.addingTimeInterval(-600), avgPingMs: 20, jitterMs: 1, packetLossPct: 0, httpOK: true, ttfbMs: 80, speedMbps: nil, score: 85)
    let newProbe = ProbeSample(timestamp: now.addingTimeInterval(-120), avgPingMs: 25, jitterMs: 2, packetLossPct: 0, httpOK: true, ttfbMs: 90, speedMbps: nil, score: 82)
    db.append([
        ("k", oldProbe.timestamp, oldProbe, nil),
        ("k", newProbe.timestamp, newProbe, nil),
        ("k", now.addingTimeInterval(-420), nil, 10.0),
        ("k", now.addingTimeInterval(-60), nil, 20.0),
        ("k", now.addingTimeInterval(-90000), nil, 99.0)
    ])
    let fiveMinHistory = await db.read("k", since: now.addingTimeInterval(-300))
    expect(fiveMinHistory.probes.count == 1 && fiveMinHistory.leadingProbe?.score == 85, "SQLite returns leading probe before 5m window")
    expect(fiveMinHistory.speeds.count == 1 && fiveMinHistory.leadingSpeed?.value == 10.0, "SQLite returns leading speed before 5m window")

    let anchor = ChartPoint(timestamp: now.addingTimeInterval(-360), value: 10.0)
    let inWin = ChartPoint(timestamp: now.addingTimeInterval(-120), value: 22.0)
    let interpolated = SparklineView(
        points: [inWin], isLowerBetter: false, isSpeedUnit: true,
        period: 300, end: now, sampleInterval: 300, leadingAnchor: anchor
    )
    expect(interpolated.points == [inWin] && interpolated.average == 22.0, "leading anchor does not alter in-window points or average")
    expect(interpolated.leadingBoundaryValue.map { abs($0 - 13.0) < 0.001 } == true, "linear boundary interpolation at -5m")

    let staleAnchor = ChartPoint(timestamp: now.addingTimeInterval(-1800), value: 10.0)
    let disconnected = SparklineView(
        points: [inWin], isLowerBetter: false, isSpeedUnit: true,
        period: 300, end: now, sampleInterval: 300, leadingAnchor: staleAnchor
    )
    expect(disconnected.leadingBoundaryValue == nil, "excessively old anchor does not connect across gap")

    let carryPlot = SparklineView(
        points: [], isLowerBetter: false, isSpeedUnit: true,
        period: 300, end: now, sampleInterval: 300,
        carryForwardReference: anchor
    )
    expect(carryPlot.carryForwardReference == anchor, "empty 5m plot accepts fresh carry-forward reference")

    let stalePlot = SparklineView(
        points: [], isLowerBetter: false, isSpeedUnit: true,
        period: 300, end: now, sampleInterval: 300,
        carryForwardReference: nil
    )
    expect(stalePlot.carryForwardReference == nil, "stale 5m plot has nil carry-forward reference")
}

private func testRouteTracer() {
    let ttlReply = RouteTracer.parseTTLProbeOutput("""
    PING 1.1.1.1 (1.1.1.1): 56 data bytes
    92 bytes from 192.168.1.1: Time to live exceeded
    """, targetIP: "1.1.1.1")
    expect(ttlReply == .intermediate(ip: "192.168.1.1"), "parses intermediate TTL exceeded hop")

    let destReply = RouteTracer.parseTTLProbeOutput("""
    64 bytes from 1.1.1.1: icmp_seq=0 ttl=57 time=14.250 ms
    """, targetIP: "1.1.1.1")
    expect(destReply == .destination(ip: "1.1.1.1", rttMs: 14.25), "parses destination echo reply")

    expect(RouteTracer.classifyRole(ttl: 1, ip: "192.168.1.1", gateway: "192.168.1.1", isTarget: false) == .router, "classifies hop 1 as router")
    expect(RouteTracer.classifyRole(ttl: 2, ip: "100.64.12.1", gateway: "192.168.1.1", isTarget: false) == .isp, "classifies CGNAT hop as ISP")
    expect(RouteTracer.classifyRole(ttl: 5, ip: "172.68.1.1", gateway: "192.168.1.1", isTarget: false) == .transit, "classifies hop 5 as transit")

    let rateLimitedHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 10, minMs: 2, avgMs: 3, maxMs: 5, jitterMs: 0.5),
        HopStats(ttl: 2, ip: "100.64.0.1", role: .isp, sent: 10, received: 4, minMs: 8, avgMs: 10, maxMs: 14, jitterMs: 1.0),
        HopStats(ttl: 3, ip: "1.1.1.1", role: .target, sent: 10, received: 10, minMs: 15, avgMs: 16, maxMs: 19, jitterMs: 1.0)
    ]
    let rlResult = RouteTracer.diagnose(hops: rateLimitedHops, targetIP: "1.1.1.1")
    expect(rlResult.diagnosis.bottleneck == .healthy && rlResult.hops[1].rateLimited, "filters intermediate ICMP rate-limit")

    let routerLossHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 7, minMs: 2, avgMs: 12, maxMs: 40, jitterMs: 5),
        HopStats(ttl: 2, ip: "100.64.0.1", role: .isp, sent: 10, received: 7, minMs: 10, avgMs: 18, maxMs: 45, jitterMs: 5),
        HopStats(ttl: 3, ip: "1.1.1.1", role: .target, sent: 10, received: 7, minMs: 18, avgMs: 24, maxMs: 55, jitterMs: 6)
    ]
    let routerDiag = RouteTracer.diagnose(hops: routerLossHops, targetIP: "1.1.1.1")
    expect(routerDiag.diagnosis.bottleneck == .router(hop: 1, ip: "192.168.1.1"), "diagnoses router loss")

    let ispLossHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 10, minMs: 2, avgMs: 3, maxMs: 4, jitterMs: 0.5),
        HopStats(ttl: 2, ip: "100.64.0.1", role: .isp, sent: 10, received: 6, minMs: 12, avgMs: 15, maxMs: 22, jitterMs: 2),
        HopStats(ttl: 3, ip: "1.1.1.1", role: .target, sent: 10, received: 6, minMs: 20, avgMs: 25, maxMs: 35, jitterMs: 3)
    ]
    let ispDiag = RouteTracer.diagnose(hops: ispLossHops, targetIP: "1.1.1.1")
    expect(ispDiag.diagnosis.bottleneck == .isp(hop: 2, ip: "100.64.0.1"), "diagnoses ISP loss")

    let transitLossHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 10, minMs: 2, avgMs: 3, maxMs: 4, jitterMs: 0.5),
        HopStats(ttl: 2, ip: "100.64.0.1", role: .isp, sent: 10, received: 10, minMs: 8, avgMs: 10, maxMs: 12, jitterMs: 1),
        HopStats(ttl: 4, ip: "88.1.2.3", role: .transit, sent: 10, received: 7, minMs: 30, avgMs: 35, maxMs: 50, jitterMs: 4),
        HopStats(ttl: 5, ip: "1.1.1.1", role: .target, sent: 10, received: 7, minMs: 35, avgMs: 42, maxMs: 60, jitterMs: 4)
    ]
    let transitDiag = RouteTracer.diagnose(hops: transitLossHops, targetIP: "1.1.1.1")
    expect(transitDiag.diagnosis.bottleneck == .transit(hop: 4, ip: "88.1.2.3"), "diagnoses transit loss")

    let ispDeadHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 10, minMs: 2, avgMs: 3, maxMs: 4, jitterMs: 0.5),
        HopStats(ttl: 2, ip: nil, role: .isp, sent: 10, received: 0)
    ]
    let deadDiag = RouteTracer.diagnose(hops: ispDeadHops, targetIP: "1.1.1.1")
    expect(deadDiag.diagnosis.bottleneck == .isp(hop: 2, ip: nil), "diagnoses ISP outage after router")

    let spikeHops = [
        HopStats(ttl: 1, ip: "192.168.1.1", role: .router, sent: 10, received: 10, minMs: 2, avgMs: 3, maxMs: 5, jitterMs: 0.5),
        HopStats(ttl: 2, ip: "100.64.0.1", role: .isp, sent: 10, received: 10, minMs: 75, avgMs: 95, maxMs: 140, jitterMs: 12),
        HopStats(ttl: 3, ip: "1.1.1.1", role: .target, sent: 10, received: 10, minMs: 82, avgMs: 105, maxMs: 150, jitterMs: 12)
    ]
    let spikeDiag = RouteTracer.diagnose(hops: spikeHops, targetIP: "1.1.1.1")
    expect(spikeDiag.diagnosis.bottleneck == .isp(hop: 2, ip: "100.64.0.1"), "diagnoses latency jump at ISP")
}
