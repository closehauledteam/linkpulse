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
        case .jitter: return l.t("Jitter", "Джиттер")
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
            if engine.settings.routingPolicy == .preferHome {
                selectedBackupStatus(l)
            } else {
                readiness(l)
            }
            if let prompt = engine.backupPrompt, engine.mode == .auto, !engine.isSwitching {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(prompt)
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(9)
                .background(Color.orange.opacity(0.13))
                .cornerRadius(8)
            }
            if let confirmed = engine.previousCrash {
                IncidentBanner(engine: engine, confirmed: confirmed, l: l)
            }

            if !engine.isAuthorized && engine.settings.backupMode != .wifi &&
                backupChannels.contains(where: { $0.isSwitchable && (engine.settings.routingPolicy != .preferHome ||
                    engine.settings.matchesBackupDevice($0)) }) {
                authorizationBanner(l)
            }

            if let err = engine.lastError, err != engine.backupPrompt {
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

    private func selectedBackupStatus(_ l: L10n) -> some View {
        let unavailable = engine.backupUnavailable
        let color: Color = unavailable ? .orange : .accentColor
        let name = engine.backupLabel
        let status = engine.backupStatusText
        let detail = engine.backupDetail
        return HStack(alignment: .center, spacing: 9) {
            Image(systemName: unavailable ? "exclamationmark.triangle.fill" : "shield")
                .font(.system(size: 16, weight: .medium))
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(l.t("Backup", "Резерв") + " · " + name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(name)
                Text(status)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(unavailable ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail, !detail.isEmpty, detail != status, detail != engine.backupPrompt {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                        .help(detail)
                }
                if engine.mode == .locked, let until = engine.lockUntil {
                    Text(l.t("Locked until ", "Закреплено до ") + Self.timeFormatter.string(from: until))
                        .font(.system(size: 10.5))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(l.t("Check", "Проверить")) { engine.checkBackups() }
                .disabled(engine.isSwitching || engine.isProbing)
                .controlSize(.small)
                .fixedSize()
        }
        .padding(9)
        .background(color.opacity(unavailable ? 0.14 : 0.07))
        .cornerRadius(9)
    }

    private func readiness(_ l: L10n) -> some View {
        let now = Date()
        let ttl = Double(engine.settings.pingIntervalSec * engine.lastBackupMultiplier + 8)
        let ready = backupChannels.filter {
            $0.isSwitchable && $0.httpOK && $0.status == .healthy &&
            engine.settings.links[$0.policyKey]?.allowAutomatic != false &&
            now.timeIntervalSince($0.lastProbeAt ?? .distantPast) <= ttl
        }
        let state: (String, Color) = {
            if engine.isSwitching { return (l.t("Switching…", "Переключение…"), .blue) }
            if engine.mode == .locked {
                return (l.t("Current network locked", "Сеть закреплена") + (engine.lockUntil.map { " · " + Self.timeFormatter.string(from: $0) } ?? ""), .blue)
            }
            if engine.mode != .auto { return (l.t("Monitoring only", "Только мониторинг"), .secondary) }
            if engine.backupPrompt != nil { return (l.t("No available backup", "Резерв недоступен"), .orange) }
            guard let active = engine.activeChannel else { return (l.t("No active route", "Нет подключения"), .orange) }
            if active.status == .offline && !engine.channels.contains(where: { $0.httpOK }) {
                return (l.t("Offline", "Нет интернета"), .red)
            }
            if engine.lastError != nil { return (l.t("Check switching", "Проверьте переключение"), .orange) }
            if !active.httpOK { return (l.t("Checking connection", "Проверяю соединение"), .orange) }
            if active.kind == .iphoneUSB || active.kind == .androidUSB {
                return (l.t("Using USB", "Интернет через USB"), .blue)
            }
            if engine.canReturnHome {
                return (l.t("Using backup Wi-Fi", "Работает запасной Wi-Fi"), .blue)
            }
            if engine.isAuthorized && ready.contains(where: { $0.kind == .iphoneUSB || $0.kind == .androidUSB }) {
                return (l.t("USB backup ready", "Резерв по USB готов"), .green)
            }
            if engine.isAuthorized && !ready.isEmpty {
                return (l.t("Backup ready", "Резерв готов"), .green)
            }
            if engine.settings.wirelessReady {
                // A saved name alone does not establish current reachability.
                return (l.t("Backup Wi-Fi configured", "Запасной Wi-Fi настроен"), .blue)
            }
            if engine.settings.wireless.enabled && engine.settings.routingPolicy == .preferHome {
                return (l.t("Set up backup", "Выберите запасную сеть"), .orange)
            }
            if backupChannels.contains(where: { $0.isSwitchable && $0.httpOK && $0.status == .degraded }) {
                return (l.t("Limited backup", "Слабый резервный канал"), .orange)
            }
            return (l.t("No ready backup", "Нет готового резерва"), .secondary)
        }()
        return HStack {
            Label(state.0, systemImage: "shield").foregroundColor(state.1)
            Spacer()
            Button(l.t("Check connection", "Проверить связь")) { engine.checkBackups() }
                .disabled(engine.isProbing || engine.isSwitching)
                .controlSize(.small)
        }.font(.system(size: 11, weight: .medium))
    }

    // MARK: - Header

    private func headerBar(_ l: L10n) -> some View {
        VStack(spacing: 9) {
            HStack(spacing: 6) {
                PulsingStatusDot(
                    color: HealthColor.swiftUIColor(score: engine.activeChannel?.score ?? 0,
                                                    status: engine.activeChannel?.status ?? .probing),
                    isProbing: engine.isProbing,
                    size: 8
                )
                Text("LinkPulse").font(.system(size: 14, weight: .bold))
                Spacer(minLength: 0)
                Button(action: { engine.runSpeedtestNow() }) {
                    Label(l.t("Test speed", "Замер"), systemImage: "bolt.fill")
                        .foregroundColor(engine.isRunningSpeedtest ? .yellow : .primary)
                }
                .disabled(engine.isRunningSpeedtest || engine.isSwitching)
                .help(l.tooltipSpeedtest)
                if engine.settings.enableRouteDiagnostics {
                    Button(action: { tab = .routeTrace }) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                    }.help(l.routeDiagToggle)
                }
                Button(action: { tab = .guide }) {
                    Image(systemName: "questionmark.circle")
                }.help(l.tooltipGuide)
                Button(action: { tab = .settings }) {
                    Label(l.settingsTitle, systemImage: "gearshape")
                }.help(l.tooltipSettings)
            }
            .font(.system(size: 11, weight: .medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .lineLimit(1)

            HStack(spacing: 2) {
                modeButton(.auto, l.t("Auto", "Авто"), "arrow.triangle.2.circlepath", l.tooltipAuto)
                modeButton(.locked, l.t("Lock network", "Закрепить"), "lock.fill", l.tooltipLock)
                    .contextMenu {
                        ForEach([15, 30, 60, 120], id: \.self) { minutes in
                            Button("\(minutes) " + l.t("min", "мин")) { engine.setMode(.locked, minutes: minutes) }
                        }
                    }
                modeButton(.paused, l.t("Pause", "Пауза"), "pause.fill", l.tooltipPause)
            }
            .padding(2)
            .background(Color.primary.opacity(0.08))
            .cornerRadius(7)
        }
    }

    private func modeButton(_ mode: FailoverMode, _ title: String, _ icon: String, _ tooltip: String) -> some View {
        let selected = engine.mode == mode
        return Button(action: { engine.setMode(mode) }) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
            .foregroundColor(selected ? .white : .primary)
            .frame(maxWidth: .infinity, minHeight: 24)
            .background(selected ? Color.accentColor : Color.clear)
            .cornerRadius(5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(tooltip)
    }

    // MARK: - Auth Banner

    private func authorizationBanner(_ l: L10n) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 16))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(l.t("USB and Ethernet switching", "Переключение на USB и Ethernet"))
                    .font(.system(size: 11.5, weight: .semibold))
                Text(l.t("Review system permissions in Settings. Wi-Fi switching works without them.",
                         "Проверьте разрешения в настройках. Для перехода между сетями Wi-Fi они не нужны."))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button(l.settingsTitle) { tab = .settings }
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
                    .help(l.t("Show score details", "Показать оценку связи"))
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
                    title: l.t("Download", "Приём"),
                    value: formatSpeed(ch.speedMbps, unit: l.unitMbps),
                    icon: "arrow.down"
                )
                .help(ch.lastSpeedTestAt?.formatted() ?? l.t("No download result", "Приём ещё не измерен"))
                metricBox(
                    title: l.t("Upload", "Отдача"),
                    value: formatSpeed(ch.uploadMbps, unit: l.unitMbps),
                    icon: "arrow.up"
                )
                .help(ch.lastUploadTestAt?.formatted() ?? l.t("No upload result", "Отдача ещё не измерена"))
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

    @ViewBuilder private func backupChannelsSection(_ l: L10n) -> some View {
        if engine.settings.routingPolicy == .preferHome {
            selectedChannels(l)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(l.backupChannelsHeader(backupChannels.count))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.secondary)
                    if engine.lastBackupMultiplier > 1 && !backupChannels.isEmpty {
                        Text(l.ecoMultiplierBadge(engine.lastBackupMultiplier))
                            .font(.system(size: 9, weight: .medium))
                            .help(l.ecoMultiplierTooltip)
                    }
                    Spacer()
                    if engine.isProbing || engine.isRunningSpeedtest {
                        Text(engine.isRunningSpeedtest ? l.speedTestRunning : l.probingRunning)
                            .font(.system(size: 10.5)).foregroundColor(.secondary)
                    }
                }
                ForEach(backupChannels) { ch in backupChannelRow(ch, l: l) }
                if backupChannels.isEmpty && engine.backupPrompt == nil { noBackupHint(l) }
            }
        }
    }

    private func selectedChannels(_ l: L10n) -> some View {
        let mode = engine.settings.backupMode
        let devices = backupChannels.filter { mode != .wifi && engine.settings.matchesBackupDevice($0) }
        let manual = backupChannels.filter { ch in
            !(mode == .device && ch.kind == .wifi) &&
                !devices.contains(where: { $0.interfaceName == ch.interfaceName })
        }
        return VStack(alignment: .leading, spacing: 6) {
            if mode == .automatic && engine.settings.wirelessReady {
                Text(l.t("Priority · Phone via USB → Backup Wi-Fi",
                         "Приоритет · Телефон по USB → Запасной Wi-Fi"))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
            }
            ForEach(devices) { ch in backupChannelRow(ch, l: l) }
            if mode != .device && (engine.canReturnHome || mode == .automatic && engine.settings.wirelessReady) {
                wirelessRow(l)
            }
            if !manual.isEmpty {
                DisclosureGroup(l.t("Manual connections", "Подключить вручную")) {
                    ForEach(manual) { ch in backupChannelRow(ch, l: l) }
                }
                .font(.system(size: 11.5, weight: .medium))
                .padding(.vertical, 4)
            }
        }
    }

    private func wirelessRow(_ l: L10n) -> some View {
        let name = engine.settings.wireless.deviceName
        return HStack(spacing: 8) {
            Image(systemName: engine.settings.wireless.usesSavedWiFi ? "wifi" : "iphone")
                .font(.system(size: 16)).foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(name.isEmpty ? l.t("Wireless backup", "Запасной Wi-Fi") : name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Text(engine.wirelessStatus.isEmpty
                    ? (engine.settings.wirelessReady
                        ? (engine.settings.wireless.usesSavedWiFi ? l.t("By Wi-Fi name", "По имени сети") : "Instant Hotspot")
                        : l.t("Choose a backup in Settings", "Выберите сеть в настройках"))
                    : engine.wirelessStatus)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if engine.canReturnHome {
                Button(l.t("Try main Wi-Fi", "К основной сети")) { engine.returnHomeNow() }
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
                Text(l.t("Add a backup connection", "Настройка резерва"))
                    .font(.system(size: 11.5, weight: .semibold))
                Text(l.t("Choose another Wi-Fi network or connect a phone by USB.",
                         "Выберите другую сеть Wi-Fi или подключите телефон по USB."))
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
            Text(l.t("Tests today", "Замеры сегодня") + String(format: " · %.1f MiB", engine.testBytes.values.reduce(0.0) { $0 + Double($1) } / 1048576))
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
