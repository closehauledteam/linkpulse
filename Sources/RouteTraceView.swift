import SwiftUI
import AppKit

public struct RouteTraceView: View {
    @ObservedObject public var engine: FailoverEngine
    public let onBack: () -> Void

    @StateObject private var controller = RouteTraceController()
    @State private var selectedInterface: String
    @State private var targetHost: String
    @State private var copied = false

    public init(engine: FailoverEngine, onBack: @escaping () -> Void) {
        self.engine = engine
        self.onBack = onBack
        let initialIface = engine.activeChannel?.interfaceName ?? engine.channels.first?.interfaceName ?? ""
        self._selectedInterface = State(initialValue: initialIface)
        self._targetHost = State(initialValue: engine.settings.pingTargetHost)
    }

    private var selectedChannel: NetworkChannel? {
        engine.channels.first(where: { $0.interfaceName == selectedInterface }) ?? engine.activeChannel ?? engine.channels.first
    }

    public var body: some View {
        let l = engine.l10n
        VStack(alignment: .leading, spacing: 10) {
            topBar(l)
            controlsCard(l)

            if case .failed(let message) = controller.phase {
                HStack(spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundColor(.red)
                    Text(message)
                        .font(.system(size: 11.5))
                    Spacer()
                }
                .padding(10)
                .background(Color.red.opacity(0.12))
                .cornerRadius(10)
            } else if let diagnosis = controller.diagnosis {
                verdictCard(diagnosis, l: l)
            }

            if controller.hops.isEmpty && !controller.isRunning {
                idlePlaceholder(l)
            } else {
                hopTable(l)
            }
        }
        .padding(14)
        .onAppear {
            if selectedInterface.isEmpty, let first = engine.activeChannel?.interfaceName ?? engine.channels.first?.interfaceName {
                selectedInterface = first
            }
        }
        .onDisappear {
            controller.stop()
        }
        .onChange(of: engine.panelVisible) { visible in
            if !visible {
                controller.stop()
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            controller.stop()
        }
    }

    private func topBar(_ l: L10n) -> some View {
        ZStack {
            Text(l.routeDiagTitle)
                .font(.system(size: 13, weight: .semibold))

            HStack {
                Button(action: {
                    controller.stop()
                    onBack()
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text(l.backButton)
                    }
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)

                Spacer()

                Button(action: { copyReport(l) }) {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? l.copiedButton : l.copyButton)
                    }
                    .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(controller.hops.isEmpty)
            }
        }
    }

    private func controlsCard(_ l: L10n) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !engine.channels.isEmpty {
                Picker(l.t("Interface", "Подключение"), selection: $selectedInterface) {
                    ForEach(engine.channels) { ch in
                        let suffix = ch.isActive ? " · " + l.activeBadge : ""
                        Text("\(ch.displayName) (\(ch.interfaceName))\(suffix)").tag(ch.interfaceName)
                    }
                }
                .controlSize(.small)
                .disabled(controller.isRunning)
            }

            HStack(spacing: 6) {
                Button("1.1.1.1") { targetHost = "1.1.1.1" }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(controller.isRunning)

                Button("8.8.8.8") { targetHost = "8.8.8.8" }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(controller.isRunning)

                TextField("1.1.1.1", text: $targetHost)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .disabled(controller.isRunning)

                if controller.isRunning {
                    Button(l.routeDiagStopButton) {
                        controller.stop()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button(l.routeDiagTraceButton) {
                        startTrace(l)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(selectedChannel == nil)
                }
            }

            if controller.isRunning {
                progressRow(l)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(10)
    }

    @ViewBuilder
    private func progressRow(_ l: L10n) -> some View {
        switch controller.phase {
        case .resolving:
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.55)
                Text(l.t("Resolving host…", "Поиск адреса…"))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
        case .discovering:
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.55)
                Text(l.t("Discovering route hops…", "Поиск узлов маршрута…"))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
            }
        case .probing(let round, let total):
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(l.t("Measuring hops", "Проверка узлов"))
                    Spacer()
                    Text("\(round) / \(total)")
                        .monospacedDigit()
                }
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)

                ProgressView(value: Double(round), total: Double(total))
                    .progressViewStyle(.linear)
            }
        default:
            EmptyView()
        }
    }

    private func verdictCard(_ diagnosis: RouteDiagnosis, l: L10n) -> some View {
        let style: (icon: String, color: Color) = {
            switch diagnosis.severity {
            case .good: return ("checkmark.circle.fill", .green)
            case .warning: return ("exclamationmark.triangle.fill", .orange)
            case .critical: return ("xmark.octagon.fill", .red)
            }
        }()

        return HStack(alignment: .top, spacing: 9) {
            Image(systemName: style.icon)
                .font(.system(size: 16))
                .foregroundColor(style.color)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                Text(diagnosis.headline(l))
                    .font(.system(size: 12, weight: .semibold))
                Text(diagnosis.detail(l))
                    .font(.system(size: 10.5))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(style.color.opacity(0.12))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(style.color.opacity(0.30), lineWidth: 1)
        )
        .cornerRadius(10)
    }

    private func idlePlaceholder(_ l: L10n) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 26))
                .foregroundColor(.secondary)
            Text(l.t("Pinpoint where packets drop or slow down", "Где теряются или задерживаются пакеты"))
                .font(.system(size: 12, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(l.t("Runs a quick 10-round check across your router, ISP, and upstream hops. No background activity.", "Приложение 10 раз проверит роутер, провайдера и следующие узлы. Фоновых проверок нет."))
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.035))
        .cornerRadius(10)
    }

    private func hopTable(_ l: L10n) -> some View {
        let maxRouteMs = max(20.0, controller.hops.compactMap(\.maxMs).max() ?? 50.0)
        return ScrollView {
            VStack(spacing: 5) {
                ForEach(controller.hops) { hop in
                    hopRow(hop, maxRouteMs: maxRouteMs, l: l)
                }
            }
        }
    }

    private func hopRow(_ hop: HopStats, maxRouteMs: Double, l: L10n) -> some View {
        let isProblem = controller.diagnosis?.firstProblemTTL == hop.ttl && controller.diagnosis?.severity != .good
        let lossColor: Color = {
            if hop.rateLimited { return .secondary }
            if hop.lossPct >= 20 { return .red }
            if hop.lossPct >= 5 { return .orange }
            return .green
        }()
        let roleColor: Color = {
            switch hop.role {
            case .router: return .blue
            case .isp: return .purple
            case .transit: return .secondary
            case .target: return .teal
            case .unknown: return .secondary
            }
        }()

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("\(hop.ttl)")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .frame(width: 16, alignment: .trailing)

                Text(hop.role.label(l))
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(roleColor.opacity(0.16))
                    .foregroundColor(roleColor)
                    .cornerRadius(4)

                Text(hop.ip ?? "*")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .lineLimit(1)

                Spacer()

                if hop.rateLimited {
                    Text(l.routeDiagIcmpLimit)
                        .font(.system(size: 9.5, weight: .medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08))
                        .foregroundColor(.secondary)
                        .cornerRadius(4)
                        .help(l.routeDiagIcmpLimitHelp)
                } else {
                    Text(String(format: "%.0f%%", hop.lossPct))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(lossColor)
                }

                Text(hop.avgMs.map { avg in
                    let maxStr = hop.maxMs.map { "/\(Metric.rounded($0))" } ?? ""
                    return "\(Metric.rounded(avg))\(maxStr) \(l.unitMs)"
                } ?? "—")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundColor(.secondary)
                .frame(width: 82, alignment: .trailing)
            }

            GeometryReader { geo in
                let ratio = hop.avgMs.map { min(1.0, max(0.04, $0 / maxRouteMs)) } ?? 0.0
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    if let _ = hop.avgMs {
                        Capsule()
                            .fill(barColor(for: hop))
                            .frame(width: max(4, geo.size.width * CGFloat(ratio)))
                    }
                }
            }
            .frame(height: 3.5)
            .padding(.leading, 22)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(isProblem ? Color.orange.opacity(0.10) : Color.primary.opacity(0.04))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isProblem ? Color.orange.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .cornerRadius(8)
    }

    private func barColor(for hop: HopStats) -> Color {
        if !hop.rateLimited && hop.lossPct >= 20 { return .red }
        if !hop.rateLimited && hop.lossPct >= 5 { return .orange }
        guard let avg = hop.avgMs else { return .secondary }
        if avg >= 120 { return .red }
        if avg >= 60 { return .orange }
        return .green
    }

    private func startTrace(_ l: L10n) {
        guard let ch = selectedChannel else { return }
        controller.start(
            interface: ch.interfaceName,
            channelName: ch.displayName,
            gateway: ch.gateway,
            targetHost: targetHost,
            l10n: l
        )
    }

    private func copyReport(_ l: L10n) {
        guard let ch = selectedChannel, !controller.hops.isEmpty else { return }
        let report = RouteTracer.formatTextReport(
            channelName: ch.displayName,
            interface: ch.interfaceName,
            targetHost: RouteTracer.sanitizedHost(targetHost),
            targetIP: controller.resolvedTargetIP ?? targetHost,
            hops: controller.hops,
            diagnosis: controller.diagnosis,
            l10n: l
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            copied = false
        }
    }
}
