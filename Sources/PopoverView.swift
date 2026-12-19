import SwiftUI

public enum PopoverTab {
    case dashboard
    case guide
    case settings
    case routeTrace
}

enum ChartMetric: String, CaseIterable, Identifiable {
    case score
    case ping
    case speed
    case loss
    case jitter
    var id: String { rawValue }

    func title(_ l: L10n) -> String {
        switch self {
        case .score: return l.chartScore
        case .ping: return l.chartPing
        case .speed: return "↓ " + l.chartSpeed
        case .loss: return l.metricLoss
        case .jitter: return l.t("Jitter", "Джитер")
        }
    }
}

private struct PulsingStatusDot: View {
    let color: Color
    let isProbing: Bool
    let size: CGFloat

    @State private var animateRing = false

    var body: some View {
        ZStack {
            if isProbing {
                Circle()
                    .stroke(color.opacity(animateRing ? 0.0 : 0.75), lineWidth: 1.5)
                    .frame(width: size, height: size)
                    .scaleEffect(animateRing ? 2.15 : 1.0)
                    .animation(
                        .easeOut(duration: 1.05).repeatForever(autoreverses: false),
                        value: animateRing
                    )
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.2, height: size * 2.2)
        .onAppear {
            animateRing = isProbing
        }
        .onChange(of: isProbing) { probing in
            animateRing = probing
        }
    }
}

public struct PopoverView: View {
    @ObservedObject public var engine: FailoverEngine
    public let onQuitAndRestore: () -> Void

    @State private var tab: PopoverTab
    @State private var chartMetric: ChartMetric = .score
    @State private var scoreDetails = false
    @State private var renamingInterface: String?
    @State private var renameDraft: String = ""

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public init(engine: FailoverEngine, initialTab: PopoverTab = .dashboard, onQuitAndRestore: @escaping () -> Void) {
        self.engine = engine
        self._tab = State(initialValue: initialTab)
        self.onQuitAndRestore = onQuitAndRestore
    }

    public var body: some View {
        let l = engine.l10n
        Group {
            switch tab {
            case .dashboard:
                dashboardView(l)
            case .guide:
                SetupGuideView(l10n: l, onBack: { tab = .dashboard })
            case .settings:
                SettingsView(engine: engine, onBack: { tab = .dashboard })
            case .routeTrace:
                RouteTraceView(engine: engine, onBack: { tab = .dashboard })
            }
        }
        .frame(width: 404, height: 610)
        .onChange(of: engine.settings.enableRouteDiagnostics) { enabled in
            if !enabled && tab == .routeTrace {
                tab = .dashboard
            }
        }
    }

    private var backupChannels: [NetworkChannel] {
        guard let active = engine.activeChannel else { return engine.channels }
        return engine.channels.filter { $0.interfaceName != active.interfaceName }
    }

    private func dashboardView(_ l: L10n) -> some View {
        VStack(spacing: 10) {
            headerBar(l)
            readiness(l)
            if let confirmed = engine.previousCrash {
                IncidentBanner(engine: engine, confirmed: confirmed, l: l)
            }

            if !engine.isAuthorized && backupChannels.contains(where: { $0.isSwitchable }) {
                authorizationBanner(l)
            }

            if let err = engine.lastError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(err)
                        .font(.system(size: 11))
                        .lineLimit(2)
                        .help(err)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.14))
                .cornerRadius(8)
            }

            ScrollView {
                VStack(spacing: 10) {
                    if let active = engine.activeChannel {
                        heroCard(active, l: l)
                    } else {
                        emptyStateCard(l)
                    }

                    backupChannelsSection(l)

                    if !engine.events.isEmpty {
                        eventsSection(l)
                    }
                }
            }

            footerBar(l)
        }
        .padding(14)
    }

    private func readiness(_ l: L10n) -> some View {
        let now = Date()
        let ttl = Double(engine.settings.pingIntervalSec * engine.lastBackupMultiplier + 8)
        let ready = backupChannels.filter {
            $0.isSwitchable && $0.httpOK && $0.status == .healthy &&
            engine.settings.links[$0.policyKey]?.allowAutomatic != false &&
            now.timeIntervalSince($0.lastProbeAt ?? .distantPast) <= ttl
        }.count
        let state: (String, Color) = {
            if engine.isSwitching { return (l.t("Switching…", "Перемикання…"), .blue) }
            if engine.mode == .locked {
                return (l.t("Locked", "Зафіксовано") + (engine.lockUntil.map { " · " + Self.timeFormatter.string(from: $0) } ?? ""), .blue)
            }
            if engine.mode != .auto { return (l.t("Monitoring only", "Лише моніторинг"), .secondary) }
            if engine.settings.wireless.enabled && (!engine.isAuthorized || ready == 0) {
                if engine.canReturnHome { return (l.t("Using iPhone", "Через iPhone"), .blue) }
                if engine.settings.wireless.deviceID.isEmpty || engine.settings.homeWiFiSSID.isEmpty {
                    return (l.t("Set up Instant Hotspot", "Налаштуйте Instant Hotspot"), .orange)
                }
                return (l.t("Instant Hotspot", "Instant Hotspot"), .blue)
            }
            if !engine.isAuthorized { return (l.t("Monitoring only", "Лише моніторинг"), .secondary) }
            guard let active = engine.activeChannel else { return (l.t("No active route", "Немає маршруту"), .orange) }
            if active.status == .offline && !engine.channels.contains(where: { $0.httpOK }) {
                return (l.t("Offline", "Немає з’єднання"), .red)
            }
            if engine.lastError != nil { return (l.t("Switching needs attention", "Перевірте перемикання"), .orange) }
            if !active.httpOK { return (l.t("Checking connection", "Перевірка з’єднання"), .orange) }
            if ready == 0 && backupChannels.contains(where: { $0.isSwitchable && $0.httpOK && $0.status == .degraded }) {
                return (l.t("Limited backup", "Слабкий резерв"), .orange)
            }
            if ready == 0 { return (l.t("No ready backup", "Немає готового резерву"), .orange) }
            return (l.t("Protected · \(ready) ready", "Захищено · резервів \(ready)"), .green)
        }()
        return HStack {
            Label(state.0, systemImage: "shield").foregroundColor(state.1)
            Spacer()
            Button(l.t("Check now", "Перевірити")) { engine.checkBackups() }
                .disabled(engine.isProbing || engine.isSwitching)
                .controlSize(.mini)
        }.font(.system(size: 11, weight: .medium))
    }

    // MARK: - Header

    private func headerBar(_ l: L10n) -> some View {
        ZStack {
            // Centered 3-mode pill
            HStack(spacing: 2) {
                modeIconButton(
                    targetMode: .auto,
                    icon: "arrow.triangle.2.circlepath",
                    tooltip: l.tooltipAuto
                )
                modeIconButton(
                    targetMode: .locked,
                    icon: "lock.fill",
                    tooltip: l.tooltipLock
                )
                .contextMenu {
                    ForEach([15, 30, 60, 120], id: \.self) { minutes in
                        Button("\(minutes) " + l.t("min", "хв")) { engine.setMode(.locked, minutes: minutes) }
                    }
                }
                modeIconButton(
                    targetMode: .paused,
                    icon: "pause.fill",
                    tooltip: l.tooltipPause
                )
            }
            .padding(2)
            .background(Color.primary.opacity(0.08))
            .cornerRadius(7)

            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    let activeScore = engine.activeChannel?.score ?? 0
                    let activeStatus = engine.activeChannel?.status ?? .probing
                    PulsingStatusDot(
                        color: HealthColor.swiftUIColor(score: activeScore, status: activeStatus),
                        isProbing: engine.isProbing,
                        size: 8
                    )
                    Text("LinkPulse")
                        .font(.system(size: 14, weight: .bold))
                }

                Spacer()

                HStack(spacing: engine.settings.enableRouteDiagnostics ? 4 : 6) {
                    Button(action: { engine.runSpeedtestNow() }) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(engine.isRunningSpeedtest ? .yellow : .primary)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(engine.isRunningSpeedtest || engine.isSwitching)
                    .help(l.tooltipSpeedtest)

                    if engine.settings.enableRouteDiagnostics {
                        Button(action: { tab = .routeTrace }) {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(l.routeDiagToggle)
                    }

                    Button(action: { tab = .guide }) {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l.tooltipGuide)

                    Button(action: { tab = .settings }) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(l.tooltipSettings)
                }
            }
        }
    }

    private func modeIconButton(targetMode: FailoverMode, icon: String, tooltip: String) -> some View {
        let isSelected = (engine.mode == targetMode)
        return Button(action: { engine.setMode(targetMode) }) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                .foregroundColor(isSelected ? .white : .secondary)
                .frame(width: 28, height: 22)
                .background(isSelected ? Color.accentColor : Color.clear)
                .cornerRadius(5)
        }
        .buttonStyle(.plain)
        .help(tooltip)
    }

    // MARK: - Auth Banner

    private func authorizationBanner(_ l: L10n) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 16))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(l.t("USB and Ethernet switching", "Перемикання USB та Ethernet"))
                    .font(.system(size: 11.5, weight: .semibold))
                Text(l.t("Grant permission to change network priority. Instant Hotspot does not require it.",
                         "Дозвольте змінювати пріоритет мереж. Для Instant Hotspot цей дозвіл не потрібен."))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(l.authAllow) {
                Task { await engine.authorizeSystemSwitching() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(9)
        .background(Color.accentColor.opacity(0.12))
        .cornerRadius(10)
    }

    // MARK: - Hero Active Card

    private func heroCard(_ ch: NetworkChannel, l: L10n) -> some View {
        let color = HealthColor.swiftUIColor(score: ch.score, status: ch.status)
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(color.opacity(0.18))
                        .frame(width: 34, height: 34)
                    Image(systemName: ch.kind.systemImage)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(color)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(ch.displayName)
                            .font(.system(size: 14, weight: .bold))
                            .lineLimit(1)

                        Text(l.activeBadge)
                            .font(.system(size: 8.5, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.2))
                            .foregroundColor(.accentColor)
                            .cornerRadius(4)

                        if engine.mode == .locked {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 10))
                                .foregroundColor(.orange)
                        }
                    }

                    Text("\(ch.interfaceName) • \(ch.ipAddress) • \(l.statusLabel(ch.status))")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    if ch.kind == .wifi {
                        Button(action: { engine.toggleHomeWiFi(interfaceName: ch.interfaceName) }) {
                            Image(systemName: "house.fill")
                                .font(.system(size: 11))
                                .foregroundColor(ch.isHomeWiFi ? .blue : .secondary.opacity(0.45))
                        }
                        .buttonStyle(.plain)
                        .help(l.homeWiFiTooltip)
                    }

                    Button(action: { toggleRename(for: ch) }) {
                        Image(systemName: "pencil")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(l.renameTooltip)

                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(ch.score)")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                            .foregroundColor(color)
                        Text(ch.confidence(at: Date(), settings: engine.settings).label(l))
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { scoreDetails.toggle() }
                    .help(l.t("Show score details", "Показати складові оцінки"))
                }
            }

            if scoreDetails { ScoreDetails(ch: ch, settings: engine.settings, l: l) }
            if renamingInterface == ch.interfaceName {
                renameBar(interfaceName: ch.interfaceName, l: l)
            }

            // Continuous gradient Health Score bar
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(HealthColor.barGradient(score: ch.score, status: ch.status))
                        .frame(width: max(4, geo.size.width * CGFloat(ch.score) / 100.0))
                }
            }
            .frame(height: 4.5)

            HStack(spacing: 5) {
                metricBox(
                    title: l.t("Download", "Вхідна"),
                    value: formatSpeed(ch.speedMbps, unit: l.unitMbps),
                    icon: "arrow.down"
                )
                .help(ch.lastSpeedTestAt?.formatted() ?? l.t("No download result", "Немає даних про вхідну швидкість"))
                metricBox(
                    title: l.t("Upload", "Вихідна"),
                    value: formatSpeed(ch.uploadMbps, unit: l.unitMbps),
                    icon: "arrow.up"
                )
                .help(ch.lastUploadTestAt?.formatted() ?? l.t("No upload result", "Немає даних про вихідну швидкість"))
                metricBox(
                    title: l.metricPing,
                    value: ch.avgPingMs.map { "\(Metric.rounded($0)) \(l.unitMs)" } ?? "—",
                    icon: "timer"
                )
                metricBox(
                    title: l.metricLoss,
                    value: ch.icmpUnavailable ? "—" : "\(Metric.rounded(ch.packetLossPct))%",
                    icon: "exclamationmark.triangle"
                )
            }

            ChannelPlot(engine: engine, ch: ch, metric: $chartMetric)
                .id(ch.historyID + String(engine.historyRevision))
        }
        .padding(12)
        .background(Color.primary.opacity(0.06))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(color.opacity(0.35), lineWidth: 1)
        )
        .cornerRadius(12)
    }

    private func metricBox(title: String, value: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5))
                    .foregroundColor(.secondary)
                Text(title)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(8)
    }

    // MARK: - Backup Channels

    private func backupChannelsSection(_ l: L10n) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(engine.settings.wireless.enabled ? l.t("Backups", "Резерв") : l.backupChannelsHeader(backupChannels.count))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.secondary)

                if engine.lastBackupMultiplier > 1 && !backupChannels.isEmpty {
                    Text(l.ecoMultiplierBadge(engine.lastBackupMultiplier))
                        .font(.system(size: 9, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08))
                        .foregroundColor(.secondary)
                        .cornerRadius(4)
                        .help(l.ecoMultiplierTooltip)
                }

                Spacer()
                if engine.isProbing || engine.isRunningSpeedtest {
                    Text(engine.isRunningSpeedtest ? l.speedTestRunning : l.probingRunning)
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
            }

            ForEach(backupChannels) { ch in
                backupChannelRow(ch, l: l)
            }
            if engine.settings.wireless.enabled || engine.canReturnHome {
                wirelessRow(l)
            } else if backupChannels.isEmpty {
                noBackupHint(l)
            }
        }
    }

    private func wirelessRow(_ l: L10n) -> some View {
        let name = engine.settings.wireless.deviceName
        return HStack(spacing: 8) {
            Image(systemName: "iphone")
                .font(.system(size: 16)).foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(name.isEmpty ? "Instant Hotspot" : name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(engine.wirelessStatus.isEmpty
                    ? l.t("Choose your iPhone in Settings", "Виберіть iPhone в налаштуваннях")
                    : engine.wirelessStatus)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if engine.canReturnHome {
                Button(l.t("Try home Wi-Fi", "Перевірити Wi-Fi")) { engine.returnHomeNow() }
                    .disabled(engine.mode == .locked || engine.isSwitching)
            } else {
                Button(l.settingsTitle) { tab = .settings }
            }
        }
        .controlSize(.small)
        .padding(9)
        .background(Color.accentColor.opacity(0.09))
        .cornerRadius(9)
    }

    private func backupChannelRow(_ ch: NetworkChannel, l: L10n) -> some View {
        let color = HealthColor.swiftUIColor(score: ch.score, status: ch.status)
        let probingThis = engine.probingInterfaces.contains(ch.interfaceName)

        return VStack(spacing: 6) {
            HStack(spacing: 7) {
                PulsingStatusDot(color: color, isProbing: probingThis, size: 7)

                Image(systemName: ch.kind.systemImage)
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(ch.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)

                        Text("\(ch.score)")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(color.opacity(0.18))
                            .foregroundColor(color)
                            .cornerRadius(4)
                        if let date = ch.lastProbeAt {
                            Text(Self.timeFormatter.string(from: date)).font(.system(size: 10)).foregroundColor(.secondary)
                        }
                    }

                    Text("↓ " + formatSpeed(ch.speedMbps, unit: l.unitMbps) + "   ↑ " + formatSpeed(ch.uploadMbps, unit: l.unitMbps))
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("\(ch.avgPingMs.map { "\(Metric.rounded($0)) \(l.unitMs)" } ?? "—")  •  \(ch.icmpUnavailable ? "ICMP —" : l.lossSummary(Metric.rounded(ch.packetLossPct)))")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }

                Spacer()

                if ch.kind == .wifi {
                    Button(action: { engine.toggleHomeWiFi(interfaceName: ch.interfaceName) }) {
                        Image(systemName: "house.fill")
                            .font(.system(size: 11))
                            .foregroundColor(ch.isHomeWiFi ? .blue : .secondary.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .help(l.homeWiFiTooltip)
                }

                Button(action: { toggleRename(for: ch) }) {
                    Image(systemName: "pencil")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(l.renameTooltip)

                if ch.isSwitchable {
                    Button(l.selectButton) {
                        engine.switchManually(to: ch.interfaceName)
                    }
                    .disabled(engine.mode == .locked || engine.isSwitching || !engine.isAuthorized)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            if renamingInterface == ch.interfaceName {
                renameBar(interfaceName: ch.interfaceName, l: l)
            }
        }
        .padding(9)
        .background(Color.primary.opacity(0.045))
        .cornerRadius(9)
    }

    private func toggleRename(for ch: NetworkChannel) {
        if renamingInterface == ch.interfaceName {
            renamingInterface = nil
        } else {
            renameDraft = ch.customName ?? ch.displayName
            renamingInterface = ch.interfaceName
        }
    }

    private func renameBar(interfaceName: String, l: L10n) -> some View {
        HStack(spacing: 6) {
            TextField(l.renamePlaceholder, text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            Button(l.okButton) {
                engine.renameChannel(interfaceName: interfaceName, newName: renameDraft)
                renamingInterface = nil
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            Button(action: { renamingInterface = nil }) {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
        }
    }

    private func noBackupHint(_ l: L10n) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .font(.system(size: 15))
                .foregroundColor(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(l.t("Add a backup connection", "Додати резервне з’єднання"))
                    .font(.system(size: 11.5, weight: .semibold))
                Text(l.t("Choose an iPhone for Instant Hotspot or connect it via USB.",
                         "Виберіть iPhone для Instant Hotspot або під’єднайте його через USB."))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(l.settingsTitle) {
                tab = .settings
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
        .padding(10)
        .background(Color.blue.opacity(0.1))
        .cornerRadius(10)
    }

    // MARK: - Events

    private func eventsSection(_ l: L10n) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(l.recentSwitches)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)

            ForEach(engine.events.prefix(4)) { ev in
                HStack(spacing: 6) {
                    Text(Self.timeFormatter.string(from: ev.timestamp))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text("\(ev.fromName) → \(ev.toName)")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    Text(ev.reason)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.035))
        .cornerRadius(8)
    }

    private func emptyStateCard(_ l: L10n) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "wifi")
                .font(.system(size: 24))
                .foregroundColor(.secondary)
            Text(l.searchingInterfaces)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(12)
    }

    // MARK: - Footer

    private func footerBar(_ l: L10n) -> some View {
        HStack {
            Text(l.t("Tests today", "Тести сьогодні") + String(format: " · %.1f MiB", engine.testBytes.values.reduce(0.0) { $0 + Double($1) } / 1048576))
            Spacer()
            Button(action: onQuitAndRestore) {
                Label(l.quitAndRestore, systemImage: "power")
            }.buttonStyle(.plain)
        }.font(.system(size: 10.5)).foregroundColor(.secondary)
    }

    // MARK: - Helpers

    private func formatSpeed(_ speedMbps: Double?, unit: String) -> String {
        guard let speed = speedMbps else { return "—" }
        if speed < 1.0 {
            return String(format: "%.2f %@", speed, unit)
        }
        return String(format: "%.1f %@", speed, unit)
    }
}
