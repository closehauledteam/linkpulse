import SwiftUI

struct ElapsedAttemptTime: View {
    let date: Date
    let l: L10n
    @ObservedObject var engine: FailoverEngine

    var body: some View {
        Group {
            if engine.panelVisible {
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    label(now: context.date)
                }
            } else {
                label(now: Date())
            }
        }
    }

    private func label(now: Date) -> some View {
        Text(ElapsedTime.format(since: date, now: now) + " " + l.t("ago", "назад"))
            .monospacedDigit()
            .help(date.formatted(date: .abbreviated, time: .standard))
    }
}

extension ScoreConfidence {
    func label(_ l: L10n) -> String {
        switch self {
        case .measured: return l.t("Measured", "Измерено")
        case .estimated: return l.t("Estimated", "Оценка")
        case .stale: return l.t("Stale", "Устарело")
        case .unavailable: return l.t("Unavailable", "Нет данных")
        }
    }
}

struct ScoreDetails: View {
    let ch: NetworkChannel
    let settings: AppSettings
    let l: L10n

    var body: some View {
        let parts = InterfaceProber.breakdown(avgPingMs: ch.avgPingMs, jitterMs: ch.jitterMs,
            packetLossPct: ch.packetLossPct, httpOK: ch.httpOK, speedMbps: ch.speedMbps, ttfbMs: ch.ttfbMs)
        VStack(alignment: .leading, spacing: 4) {
            Text(l.t("Base", "База") + String(format: " %.1f   ·   ", parts.base) +
                l.metricLoss + String(format: " −%.1f   ·   ", parts.loss) +
                l.metricPing + String(format: " −%.1f", parts.delay))
            Text(l.t("Jitter", "Джиттер") + String(format: " −%.1f   ·   HTTPS −%.1f", parts.jitter, parts.https))
            Text(ch.freshSpeed(at: Date(), settings: settings) == nil
                ? l.t("Estimated from connectivity, delay and loss", "Оценка по доступности сети, задержке и потерям")
                : l.t("Download score adjusted for delay, jitter and loss", "Скорость приёма с поправкой на задержку, джиттер и потери"))
            Text("HTTPS \(ch.httpOK ? "✓" : "×")   ·   TTFB \(ms(ch.ttfbMs))   ·   \(l.t("Jitter", "Джиттер")) \(ms(ch.jitterMs))")
            if let date = ch.lastSpeedTestAt {
                HStack {
                    Text(l.t("Last speed test", "Последний замер"))
                    Text(date, style: .relative)
                }
            }
        }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func ms(_ value: Double?) -> String {
        Metric.valid(value).map { String(format: "%.1f ", $0) + l.unitMs } ?? "—"
    }
}

extension SpeedTestState {
    var scheduledDate: Date? {
        switch phase {
        case .scheduled, .failed: return next
        default: return nil
        }
    }

    func label(_ l: L10n) -> String {
        switch phase {
        case .running: return l.speedTestRunning
        case .manual: return l.t("Manual tests only", "Только вручную")
        case .power: return l.t("Low Power Mode", "Энергосбережение")
        case .budget: return l.t("Daily limit reached", "Дневной лимит исчерпан")
        case .busy: return l.t("Deferred during network activity", "Замер отложен из-за нагрузки на сеть")
        case .offline: return l.t("HTTPS unavailable", "HTTPS недоступен")
        case .waiting: return l.t("Waiting for connectivity check", "Ожидание проверки сети")
        case .scheduled: return l.t("Next test", "Следующий замер")
        case .failed(let failure):
            switch failure {
            case .timeout: return l.t("Timed out", "Нет ответа")
            case .http(let code): return "HTTP \(code)"
            case .transport(let code): return l.t("Connection error", "Ошибка соединения") + " \(code)"
            case .invalid: return l.t("Invalid measurement", "Ошибка замера")
            }
        }
    }
}

struct ChannelPlot: View {
    @ObservedObject var engine: FailoverEngine
    let ch: NetworkChannel
    @Binding var metric: ChartMetric
    @State private var period = 900
    @State private var archive = PlotHistory()
    private var l: L10n { engine.l10n }
    @State private var loadedSince: Date?
    @State private var refreshedAt: Date?

    private func extractValue(_ sample: ProbeSample) -> Double? {
        switch metric {
        case .score: return Double(sample.score)
        case .ping: return sample.avgPingMs
        case .jitter: return sample.jitterMs
        case .loss: return sample.avgPingMs == nil && sample.httpOK ? nil : sample.packetLossPct
        case .speed: return nil
        }
    }

    private func series(since start: Date) -> (samples: [ChartPoint], anchor: ChartPoint?) {
        if metric == .speed {
            let boundary = ch.speedHistory.first?.timestamp ?? .distantFuture
            let combined = archive.speeds.filter { $0.timestamp < boundary } + ch.speedHistory
            let samples = combined.filter { $0.timestamp >= start }
            let anchor = combined.last(where: { $0.timestamp < start })
                ?? archive.leadingSpeed.flatMap { $0.timestamp < start ? $0 : nil }
            return (samples, anchor)
        }
        let boundary = ch.history.first?.timestamp ?? .distantFuture
        var result = [ChartPoint]()
        result.reserveCapacity(archive.probes.count + ch.history.count)
        var anchor: ChartPoint?
        for sample in archive.probes where sample.timestamp < boundary {
            guard let value = extractValue(sample) else { continue }
            let pt = ChartPoint(id: sample.id, timestamp: sample.timestamp, value: value)
            if sample.timestamp >= start {
                result.append(pt)
            } else {
                anchor = pt
            }
        }
        for sample in ch.history {
            guard let value = extractValue(sample) else { continue }
            let pt = ChartPoint(id: sample.id, timestamp: sample.timestamp, value: value)
            if sample.timestamp >= start {
                result.append(pt)
            } else {
                anchor = pt
            }
        }
        if anchor == nil, let lead = archive.leadingProbe, lead.timestamp < start, let value = extractValue(lead) {
            anchor = ChartPoint(id: lead.id, timestamp: lead.timestamp, value: value)
        }
        return (result, anchor)
    }

    private var unit: String {
        switch metric {
        case .score: return ""
        case .speed: return l.unitMbps
        case .loss: return "%"
        default: return l.unitMs
        }
    }

    private var chartControls: some View {
        HStack(spacing: 6) {
            Picker(l.t("Period", "Период"), selection: $period) {
                ForEach([300, 900, 3600, 86400], id: \.self) { seconds in
                    Text(seconds < 3600
                         ? "\(seconds / 60)" + l.t(" min", " мин")
                         : "\(seconds / 3600)" + l.t(" h", " ч")).tag(seconds)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 86)
            // AppKit's segmented picker sizes every segment to its widest title.
            // Flexible buttons keep all five measurements on one row.
            HStack(spacing: 1) {
                ForEach(ChartMetric.allCases) { item in
                    let selected = item == metric
                    Button { metric = item } label: {
                        Text(item == .speed ? l.t("↓ Speed", "↓ Приём") : item.title(l))
                            .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundColor(selected ? .white : .primary)
                            .frame(maxWidth: .infinity, minHeight: 20)
                            .background(selected ? Color.accentColor : Color.clear)
                            .cornerRadius(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(item.title(l))
                }
            }
            .padding(2)
            .frame(maxWidth: .infinity)
            .background(Color.primary.opacity(0.08))
            .cornerRadius(6)
        }
    }

    var body: some View {
        let now = Date()
        let cutoff = now.addingTimeInterval(-Double(period))
        let data = series(since: cutoff)
        let samples = data.samples
        let interval = metric == .speed ? engine.settings.speedtestIntervalSec : engine.settings.pingIntervalSec
        let state = engine.speedStates[ch.historyID] ?? SpeedTestState()
        let freshSpeed = metric == .speed ? ch.freshSpeed(at: now, settings: engine.settings) : nil
        let carryForward: ChartPoint? = {
            guard metric == .speed, samples.isEmpty, let freshMbps = freshSpeed else { return nil }
            if let anchor = data.anchor { return anchor }
            if let lastAt = ch.lastSpeedTestAt, lastAt < cutoff {
                return ChartPoint(timestamp: lastAt, value: freshMbps)
            }
            return nil
        }()
        let lastTestedDate = ch.lastSpeedTestAt ?? archive.speeds.last?.timestamp ?? archive.leadingSpeed?.timestamp

        VStack(spacing: 6) {
            chartControls
            SparklineView(points: samples, isLowerBetter: [.ping, .loss, .jitter].contains(metric),
                unitSuffix: unit, isSpeedUnit: metric == .speed,
                fallbackColor: HealthColor.swiftUIColor(score: ch.score, status: ch.status),
                fixedBounds: metric == .score ? (0, 100) : nil, l10n: l, fractional: metric == .jitter,
                emptyLabel: metric == .speed ? l.t("No speed tests in this period", "За этот период замеров нет") : nil,
                period: period, end: now, sampleInterval: Double(interval),
                leadingAnchor: data.anchor,
                carryForwardReference: carryForward,
                liveRelativeTime: engine.panelVisible)
                .id(metric.rawValue + String(period))

            HStack(spacing: 6) {
                if metric == .speed {
                    SpeedFooterStatus(state: state, lastTested: lastTestedDate, l: l, engine: engine)
                    Spacer(minLength: 4)
                    Button(l.t("Test now", "Измерить")) { engine.testSpeed(ch) }
                        .controlSize(.mini)
                        .disabled(engine.isRunningSpeedtest || engine.isSwitching)
                } else {
                    if ch.icmpUnavailable {
                        Text(l.t("ICMP unavailable", "ICMP недоступен"))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
            }
            .frame(height: 22)
        }
        .font(.system(size: 10.5))
        .task(id: "\(period)-\(Int(now.timeIntervalSince1970 / 300))") {
            // Reload the full range only when expanding beyond cached history.
            let since = (loadedSince ?? .distantFuture) <= cutoff ? max(cutoff, refreshedAt ?? cutoff) : cutoff
            let result = await engine.past(ch.historyID, since: since)
            guard !Task.isCancelled else { return }
            let carriedProbe = archive.probes.last(where: { $0.timestamp < cutoff }) ?? archive.leadingProbe
            let carriedSpeed = archive.speeds.last(where: { $0.timestamp < cutoff }) ?? archive.leadingSpeed
            let nextLeadingProbe = (result.leadingProbe?.timestamp ?? .distantPast) > (carriedProbe?.timestamp ?? .distantPast)
                ? result.leadingProbe : carriedProbe
            let nextLeadingSpeed = (result.leadingSpeed?.timestamp ?? .distantPast) > (carriedSpeed?.timestamp ?? .distantPast)
                ? result.leadingSpeed : carriedSpeed
            archive = PlotHistory(
                probes: archive.probes.filter { $0.timestamp >= cutoff && $0.timestamp < since } + result.probes,
                speeds: archive.speeds.filter { $0.timestamp >= cutoff && $0.timestamp < since } + result.speeds,
                leadingProbe: nextLeadingProbe,
                leadingSpeed: nextLeadingSpeed)
            loadedSince = cutoff
            refreshedAt = now
        }
        .onChange(of: metric) { selection in
            Diagnostics.shared.log("chart \(selection.rawValue) points \(samples.count)")
        }
    }
}

private struct SpeedFooterStatus: View {
    let state: SpeedTestState
    let lastTested: Date?
    let l: L10n
    @ObservedObject var engine: FailoverEngine

    var body: some View {
        Group {
            if engine.panelVisible {
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    content(now: context.date)
                }
            } else {
                content(now: Date())
            }
        }
    }

    private func content(now: Date) -> some View {
        let info = statusText(now: now)
        return Text(info.text)
            .foregroundColor(info.color)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(tooltipText)
    }

    private func statusText(now: Date) -> (text: String, color: Color) {
        switch state.phase {
        case .running:
            return (state.label(l), .secondary)
        case .failed:
            var parts = [state.label(l)]
            if let next = state.scheduledDate, next > now {
                parts.append(l.t("Next", "Далее") + " " + RelativeTime.formatUntil(next, now: now, l10n: l))
            } else if let attempt = state.lastAttempt {
                parts.append(RelativeTime.formatAgo(since: attempt, now: now, l10n: l))
            }
            return (parts.joined(separator: " · "), .orange)
        case .scheduled:
            if let tested = lastTested, let next = state.scheduledDate {
                let text = l.t("Tested", "Проверено") + " " + RelativeTime.formatAgo(since: tested, now: now, l10n: l)
                    + " · " + l.t("Next", "Далее") + " " + RelativeTime.formatUntil(next, now: now, l10n: l)
                return (text, .secondary)
            }
            if let next = state.scheduledDate {
                return (l.t("Next test", "Следующий замер") + " " + RelativeTime.formatUntil(next, now: now, l10n: l), .secondary)
            }
            return (state.label(l), .secondary)
        default:
            var text = state.label(l)
            if let tested = lastTested {
                text += " · " + RelativeTime.formatAgo(since: tested, now: now, l10n: l)
            }
            return (text, state.error != nil ? .orange : .secondary)
        }
    }

    private var tooltipText: String {
        var lines = [state.label(l)]
        if let err = state.error, state.phase != .failed(err), state.phase != .running {
            lines.append(SpeedTestState(phase: .failed(err)).label(l))
        }
        if let tested = lastTested {
            lines.append(l.t("Speed tested", "Скорость измерена") + ": " + tested.formatted(date: .abbreviated, time: .standard))
        }
        if let attempt = state.lastAttempt {
            lines.append(l.t("Last attempt", "Последняя попытка") + ": " + attempt.formatted(date: .abbreviated, time: .standard))
        }
        if let next = state.scheduledDate {
            lines.append(l.t("Next test", "Следующий замер") + ": " + next.formatted(date: .omitted, time: .standard))
        }
        return lines.joined(separator: "\n")
    }
}
