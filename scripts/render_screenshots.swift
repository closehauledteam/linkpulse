import AppKit
import SwiftUI

@main
struct ScreenshotRenderer {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        guard CommandLine.arguments.count >= 2 else {
            fputs("Usage: render_screenshots <output_dir>\n", stderr)
            exit(1)
        }
        let outDir = CommandLine.arguments[1]
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let now = Date()
        let scoreValues = [88, 90, 91, 89, 85, 78, 65, 52, 58, 72, 84, 89, 92, 93, 91, 90, 92, 94, 93, 95, 94, 92, 93, 94]
        let pingValues: [Double] = [18, 17, 16, 19, 24, 38, 62, 85, 71, 42, 22, 18, 16, 15, 17, 18, 16, 15, 16, 15, 16, 17, 16, 16]

        let demoInterval = 900 / (scoreValues.count - 1)
        let wifiHistory: [ProbeSample] = scoreValues.indices.map { idx in
            ProbeSample(
                timestamp: now.addingTimeInterval(TimeInterval((idx - scoreValues.count + 1) * demoInterval)),
                avgPingMs: pingValues[idx],
                jitterMs: 2.4,
                packetLossPct: 0.0,
                httpOK: true,
                ttfbMs: 85,
                speedMbps: 48.2,
                score: scoreValues[idx]
            )
        }

        var wifiChannel = NetworkChannel(
            interfaceName: "en0",
            serviceName: "Wi-Fi",
            ipAddress: "192.168.1.42",
            gateway: "192.168.1.1",
            ssid: "Home",
            kind: .wifi,
            customName: nil,
            isActive: true,
            isHomeWiFi: true,
            status: .healthy,
            score: 94,
            avgPingMs: 16,
            jitterMs: 2.1,
            packetLossPct: 0,
            httpOK: true,
            ttfbMs: 82,
            speedMbps: 48.2,
            lastSpeedTestAt: now,
            lastProbeAt: now,
            history: wifiHistory
        )

        let iphoneChannel = NetworkChannel(
            interfaceName: "en5",
            serviceName: "iPhone USB",
            ipAddress: "172.20.10.4",
            gateway: "172.20.10.1",
            ssid: nil,
            kind: .iphoneUSB,
            customName: nil,
            isActive: false,
            isHomeWiFi: false,
            status: .healthy,
            score: 83,
            avgPingMs: 42,
            jitterMs: 6.0,
            packetLossPct: 0,
            httpOK: true,
            ttfbMs: 140,
            speedMbps: 11.4,
            lastSpeedTestAt: now,
            lastProbeAt: now,
            history: []
        )

        let androidChannel = NetworkChannel(
            interfaceName: "feth0",
            serviceName: nil,
            ipAddress: "192.168.42.129",
            gateway: "192.168.42.1",
            ssid: nil,
            kind: .androidUSB,
            customName: "Android USB",
            isActive: false,
            isHomeWiFi: false,
            status: .healthy,
            score: 74,
            avgPingMs: 54,
            jitterMs: 8.5,
            packetLossPct: 0,
            httpOK: true,
            ttfbMs: 175,
            speedMbps: 6.8,
            lastSpeedTestAt: now,
            lastProbeAt: now,
            history: []
        )

        let demoEvents = [
            SwitchEvent(
                timestamp: now.addingTimeInterval(-180),
                fromName: "iPhone USB",
                toName: "Home Wi-Fi",
                reason: "Home Wi-Fi recovered"
            ),
            SwitchEvent(
                timestamp: now.addingTimeInterval(-2400),
                fromName: "Home Wi-Fi",
                toName: "iPhone USB",
                reason: "Connection lost"
            )
        ]

        var demoSettings = AppSettings(
            language: .en,
            homeWiFiSSID: "Home",
            speedtestIntervalSec: 30,
            speedtestSizeKB: 512,
            pingIntervalSec: demoInterval,
            pingPacketCount: 4,
            pingTargetHost: "1.1.1.1",
            adaptiveBackupProbing: true,
            compactMenuBar: false,
            emergencyLossThresholdPct: 20.0,
            smartUpgradeScoreDelta: 20,
            antiFlapCooldownSec: 45.0,
            customNamesByKey: [:],
            manualHomeInterfaces: []
        )

        demoSettings.backups = [.device("usb:iphone"), .wifi(.init(enabled: true, deviceName: "Home-5G"))]
        wifiChannel.uploadMbps = 12.5
        wifiChannel.lastUploadTestAt = now
        wifiChannel.speedHistory = [ChartPoint(timestamp: now, value: 48.2)]
        let engine = FailoverEngine(demoChannels: [wifiChannel], settings: demoSettings, demoWiFiVisible: true)
        renderTab(.dashboard, engine: engine, to: "\(outDir)/dashboard.png")
        var settingsPreview = demoSettings
        settingsPreview.pingIntervalSec = AppSettings.default.pingIntervalSec
        let settingsHeight: CGFloat = 778
        renderTab(.settings, engine: FailoverEngine(demoChannels: [wifiChannel], settings: settingsPreview, demoWiFiVisible: true),
                  to: "\(outDir)/settings.png", height: settingsHeight)
        renderTab(.guide, engine: engine, to: "\(outDir)/guide.png")
        var localized = demoSettings
        localized.language = .ru
        let ruEngine = FailoverEngine(demoChannels: [wifiChannel], settings: localized, demoWiFiVisible: true)
        let warning = FailoverEngine(demoChannels: [wifiChannel], settings: localized, demoWiFiVisible: false)
        let usb = FailoverEngine(demoChannels: [wifiChannel, iphoneChannel], settings: localized, demoWiFiVisible: true)
        renderTab(.dashboard, engine: ruEngine, to: "\(outDir)/dashboard-ru.png", light: true)
        settingsPreview.language = .ru
        renderTab(.settings, engine: FailoverEngine(demoChannels: [wifiChannel], settings: settingsPreview, demoWiFiVisible: true),
                  to: "\(outDir)/settings-ru.png", light: true, height: settingsHeight)
        renderTab(.dashboard, engine: warning, to: "\(outDir)/warning-ru.png")
        renderTab(.dashboard, engine: usb, to: "\(outDir)/usb-ru.png")
        renderTab(.settings, engine: warning, to: "\(outDir)/warning-settings-ru.png")
        renderTab(.history, engine: usb, to: "\(outDir)/history-ru.png", light: true)
        if CommandLine.arguments.contains("--stress") {
            let sample = wifiHistory.map { ChartPoint(timestamp: $0.timestamp, value: Double($0.score)) }
            let previews = VStack(spacing: 16) {
                ForEach([300, 900, 3600, 86400], id: \.self) { period in
                    SparklineView(points: sample, isLowerBetter: false, unitSuffix: "",
                                  fixedBounds: (0, 100), period: period, end: now, sampleInterval: Double(demoInterval))
                }
            }.padding(20).frame(width: 392, height: 568).background(Color(NSColor.windowBackgroundColor))
            render(previews, size: NSSize(width: 392, height: 568), to: "\(outDir)/chart-periods.png")
            var ru = demoSettings
            ru.language = .ru
            let alternate = FailoverEngine(demoChannels: [wifiChannel, iphoneChannel, androidChannel],
                                            demoEvents: demoEvents, settings: ru)
            let plot = NSHostingView(rootView: ChannelPlot(engine: engine, ch: wifiChannel, metric: .constant(.speed)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = plot
            for i in 0..<1000 {
                autoreleasepool {
                    let jitter = [Double.nan, .infinity, -.infinity, 1e300, 0.25][i % 5]
                    wifiChannel.history.append(ProbeSample(timestamp: Date(), avgPingMs: 12, jitterMs: jitter,
                        packetLossPct: 0, httpOK: true, ttfbMs: 100, speedMbps: nil, score: 80))
                    wifiChannel.history = Array(wifiChannel.history.suffix(100))
                    plot.rootView = ChannelPlot(engine: i % 4 < 2 ? engine : alternate, ch: wifiChannel,
                        metric: .constant(i % 2 == 0 ? .speed : .jitter))
                    plot.layoutSubtreeIfNeeded()
                    window.display()
                    if i % 100 == 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                }
            }
            window.close()
            print("Rendered 1000 alternating Speed/Jitter states")
        }
        print("Rendered screenshots to \(outDir)")
    }

    @MainActor
    static func renderTab(_ tab: PopoverTab, engine: FailoverEngine, to path: String, light: Bool = false,
                          height: CGFloat? = nil) {
        var size = PopoverView.panelSize
        if let height { size.height = height }
        let root = ZStack {
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .fill(light ? Color(red: 0.92, green: 0.93, blue: 0.95) : Color(red: 0.115, green: 0.125, blue: 0.145))
            // Show the whole settings scroll view at its actual width in documentation.
            if tab == .settings, height != nil {
                SettingsView(engine: engine, onBack: {})
            } else {
                PopoverView(engine: engine, initialTab: tab, onQuitAndRestore: {})
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay(
            RoundedRectangle(cornerRadius: 21, style: .continuous)
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
        .preferredColorScheme(light ? .light : .dark)
        .environment(\.controlActiveState, .key)
        .environment(\.displayScale, 2)

        render(root, size: size, to: path, light: light)
    }

    @MainActor
    static func render<V: View>(_ root: V, size: NSSize, to path: String, light: Bool = false) {
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: light ? .aqua : .darkAqua)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = hosting
        window.display()

        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        hosting.layoutSubtreeIfNeeded()

        let pixelW = Int(size.width * 2)
        let pixelH = Int(size.height * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            fputs("Failed to create bitmap rep for \(path)\n", stderr)
            return
        }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        guard let png = rep.representation(using: .png, properties: [:]) else {
            fputs("Failed to encode PNG for \(path)\n", stderr)
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("Saved \(path)")
        } catch {
            fputs("Write failed for \(path): \(error)\n", stderr)
        }
        window.close()
    }
}
