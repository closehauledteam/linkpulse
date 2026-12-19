import AppKit
import SwiftUI
import Combine

final class FloatingPopoverPanel: NSPanel {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private struct StatusDotCacheKey: Hashable {
        let colorKey: Int
        let frameIndex: Int?
    }

    private var statusItem: NSStatusItem?
    private var panel: FloatingPopoverPanel?
    private var engine: FailoverEngine!
    private var cancellables = Set<AnyCancellable>()
    private var pulseTimer: Timer?
    private var pulseFrameIndex: Int = 0
    private let pulseFrameCount: Int = 12
    private var statusDotCache: [StatusDotCacheKey: NSImage] = [:]
    private lazy var warningImage = statusSymbol("exclamationmark.triangle.fill", color: .systemOrange)
    private lazy var offlineImage = statusSymbol("exclamationmark.circle.fill", color: .systemRed)
    private var globalMouseMonitor: Any?
    private var localKeyMonitor: Any?

    private let panelSize = PopoverView.panelSize

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        self.engine = FailoverEngine()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.imagePosition = .imageLeft
            button.image = cachedStatusDotImage(color: .systemGray, colorKey: -1, frameIndex: nil)
            button.title = " LinkPulse"
        }
        self.statusItem = item

        let onboarding = !UserDefaults.standard.bool(forKey: "linkpulse.setupShown")
        let hostingController = NSHostingController(
            rootView: PopoverView(
                engine: engine,
                initialTab: onboarding ? .settings : .dashboard,
                onQuitAndRestore: { [weak self] in
                    self?.quitAndRestore()
                }
            )
        )
        hostingController.view.frame = NSRect(origin: .zero, size: panelSize)

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 21
        visualEffect.layer?.cornerCurve = .continuous
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 1
        visualEffect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor

        hostingController.view.autoresizingMask = [.width, .height]
        visualEffect.addSubview(hostingController.view)

        let p = FloatingPopoverPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = visualEffect
        p.onEscape = { [weak self] in
            self?.closePanel()
        }
        self.panel = p

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
        bindStatusItem()
        engine.start()
        if onboarding {
            UserDefaults.standard.set(true, forKey: "linkpulse.setupShown")
            DispatchQueue.main.async { [weak self] in self?.openPanel() }
        }
    }

    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPanel()
        return true
    }

    @MainActor @objc private func sleeping(_ note: Notification) { engine.setSleeping(true) }
    @MainActor @objc private func waking(_ note: Notification) { engine.setSleeping(false) }

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        removeEventMonitors()
        pulseTimer?.invalidate()
        pulseTimer = nil
        engine?.shutdownAndRestore()
    }

    @MainActor
    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let panel = panel else { return }
        if panel.isVisible {
            closePanel()
        } else {
            openPanel()
        }
    }

    @MainActor
    private func openPanel() {
        guard let panel = panel, let button = statusItem?.button else { return }
        positionPanel(panel, relativeTo: button)
        panel.makeKeyAndOrderFront(nil)
        engine?.panelVisible = true
        NSApp.activate(ignoringOtherApps: true)
        installEventMonitors()
    }

    @MainActor
    private func closePanel() {
        removeEventMonitors()
        panel?.orderOut(nil)
        engine?.panelVisible = false
    }

    private func positionPanel(_ panel: FloatingPopoverPanel, relativeTo button: NSStatusBarButton) {
        let buttonWindow = button.window
        let screen = buttonWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = screen else { return }

        let buttonFrame = buttonWindow?.frame ?? NSRect(x: screen.frame.midX, y: screen.frame.maxY - 28, width: 80, height: 24)
        let topBarHeight = max(34.0, screen.frame.maxY - screen.visibleFrame.maxY)
        let topY = min(buttonFrame.minY, screen.frame.maxY - topBarHeight) - 6.0

        var originX = buttonFrame.midX - panelSize.width / 2.0
        let minX = screen.frame.minX + 8.0
        let maxX = screen.frame.maxX - panelSize.width - 8.0
        originX = min(max(originX, minX), max(minX, maxX))

        let originY = max(screen.frame.minY + 8.0, topY - panelSize.height)
        panel.setFrame(NSRect(x: originX, y: originY, width: panelSize.width, height: panelSize.height), display: true)
    }

    @MainActor
    private func installEventMonitors() {
        removeEventMonitors()
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let panel = self.panel, panel.isVisible, panel.attachedSheet == nil else { return }
                let mouseLoc = NSEvent.mouseLocation
                if let btnWin = self.statusItem?.button?.window, btnWin.frame.contains(mouseLoc) {
                    return
                }
                if !panel.frame.contains(mouseLoc) {
                    self.closePanel()
                }
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 && self?.panel?.attachedSheet == nil {
                Task { @MainActor [weak self] in
                    self?.closePanel()
                }
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let m = globalMouseMonitor {
            NSEvent.removeMonitor(m)
            globalMouseMonitor = nil
        }
        if let k = localKeyMonitor {
            NSEvent.removeMonitor(k)
            localKeyMonitor = nil
        }
    }

    @MainActor
    private func quitAndRestore() {
        closePanel()
        pulseTimer?.invalidate()
        pulseTimer = nil
        NSApp.terminate(nil)
    }

    @MainActor
    private func bindStatusItem() {
        // A failed join, lost permission, or a stale probe can affect readiness
        // without changing the speed. Read the updated values after publication.
        engine.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateStatusItemTitle()
                self?.updateStatusItemImage()
            }
            .store(in: &cancellables)

        engine.$isRunningSpeedtest
            .receive(on: RunLoop.main)
            .sink { [weak self] running in
                self?.updatePulseAnimation(active: running)
            }
            .store(in: &cancellables)
    }

    @MainActor
    private func updatePulseAnimation(active: Bool) {
        if active {
            if pulseTimer == nil {
                pulseFrameIndex = 0
                pulseTimer = Timer.scheduledTimer(withTimeInterval: ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.3 : 0.12, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        self.pulseFrameIndex = (self.pulseFrameIndex + 1) % self.pulseFrameCount
                        self.updateStatusItemImage()
                    }
                }
            }
        } else {
            pulseTimer?.invalidate()
            pulseTimer = nil
            pulseFrameIndex = 0
            updateStatusItemImage()
        }
    }

    private func statusSymbol(_ name: String, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
            .applying(.init(paletteColors: [color]))
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        symbol?.isTemplate = false
        return symbol
    }

    @MainActor
    private var menuState: MenuBarState {
        MenuBarState(active: engine.activeChannel, mode: engine.mode, settings: engine.settings,
                     missingBackup: engine.backupUnavailable, switching: engine.isSwitching)
    }

    @MainActor
    private func updateStatusItemImage() {
        guard let button = statusItem?.button else { return }
        // Keep the warning shape visible throughout a speed test, including
        // when colour alone would be hard to distinguish in the menu bar.
        switch menuState.indicator {
        case .offline: button.image = offlineImage
        case .backupMissing: button.image = warningImage
        case .normal, .idle:
            let active = engine.activeChannel
            let frame = engine.isRunningSpeedtest ? pulseFrameIndex : nil
            let color = active.map { HealthColor.nsColor(score: $0.score, status: $0.status) } ?? .systemGray
            button.image = cachedStatusDotImage(color: color, colorKey: active?.score ?? -1, frameIndex: frame)
        }
    }

    @MainActor
    private func updateStatusItemTitle() {
        guard let button = statusItem?.button else { return }
        let state = menuState
        let l = engine.l10n
        var lines = [state.connection]
        if let active = engine.activeChannel {
            let speeds = [active.freshSpeed(at: Date(), settings: engine.settings).map { String(format: "↓ %.1f ", $0) + l.unitMbps },
                          active.freshUpload(at: Date(), settings: engine.settings).map { String(format: "↑ %.1f ", $0) + l.unitMbps }]
            let detail = speeds.compactMap { $0 }.joined(separator: "   ")
            if !detail.isEmpty { lines.append(detail) }
            if state.indicator == .offline { lines.append(l.t("No internet access", "Нет интернета")) }
        }
        if engine.settings.routingPolicy == .preferHome {
            lines.append(l.t("Backup", "Резерв") + " · " + engine.backupLabel)
            lines.append(engine.backupStatusText)
            if let detail = engine.backupDetail { lines.append(detail) }
        }
        let text = state.title.isEmpty ? "" : " " + state.title
        if button.attributedTitle.string != text {
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
            button.attributedTitle = NSAttributedString(string: text, attributes: [.font: font])
        }
        button.toolTip = lines.joined(separator: "\n")
        button.setAccessibilityLabel("LinkPulse. " + lines.joined(separator: ". "))
    }

    private func cachedStatusDotImage(color: NSColor, colorKey: Int, frameIndex: Int?) -> NSImage {
        let key = StatusDotCacheKey(colorKey: colorKey, frameIndex: frameIndex)
        if let existing = statusDotCache[key] {
            return existing
        }
        if statusDotCache.count > 128 {
            statusDotCache.removeAll(keepingCapacity: true)
        }
        let phase: CGFloat? = frameIndex.map { CGFloat($0) / CGFloat(pulseFrameCount) }
        let image = makeStatusDotImage(color: color, pulsePhase: phase)
        statusDotCache[key] = image
        return image
    }

    private func makeStatusDotImage(color: NSColor, pulsePhase: CGFloat?) -> NSImage {
        let size = NSSize(width: 13, height: 13)
        let img = NSImage(size: size, flipped: false) { _ in
            let center = NSPoint(x: 6.5, y: 6.5)

            if let phase = pulsePhase {
                let minR: CGFloat = 3.2
                let maxR: CGFloat = 6.0
                let r = minR + (maxR - minR) * phase
                let alpha = (1.0 - phase) * 0.78
                color.withAlphaComponent(alpha).setStroke()
                let ring = NSBezierPath(ovalIn: NSRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
                ring.lineWidth = 1.4
                ring.stroke()
            } else {
                color.withAlphaComponent(0.24).setFill()
                NSBezierPath(ovalIn: NSRect(x: 1.5, y: 1.5, width: 10, height: 10)).fill()
            }

            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: 3.0, y: 3.0, width: 7, height: 7)).fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
