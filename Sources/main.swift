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
    private var statusLayout = StatusItemLayout()
    private var statusMonitor: Timer?
    private var overflowPanel: NSPanel?
    private var overflowButton: NSButton?
    private var lastStatusEdge: CGFloat?
    private var lastScreenFrame: NSRect?
    private var lastApp: pid_t?
    private let menuFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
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

        // Start small so that the initial placement also works on a crowded bar.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = "LinkPulse"
        if let button = item.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.imagePosition = .imageOnly
            button.image = cachedStatusDotImage(color: .systemGray, colorKey: -1, frameIndex: nil)
            button.title = ""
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
        statusMonitor = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkStatusLayout() }
        }
        statusMonitor?.tolerance = 0.2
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
        statusMonitor?.invalidate()
        overflowPanel?.orderOut(nil)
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
        guard let panel else { return }
        positionPanel(panel)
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

    @MainActor
    private func positionPanel(_ panel: FloatingPopoverPanel) {
        let buttonWindow = overflowPanel?.isVisible == true ? overflowPanel :
            (statusLayout.style == .overflow ? nil : statusItem?.button?.window)
        let screen = buttonWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = screen else { return }

        let fallback = NSRect(x: screen.visibleFrame.maxX - 40, y: screen.visibleFrame.maxY, width: 32, height: 24)
        let buttonFrame = buttonWindow.map { $0.frame.intersects(screen.frame) ? $0.frame : fallback } ?? fallback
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
        if overflowPanel?.isVisible == true { overflowButton?.image = button.image }
    }

    // NSStatusItem.isVisible alone stays true when macOS runs out of space.
    // Inspect only our own button and the screen's usable area around the camera.
    @MainActor
    private func checkStatusLayout() {
        guard let item = statusItem, let button = item.button,
              let screen = button.window?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let frame = button.window?.frame ?? .zero
        let right = screen.auxiliaryTopRightArea
        let limit = right?.minX ?? screen.frame.minX
        let app = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let visible = item.isVisible && button.window?.isVisible == true &&
            button.window?.occlusionState.contains(.visible) == true &&
            frame.intersects(screen.frame) && frame.minX >= limit - 1
        let changed = lastScreenFrame != screen.frame || app != lastApp ||
            (visible && abs(frame.maxX - (lastStatusEdge ?? frame.maxX)) > 12)
        lastApp = app
        lastScreenFrame = screen.frame
        if visible { lastStatusEdge = frame.maxX }
        let title = menuState.title
        let width = title.isEmpty ? 0 : ceil((title as NSString).size(withAttributes: [.font: menuFont]).width) + 40
        let previous = statusLayout.style
        statusLayout.update(visible: visible, titleWidth: width,
                            available: max(0, frame.maxX - limit - 4),
                            now: ProcessInfo.processInfo.systemUptime, layoutChanged: changed)
        if previous != statusLayout.style {
            updateStatusItemTitle()
            updateStatusItemImage()
        }
        // Respect an intentionally hidden system menu bar and full-screen spaces.
        let show = statusLayout.style == .overflow && engine.settings.showOverflowButton &&
            item.isVisible && screen.visibleFrame.maxY < screen.frame.maxY - 1
        if show {
            showOverflowButton(on: screen, matching: button)
        } else if overflowPanel?.isVisible == true {
            overflowPanel?.orderOut(nil)
        }
    }

    @MainActor
    private func showOverflowButton(on screen: NSScreen, matching native: NSStatusBarButton) {
        let rect = NSRect(x: screen.visibleFrame.maxX - 36, y: screen.visibleFrame.maxY - 36,
                          width: 30, height: 30)
        if overflowPanel == nil {
            let badge = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            badge.isReleasedWhenClosed = false
            badge.level = .floating
            badge.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
            badge.hidesOnDeactivate = false
            badge.backgroundColor = .clear
            badge.isOpaque = false
            badge.hasShadow = true
            let button = NSButton(frame: NSRect(origin: .zero, size: rect.size))
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.title = ""
            button.wantsLayer = true
            button.layer?.cornerRadius = rect.width / 2
            button.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            button.target = self
            button.action = #selector(togglePopover(_:))
            badge.contentView = button
            overflowPanel = badge
            overflowButton = button
        }
        overflowButton?.image = native.image
        overflowButton?.toolTip = native.toolTip
        overflowButton?.setAccessibilityLabel("LinkPulse. " + (native.toolTip ?? ""))
        if overflowPanel?.frame != rect { overflowPanel?.setFrame(rect, display: true) }
        if overflowPanel?.isVisible != true { overflowPanel?.orderFrontRegardless() }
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
        let text = statusLayout.style == .title && !state.title.isEmpty ? " " + state.title : ""
        if button.attributedTitle.string != text {
            button.imagePosition = text.isEmpty ? .imageOnly : .imageLeft
            button.attributedTitle = NSAttributedString(string: text, attributes: [.font: menuFont])
            statusItem?.length = text.isEmpty ? NSStatusItem.squareLength : NSStatusItem.variableLength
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
