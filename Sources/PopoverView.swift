import SwiftUI

public enum PopoverTab {
    case dashboard
    case history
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
            case .history:
                historyView(l)
            case .guide:
                SetupGuideView(l10n: l, onBack: { tab = .dashboard })
            case .settings:
                SettingsView(engine: engine, onBack: { tab = .dashboard })
            case .routeTrace:
                RouteTraceView(engine: engine, onBack: { tab = .dashboard })
            }
        }
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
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

    static let panelSize = NSSize(width: 416, height: 596)

    private func dashboardView(_ l: L10n) -> some View {
        VStack(spacing: 10) {
            headerBar(l)
            ScrollView(showsIndicators: false) {
                VStack(spacing: 11) {
                    if let active = engine.activeChannel {
                        heroCard(active, l: l)
                    } else {
                        emptyStateCard(l)
                    }
                    ConnectionSection {
                        automaticControl(l)
                        Divider()
                        if engine.settings.routingPolicy == .preferHome {
                            selectedBackupStatus(l)
                        } else {
                            readiness(l)
                        }
                    }
                    if let confirmed = engine.previousCrash {
                        IncidentBanner(engine: engine, confirmed: confirmed, l: l)
                    }
                    if let error = engine.lastError,
                       error != engine.backupDetail && error != engine.backupPrompt {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 1)
            }
            HStack(spacing: 6) {
                Button { tab = .history } label: {
                    Label(l.t("Charts and history", "Графики и история"), systemImage: "chart.xyaxis.line")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.accentColor)
                }.buttonStyle(.plain)
                Spacer(minLength: 4)
                Text(number(engine.testBytes.values.reduce(0.0) { $0 + Double($1) } / 1048576, l, speed: true) + " "
                     + l.t("MiB today", "МиБ за день"))
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .help(l.t("Traffic used by speed tests", "Трафик на замеры скорости"))
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
        }
        .padding(14)
    }

    private func headerBar(_ l: L10n) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            Text("LinkPulse").font(.system(size: 17, weight: .semibold))
            Spacer()
            Menu {
                if engine.mode != .locked {
                    Menu(l.t("Lock connection", "Закрепить подключение")) {
                        ForEach([15, 30, 60, 120], id: \.self) { minutes in
                            Button("\(minutes) " + l.t("min", "мин")) { engine.setMode(.locked, minutes: minutes) }
                        }
                        Button(l.t("Until unlocked", "До отмены")) { engine.setMode(.locked) }
                    }
                } else {
                    Button(l.t("Unlock", "Снять блокировку")) { engine.unlockConnection() }
                }
                Button(l.t("Test all connections", "Измерить скорость всех подключений")) { engine.runSpeedtestNow() }
                    .disabled(engine.isRunningSpeedtest || engine.isSwitching)
                if engine.settings.enableRouteDiagnostics {
                    Button(l.routeDiagToggle) { tab = .routeTrace }
                }
                Button(l.tooltipGuide) { tab = .guide }
                Divider()
                Button(l.quitAndRestore, action: onQuitAndRestore)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 18))
                    .frame(width: 26, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(l.t("More actions", "Другие действия"))
            Button { tab = .settings } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.065), in: Circle())
            }
            .accessibilityLabel(l.settingsTitle)
            .help(l.settingsTitle)
            .buttonStyle(.plain)
            .keyboardShortcut(",", modifiers: .command)
        }
        .frame(height: 34)
        .padding(.horizontal, 3)
    }

    private func triggerText(_ l: L10n) -> String {
        if engine.mode == .locked {
            if let date = engine.lockUntil {
                return l.t("Locked until ", "Сеть закреплена до ") + Self.timeFormatter.string(from: date)
            }
            return l.t("Current connection locked", "Текущая сеть закреплена")
        }
        guard engine.mode == .auto else { return l.t("Monitoring only", "Только наблюдение") }
        if engine.canReturnHome {
            return l.t("Recheck ", "Проверка ") + engine.settings.homeWiFiSSID +
                l.t(" every ", " каждые ") + "\(engine.settings.wireless.retryMinutes)" + l.t(" min", " мин")
        }
        if let active = engine.activeChannel, active.kind == .wifi, !active.isHomeWiFi,
           !engine.settings.homeWiFiSSID.isEmpty && engine.settings.routingPolicy == .preferHome {
            return l.t("Monitoring only. Primary Wi-Fi is ", "Только наблюдение. Основная сеть — ") + engine.settings.homeWiFiSSID
        }
        let limits = engine.settings.limits
        guard engine.settings.thresholdPolicy,
              engine.settings.links["ssid:" + engine.settings.homeWiFiSSID]?.automaticTests != false else {
            return l.t("When the connection fails", "При потере связи или высоких потерях пакетов")
        }
        var conditions = [String]()
        if limits.down > 0 { conditions.append(l.t("Download", "Приём") + " < " + number(limits.down, l)) }
        if limits.up > 0 { conditions.append(l.t("upload", "отдача") + " < " + number(limits.up, l)) }
        return conditions.joined(separator: l.t(" or ", " или ")) + " " + l.unitMbps
    }

    private func automaticControl(_ l: L10n) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l.t("Automatic switching", "Автопереключение"))
                    .font(.system(size: 14, weight: .semibold))
                Text(triggerText(l))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle(l.t("Automatic switching", "Автопереключение"), isOn: Binding(
                get: { engine.mode == .auto },
                set: { engine.setAutomaticSwitching($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.regular)
            .labelsHidden()
            .disabled(engine.isSwitching)
            .help(l.t("Turn off to monitor without switching networks", "Выключи, чтобы следить за связью без смены сети"))
        }
        .padding(.vertical, 3)
    }

    private func backupLine(_ symbol: String, _ name: String, _ state: String, _ color: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: name)
                .lineLimit(1).truncationMode(.middle).help(name)
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 4)
            Circle().fill(color).frame(width: 7, height: 7)
            Text(state).foregroundColor(.secondary).fixedSize()
        }
        .frame(minHeight: 21)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func backupWiFiLine(_ l: L10n) -> some View {
        let config = engine.settings.wireless
        let connected = engine.activeChannel?.kind == .wifi &&
            (engine.activeChannel?.ssid == config.deviceName || engine.canReturnHome)
        let state: (String, Color) = {
            if engine.isSwitching { return (l.t("Switching…", "Переключение…"), .blue) }
            if connected {
                return engine.activeChannel?.httpOK == true ?
                    (l.t("In use", "Используется"), .green) : (l.t("Offline", "Нет интернета"), .red)
            }
            if !engine.settings.wirelessReady { return (l.t("Not set", "Не выбрана"), .secondary) }
            if engine.backupUnavailable { return (l.t("Unavailable", "Недоступна"), .orange) }
            if !config.usesSavedWiFi {
                let found = engine.hotspot.devices.contains { $0.id == config.deviceID }
                return found ? (l.t("Nearby", "Рядом"), .blue) : (l.t("Not found", "Не найден"), .secondary)
            }
            switch engine.wifiCheck {
            case .pending: return (l.t("Checking…", "Поиск…"), .secondary)
            case .visible: return (l.t("In range", "В зоне доступа"), .blue)
            case .failed: return (l.t("Unavailable", "Недоступна"), .secondary)
            }
        }()
        backupLine(config.usesSavedWiFi ? "wifi" : "iphone",
                   config.deviceName.isEmpty ? "Wi-Fi" : config.deviceName, state.0, state.1)
            .help(l.t("Internet access is checked when joining", "Доступ в интернет проверяется при подключении"))
    }

    @ViewBuilder private func backupDeviceLine(_ l: L10n) -> some View {
        let ready = engine.readyBackupDevice
        let available = ready ?? engine.channels.first(where: engine.settings.matchesBackupDevice)
        let automatic = engine.settings.backupMode == .automatic
        let label = available?.connectionName ?? (automatic ? l.t("Phone via USB", "Телефон по USB") : engine.backupLabel)
        let state: (String, Color) = {
            if let ready { return (ready.isActive ? l.t("In use", "Используется") : l.t("Ready", "Готов"), .green) }
            if available == nil { return (l.t("Disconnected", automatic ? "Не подключён" : "Не подключено"), .secondary) }
            if !engine.isAuthorized { return (l.t("Needs access", "Нужен доступ"), .orange) }
            if available?.httpOK == false { return (l.t("Offline", "Нет интернета"), .orange) }
            return (l.t("Not ready", "Не готово"), .secondary)
        }()
        backupLine(available?.kind.systemImage ?? "cable.connector", label, state.0, state.1)
    }

    private func selectedBackupStatus(_ l: L10n) -> some View {
        let unavailable = engine.backupUnavailable
        let multiple = engine.settings.backupMode == .automatic && engine.settings.wirelessReady
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(multiple ? l.t("USB first, then Wi-Fi", "Сначала USB, затем Wi-Fi") : l.t("Backup", "Резерв"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                if engine.canReturnHome {
                    Button(l.t("Return to ", "Вернуться к ") + engine.settings.homeWiFiSSID) { engine.returnHomeNow() }
                        .disabled(engine.mode == .locked || engine.isSwitching)
                        .lineLimit(1)
                } else {
                    Button { engine.checkBackups() } label: {
                        Label(l.t("Check", "Проверить"), systemImage: "arrow.clockwise")
                    }.buttonStyle(.plain).foregroundColor(.accentColor).disabled(engine.isSwitching)
                }
            }
            if engine.settings.backupMode != .wifi { backupDeviceLine(l) }
            if engine.settings.backupMode == .wifi || multiple { backupWiFiLine(l) }
            if unavailable {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14)).foregroundColor(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l.t("Backup unavailable", "Резерв недоступен"))
                            .font(.system(size: 12, weight: .semibold))
                        if let detail = engine.backupDetail {
                            Text(detail).fixedSize(horizontal: false, vertical: true)
                        }
                        if let hint = engine.backupPrompt, engine.mode == .auto, hint != engine.backupDetail {
                            Text(hint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .font(.system(size: 11.5))
                    Spacer(minLength: 0)
                    Button { tab = .settings } label: {
                        Image(systemName: "chevron.right").frame(width: 18, height: 24)
                    }.buttonStyle(.plain).help(l.settingsTitle).accessibilityLabel(l.settingsTitle)
                }
                .padding(9)
                .background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
    }

    private func number(_ value: Double, _ l: L10n, speed: Bool = false) -> String {
        let locale = Locale(identifier: l.lang == .ru ? "ru_RU" : "en_US")
        return value.formatted(.number.locale(locale).grouping(.never).precision(.fractionLength(speed ? 1...1 : 0...3)))
    }

    private func rate(_ value: Double?, down: Bool, l: L10n) -> some View {
        let color: Color = down ? .blue : .teal
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: down ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundColor(color)
                Text(down ? l.t("Download", "Приём") : l.t("Upload", "Отдача"))
                    .font(.system(size: 12, weight: .medium)).foregroundColor(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value.map { number($0, l, speed: true) } ?? "—")
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text(l.unitMbps).font(.system(size: 11)).foregroundColor(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.65)
        }
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heroCard(_ ch: NetworkChannel, l: L10n) -> some View {
        let now = Date()
        let healthy = ch.httpOK && ch.status == .healthy
        let color: Color = healthy ? .green : (ch.status == .offline ? .red : .orange)
        let name = ch.connectionName
        let network = ch.isHomeWiFi ? l.t("Primary network", "Основная сеть") :
            ((engine.canReturnHome || engine.settings.matchesBackupDevice(ch) ||
              (engine.settings.wirelessReady && ch.ssid == engine.settings.wireless.deviceName)) ?
             l.t("Backup connection", "Резервный канал") : l.t("Current connection", "Текущее подключение"))
        return ConnectionSection {
            HStack(spacing: 10) {
                Image(systemName: ch.kind.systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 38, height: 38)
                    .background(Color.accentColor.opacity(0.11), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: name).font(.system(size: 18, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(name)
                    Text(network).font(.system(size: 11.5)).foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                HStack(spacing: 5) {
                    Circle().fill(color).frame(width: 7, height: 7)
                    Text(healthy ? l.t("Online", "В сети") : l.statusLabel(ch.status))
                        .font(.system(size: 11.5, weight: .medium))
                }.padding(.horizontal, 9).padding(.vertical, 5)
                    .background(color.opacity(0.11), in: Capsule())
            }
            Divider()
            HStack(spacing: 15) {
                rate(ch.freshSpeed(at: now, settings: engine.settings), down: true, l: l)
                    .help(ch.lastSpeedTestAt?.formatted() ?? l.t("No download result", "Приём ещё не измерен"))
                Divider().frame(height: 38)
                rate(ch.freshUpload(at: now, settings: engine.settings), down: false, l: l)
                    .help(ch.lastUploadTestAt?.formatted() ?? l.t("No upload result", "Отдача ещё не измерена"))
            }.padding(.horizontal, 4)
            Button { chartMetric = .score; tab = .history } label: {
                VStack(spacing: 5) {
                    QualityTrace(samples: ch.history, now: now, interval: engine.settings.pingIntervalSec)
                        .frame(height: 63)
                    HStack {
                        Text(l.t("Quality · 15 min", "Качество связи · 15 мин"))
                        Spacer()
                        Text("\(ch.score) / 100").monospacedDigit()
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }.font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(l.t("View charts", "Открыть графики"))
            Divider()
            HStack(spacing: 6) {
                Text(l.metricPing).foregroundColor(.secondary)
                Text(ch.avgPingMs.map { "\(Metric.rounded($0)) " + l.unitMs } ?? "—").monospacedDigit()
                Text("·").foregroundColor(.secondary)
                Text(l.metricLoss).foregroundColor(.secondary)
                Text(ch.icmpUnavailable ? "—" : "\(Metric.rounded(ch.packetLossPct)) %")
                Spacer(minLength: 4)
                Button { engine.testSpeed(ch) } label: {
                    Label(engine.isRunningSpeedtest ? l.t("Testing…", "Замер…") : l.t("Test", "Измерить"), systemImage: "speedometer")
                }.controlSize(.small)
                    .disabled(engine.isRunningSpeedtest || engine.isSwitching)
                    .help(l.t("Test this connection", "Измерить скорость текущего подключения"))
            }.lineLimit(1)
        }
    }

    private func historyView(_ l: L10n) -> some View {
        VStack(spacing: 12) {
            HStack {
                Button { tab = .dashboard } label: {
                    Label(l.backButton, systemImage: "chevron.left")
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                Spacer()
                Text(l.t("Charts and history", "Графики и история")).font(.headline)
                Spacer()
                Button { tab = .settings } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.plain).help(l.settingsTitle)
            }.frame(height: 34)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let ch = engine.activeChannel {
                        ConnectionSection {
                            HStack {
                                Label(ch.displayName, systemImage: ch.kind.systemImage).font(.headline)
                                Spacer()
                                if ch.kind == .wifi {
                                    Button { engine.toggleHomeWiFi(interfaceName: ch.interfaceName) } label: {
                                        Image(systemName: ch.isHomeWiFi ? "house.fill" : "house")
                                    }.disabled(engine.isSwitching).help(l.homeWiFiTooltip)
                                }
                                Button { toggleRename(for: ch) } label: { Image(systemName: "pencil") }
                                    .help(l.renameTooltip)
                            }
                            if renamingInterface == ch.interfaceName { renameBar(interfaceName: ch.interfaceName, l: l) }
                            Text(ch.interfaceName + " · " + ch.ipAddress + " · " + ch.connectionName)
                                .foregroundColor(.secondary).lineLimit(1)
                            ChannelPlot(engine: engine, ch: ch, metric: $chartMetric)
                                .id(ch.historyID + String(engine.historyRevision))
                            DisclosureGroup(l.t("Score details", "Как рассчитана оценка"), isExpanded: $scoreDetails) {
                                ScoreDetails(ch: ch, settings: engine.settings, l: l)
                            }
                        }
                    } else { emptyStateCard(l) }
                    if !backupChannels.isEmpty {
                        Text(l.t("Other connections", "Другие подключения")).font(.headline)
                        ForEach(backupChannels) { ch in backupChannelRow(ch, l: l) }
                    }
                    if !engine.events.isEmpty { eventsSection(l) }
                }
            }
        }.padding(14)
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
            Image(systemName: "wifi.slash")
                .font(.system(size: 24))
                .foregroundColor(.secondary)
            Text(engine.isSwitching ? l.t("Switching…", "Переключение…") : l.t("No network connection", "Нет подключения к сети"))
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(12)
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

// Fifteen minutes, fixed 0–100 scale. Leave real gaps when probes were suspended.
private struct QualityTrace: View {
    let samples: [ProbeSample]
    let now: Date
    let interval: Int

    var body: some View {
        Canvas { context, size in
            let inset: CGFloat = 4
            let bounds = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            let ink = Color.accentColor
            for y in [bounds.minY, bounds.midY, bounds.maxY] {
                var line = Path()
                line.move(to: CGPoint(x: bounds.minX, y: y))
                line.addLine(to: CGPoint(x: bounds.maxX, y: y))
                context.stroke(line, with: .color(.secondary.opacity(0.23)), style: .init(lineWidth: 0.6, dash: [3, 4]))
            }
            var segment = Path()
            var start: CGPoint?
            var end: CGPoint?
            var previous: Date?
            func drawLine() {
                guard let start, let end else { return }
                if start == end {
                    context.fill(Path(ellipseIn: CGRect(x: start.x - 1.6, y: start.y - 1.6, width: 3.2, height: 3.2)), with: .color(ink))
                    return
                }
                var area = segment
                area.addLine(to: CGPoint(x: end.x, y: bounds.maxY))
                area.addLine(to: CGPoint(x: start.x, y: bounds.maxY))
                area.closeSubpath()
                context.fill(area, with: .linearGradient(.init(colors: [ink.opacity(0.18), ink.opacity(0.01)]),
                    startPoint: CGPoint(x: 0, y: bounds.minY), endPoint: CGPoint(x: 0, y: bounds.maxY)))
                context.stroke(segment, with: .color(ink), style: .init(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            }
            for sample in samples {
                let elapsed = now.timeIntervalSince(sample.timestamp)
                guard (0...900).contains(elapsed) else { continue }
                if let previous, sample.timestamp.timeIntervalSince(previous) > Double(max(interval * 3, 20)) {
                    drawLine()
                    segment = Path()
                    start = nil
                }
                let point = CGPoint(x: bounds.maxX - bounds.width * elapsed / 900,
                                    y: bounds.maxY - bounds.height * CGFloat(min(100, max(0, sample.score))) / 100)
                if start == nil { start = point; segment.move(to: point) }
                else { segment.addLine(to: point) }
                previous = sample.timestamp
                end = point
            }
            drawLine()
            if let end {
                context.fill(Path(ellipseIn: CGRect(x: end.x - 3.2, y: end.y - 3.2, width: 6.4, height: 6.4)), with: .color(ink))
            }
        }
        .accessibilityHidden(true)
    }
}
