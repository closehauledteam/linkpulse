import SwiftUI
import AppKit

private final class HoverTrackingNSView: NSView {
    var onHoverX: ((CGFloat?) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let options: NSTrackingArea.Options = [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect]
        let area = NSTrackingArea(rect: bounds, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
    }

    override func mouseMoved(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onHoverX?(loc.x)
        } else {
            onHoverX?(nil)
        }
    }

    override func mouseExited(with event: NSEvent) {
        onHoverX?(nil)
    }
}

private struct HoverTrackingOverlay: NSViewRepresentable {
    let onHoverX: (CGFloat?) -> Void

    func makeNSView(context: Context) -> HoverTrackingNSView {
        let v = HoverTrackingNSView()
        v.onHoverX = onHoverX
        return v
    }

    func updateNSView(_ nsView: HoverTrackingNSView, context: Context) {
        nsView.onHoverX = onHoverX
    }
}

struct ChartWindow {
    let end: Date
    let seconds: Int
    var start: Date { end.addingTimeInterval(-Double(seconds)) }
    var divisions: Int { seconds < 3600 ? 5 : 4 }

    func fraction(_ date: Date) -> Double {
        date.timeIntervalSince(start) / Double(seconds)
    }

    func label(_ index: Int, _ l: L10n) -> String {
        let ago = seconds * (divisions - index) / divisions
        if ago == 0 { return l.t("Now", "Сейчас") }
        if ago % 3600 == 0 { return "−\(ago / 3600)" + l.t("h", "ч") }
        return "−\(ago / 60)" + l.t("m", "мин")
    }
}

public struct SparklineView: View {
    let window: ChartWindow
    private let gap: TimeInterval
    public let points: [ChartPoint]
    public let isLowerBetter: Bool
    public let unitSuffix: String
    public let isSpeedUnit: Bool
    public let fallbackColor: Color
    public let fixedBounds: (min: Double, max: Double)?
    public let l10n: L10n
    let average: Double
    let fractional: Bool
    let emptyLabel: String?
    let leadingBoundaryValue: Double?
    let carryForwardReference: ChartPoint?
    let liveRelativeTime: Bool

    @State private var hoverX: CGFloat?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    public init(
        points: [ChartPoint],
        isLowerBetter: Bool,
        unitSuffix: String = "ms",
        isSpeedUnit: Bool = false,
        fallbackColor: Color = .green,
        fixedBounds: (min: Double, max: Double)? = nil,
        l10n: L10n = L10n(lang: .en), fractional: Bool = false, emptyLabel: String? = nil,
        period: Int = 900, end: Date = Date(), sampleInterval: TimeInterval = 5,
        leadingAnchor: ChartPoint? = nil,
        carryForwardReference: ChartPoint? = nil,
        liveRelativeTime: Bool = false
    ) {
        let range = ChartWindow(end: end, seconds: [300, 900, 3600, 86400].contains(period) ? period : 900)
        self.window = range
        let start = range.start
        var valid = [ChartPoint]()
        valid.reserveCapacity(points.count)
        var sum = 0.0
        var ordered = true
        var previous = start
        for point in points where point.timestamp >= start && point.timestamp <= end && Self.valid(point) {
            if point.timestamp < previous { ordered = false }
            previous = point.timestamp
            sum += point.value
            valid.append(point)
        }
        if !ordered { valid.sort { $0.timestamp < $1.timestamp } }
        self.average = valid.isEmpty ? 0 : sum / Double(valid.count)
        self.points = Self.reducePoints(valid, window: range)
        // After compression adjacent extrema can be almost two time bins apart.
        let resolution = valid.count > 360 ? Double(range.seconds) * 2 / 179 : 0
        let effectiveGap = max(resolution, max(30, sampleInterval * 3))
        self.gap = effectiveGap
        let anchorGap = isSpeedUnit ? max(effectiveGap, 900) : effectiveGap
        if let first = self.points.first,
           first.timestamp > start,
           let anchor = leadingAnchor,
           Self.valid(anchor),
           anchor.timestamp < start,
           first.timestamp.timeIntervalSince(anchor.timestamp) <= anchorGap {
            let totalSpan = first.timestamp.timeIntervalSince(anchor.timestamp)
            let ratio = start.timeIntervalSince(anchor.timestamp) / totalSpan
            self.leadingBoundaryValue = anchor.value + (first.value - anchor.value) * ratio
        } else {
            self.leadingBoundaryValue = nil
        }
        if self.points.isEmpty,
           let ref = carryForwardReference,
           Self.valid(ref),
           ref.timestamp < start {
            self.carryForwardReference = ref
        } else {
            self.carryForwardReference = nil
        }
        self.liveRelativeTime = liveRelativeTime
        self.fractional = fractional
        self.emptyLabel = emptyLabel
        self.isLowerBetter = isLowerBetter
        self.unitSuffix = unitSuffix
        self.isSpeedUnit = isSpeedUnit
        self.fallbackColor = fallbackColor
        self.fixedBounds = fixedBounds
        self.l10n = l10n
    }

    private static func valid(_ point: ChartPoint) -> Bool {
        Metric.valid(point.value) != nil && abs(point.timestamp.timeIntervalSince1970) < 100_000_000_000
    }

    private static func reducePoints(_ sorted: [ChartPoint], window: ChartWindow) -> [ChartPoint] {
        guard sorted.count > 360 else { return sorted }
        // Keep the two extrema per horizontal bin, in time order, plus both endpoints.
        var result = [sorted[0]]
        result.reserveCapacity(360)
        var start = 1
        let last = sorted.count - 1
        while start < last {
            let bin = min(178, Int(window.fraction(sorted[start].timestamp) * 179))
            let limit = window.start.addingTimeInterval(Double(bin + 1) * Double(window.seconds) / 179)
            var low = start, high = start, next = start + 1
            while next < last && (bin == 178 || sorted[next].timestamp < limit) {
                if sorted[next].value < sorted[low].value { low = next }
                if sorted[next].value >= sorted[high].value { high = next }
                next += 1
            }
            result.append(sorted[min(low, high)])
            if low != high { result.append(sorted[max(low, high)]) }
            start = next
        }
        result.append(sorted[last])
        return result
    }

    public var body: some View {
        let values = points.map { $0.value }
        let minVal = values.min() ?? 0
        let maxVal = values.max() ?? 1

        VStack(alignment: .leading, spacing: 5) {
            plotArea(values: values)
                .frame(height: 76)

            GeometryReader { geo in
                let width = max(10, geo.size.width - 38)
                ForEach(0...window.divisions, id: \.self) { i in
                    Text(window.label(i, l10n))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                        .frame(width: 48, alignment: i == 0 ? .leading : .center)
                        .position(x: i == 0 ? 24 : width * CGFloat(i) / CGFloat(window.divisions), y: 6)
                }
            }.frame(height: 12)

            statsRow(minVal: minVal, maxVal: maxVal, avgVal: average)
                .frame(height: 15, alignment: .leading)
        }
    }

    private func plotArea(values: [Double]) -> some View {
        let boundValues = values + (leadingBoundaryValue.map { [$0] } ?? [])
        let boundMinVal = boundValues.min() ?? 0
        let boundMaxVal = boundValues.max() ?? 1
        return GeometryReader { geo in
            let scaleWidth: CGFloat = 34
            let plotWidth = max(10, geo.size.width - scaleWidth - 4)
            let plotSize = CGSize(width: plotWidth, height: geo.size.height)
            let minBound = fixedBounds?.min ?? boundMinVal
            let maxBound = fixedBounds?.max ?? max(boundMaxVal, boundMinVal + 1.0)
            let coords = normalizedPoints(in: plotSize, minV: minBound, maxV: maxBound)

            if !coords.isEmpty {
                populatedPlot(
                    coords: coords,
                    plotSize: plotSize,
                    scaleWidth: scaleWidth,
                    minBound: minBound,
                    maxBound: maxBound
                )
            } else if let ref = carryForwardReference {
                carryForwardPlot(ref: ref, plotSize: plotSize, scaleWidth: scaleWidth)
            } else {
                gridLines(in: plotSize)
                HStack {
                    Spacer()
                    Text(emptyLabel ?? l10n.collectingSamples)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxHeight: .infinity)
            }
        }
    }

    private func populatedPlot(
        coords: [CGPoint],
        plotSize: CGSize,
        scaleWidth: CGFloat,
        minBound: Double,
        maxBound: Double
    ) -> some View {
        let midBound = (minBound + maxBound) / 2.0
        let leadingCoord: CGPoint? = leadingBoundaryValue.map {
            CGPoint(x: 0, y: yPosition(for: $0, height: plotSize.height, minV: minBound, maxV: maxBound))
        }
        return HStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                gridLines(in: plotSize)

                if coords.count > 1 {
                    let avgY = yPosition(for: average, height: plotSize.height, minV: minBound, maxV: maxBound)
                    Path { p in
                        for i in coords.indices {
                            let point = CGPoint(x: coords[i].x, y: avgY)
                            if startsSegment(i) { p.move(to: point) }
                            else { p.addLine(to: point) }
                        }
                    }
                    .stroke(
                        Color.secondary.opacity(0.45),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 3])
                    )
                }

                if coords.count > 1 || leadingCoord != nil {
                    trace(coords, leading: leadingCoord, baseline: plotSize.height)
                        .fill(areaGradient)

                    trace(coords, leading: leadingCoord)
                        .stroke(
                            curveGradient,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                        )
                }
                markers(coords).fill(fallbackColor)

                if let hx = hoverX,
                   let hovered = nearestPoint(forX: hx, coords: coords) {
                    Path { p in
                        p.move(to: CGPoint(x: hovered.coord.x, y: 0))
                        p.addLine(to: CGPoint(x: hovered.coord.x, y: plotSize.height))
                    }
                    .stroke(Color.primary.opacity(0.35), lineWidth: 1)

                    Circle()
                        .fill(Color.white)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(fallbackColor, lineWidth: 2))
                        .position(hovered.coord)

                    hoverBadge(for: hovered.sample, atX: hovered.coord.x, maxWidth: plotSize.width)
                } else if let last = coords.last {
                    Circle()
                        .fill(fallbackColor)
                        .frame(width: 6, height: 6)
                        .position(last)
                }

                HoverTrackingOverlay { x in
                    hoverX = x
                }
            }
            .frame(width: plotSize.width, height: plotSize.height)

            yScaleLabels(minBound: minBound, midBound: midBound, maxBound: maxBound, scaleWidth: scaleWidth, height: plotSize.height)
        }
    }

    private func carryForwardPlot(ref: ChartPoint, plotSize: CGSize, scaleWidth: CGFloat) -> some View {
        let refMinBound = fixedBounds?.min ?? ref.value
        let refMaxBound = fixedBounds?.max ?? max(ref.value + 1.0, refMinBound + 1.0)
        let refMidBound = (refMinBound + refMaxBound) / 2.0
        let refY = yPosition(for: ref.value, height: plotSize.height, minV: refMinBound, maxV: refMaxBound)
        return HStack(spacing: 4) {
            ZStack(alignment: .topLeading) {
                gridLines(in: plotSize)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: refY))
                    p.addLine(to: CGPoint(x: plotSize.width, y: refY))
                }
                .stroke(
                    fallbackColor.opacity(0.65),
                    style: StrokeStyle(lineWidth: 1.5, dash: [4, 4])
                )
            }
            .frame(width: plotSize.width, height: plotSize.height)

            yScaleLabels(minBound: refMinBound, midBound: refMidBound, maxBound: refMaxBound, scaleWidth: scaleWidth, height: plotSize.height)
        }
    }

    private func yScaleLabels(minBound: Double, midBound: Double, maxBound: Double, scaleWidth: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .trailing) {
            Text(formatScale(maxBound))
            Spacer()
            Text(formatScale(midBound))
            Spacer()
            Text(formatScale(minBound))
        }
        .font(.system(size: 9, weight: .medium, design: .monospaced))
        .foregroundColor(.secondary.opacity(0.85))
        .frame(width: scaleWidth, height: height)
    }

    @ViewBuilder
    private func statsRow(minVal: Double, maxVal: Double, avgVal: Double) -> some View {
        if points.count == 1, let point = points.first {
            singleSampleSummary(point, secondary: false)
        } else if points.count >= 2 {
            HStack {
                Text("\(l10n.chartMin): \(formatWithUnit(minVal))")
                Spacer()
                Text("┄ \(l10n.chartAvg): \(formatWithUnit(avgVal))")
                    .help(l10n.t("Dashed line shows the average", "Пунктир показывает среднее"))
                Spacer()
                Text("\(l10n.chartMax): \(formatWithUnit(maxVal))")
            }
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundColor(.secondary)
        } else if let ref = carryForwardReference {
            singleSampleSummary(ref, secondary: true)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func singleSampleSummary(_ sample: ChartPoint, secondary: Bool) -> some View {
        let exact = Self.timeFormatter.string(from: sample.timestamp)
        Group {
            if liveRelativeTime {
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    Text(formatWithUnit(sample.value) + " · " + RelativeTime.formatAgo(since: sample.timestamp, now: context.date, l10n: l10n))
                }
            } else {
                Text(formatWithUnit(sample.value) + " · " + RelativeTime.formatAgo(since: sample.timestamp, now: window.end, l10n: l10n))
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .foregroundColor(secondary ? .secondary : .primary)
        .help(exact)
    }

    private var curveGradient: LinearGradient {
        let lowColor = Color(red: 0.13, green: 0.80, blue: 0.45)
        let midColor = Color(red: 0.95, green: 0.68, blue: 0.10)
        let highColor = Color(red: 0.94, green: 0.30, blue: 0.28)
        let colors = isLowerBetter ? [highColor, midColor, lowColor] : [lowColor, midColor, highColor]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

    private var areaGradient: LinearGradient {
        let lowColor = Color(red: 0.13, green: 0.80, blue: 0.45).opacity(0.18)
        let midColor = Color(red: 0.95, green: 0.68, blue: 0.10).opacity(0.12)
        let highColor = Color(red: 0.94, green: 0.30, blue: 0.28).opacity(0.22)
        let colors = isLowerBetter ? [highColor, midColor, lowColor.opacity(0.03)] : [lowColor, midColor, highColor.opacity(0.03)]
        return LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
    }

    private func gridLines(in size: CGSize) -> some View {
        Path { p in
            for i in 0...window.divisions {
                let x = size.width * CGFloat(i) / CGFloat(window.divisions)
                p.move(to: CGPoint(x: x, y: 5))
                p.addLine(to: CGPoint(x: x, y: size.height - 5))
            }
            for y in [5, size.height / 2, size.height - 5] {
                p.move(to: CGPoint(x: 0, y: y))
                p.addLine(to: CGPoint(x: size.width, y: y))
            }
        }
        .stroke(Color.primary.opacity(0.10), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
    }

    private func hoverBadge(for sample: ChartPoint, atX x: CGFloat, maxWidth: CGFloat) -> some View {
        let valText = fixedBounds != nil ? "\(formatVal(sample.value))/100" : formatWithUnit(sample.value)
        let text = "\(valText) • \(Self.timeFormatter.string(from: sample.timestamp))"
        let clampedX = min(max(58, x), max(58, maxWidth - 58))
        return Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(NSColor.windowBackgroundColor).opacity(0.92))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color.primary.opacity(0.18), lineWidth: 1)
            )
            .cornerRadius(5)
            .position(x: clampedX, y: 12)
    }

    private func nearestPoint(forX x: CGFloat, coords: [CGPoint]) -> (sample: ChartPoint, coord: CGPoint)? {
        guard coords.count == points.count, !coords.isEmpty else { return nil }
        var lo = 0, hi = coords.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if coords[mid].x < x { lo = mid + 1 } else { hi = mid }
        }
        let left = max(0, lo - 1), right = min(lo, coords.count - 1)
        let bestIdx = abs(x - coords[left].x) < abs(x - coords[right].x) ? left : right
        if lo == 0 || lo == coords.count || startsSegment(right) {
            guard abs(x - coords[bestIdx].x) <= 6 else { return nil }
        }
        return (points[bestIdx], coords[bestIdx])
    }

    private func yPosition(for value: Double, height: CGFloat, minV: Double, maxV: Double) -> CGFloat {
        let span = max(maxV - minV, 1.0)
        let padY: CGFloat = 5
        let normY = (value - minV) / span
        return (height - padY) - CGFloat(normY) * (height - padY * 2)
    }

    private func normalizedPoints(in size: CGSize, minV: Double, maxV: Double) -> [CGPoint] {
        return points.map { pt in
            let x = size.width * CGFloat(window.fraction(pt.timestamp))
            let y = yPosition(for: pt.value, height: size.height, minV: minV, maxV: maxV)
            return CGPoint(x: x, y: y)
        }
    }

    func startsSegment(_ i: Int) -> Bool {
        i == 0 || points[i].timestamp.timeIntervalSince(points[i - 1].timestamp) > gap
    }

    // Limit both Bezier controls to the interval between adjacent measurements.
    // Flat sections and local extrema have horizontal tangents.
    func tangent(_ coords: [CGPoint], at i: Int) -> CGFloat {
        guard i > 0, i + 1 < coords.count, !startsSegment(i), !startsSegment(i + 1) else { return 0 }
        let a = coords[i - 1], b = coords[i], c = coords[i + 1]
        guard a.x < b.x, b.x < c.x else { return 0 }
        let left = (b.y - a.y) / (b.x - a.x)
        let right = (c.y - b.y) / (c.x - b.x)
        guard left * right > 0 else { return 0 }
        return 2 * left * right / (left + right)
    }

    private func trace(_ coords: [CGPoint], leading: CGPoint? = nil, baseline: CGFloat? = nil) -> Path {
        var path = Path()
        var firstX: CGFloat = 0
        for i in coords.indices {
            if startsSegment(i) {
                if i == 0, let lead = leading {
                    firstX = lead.x
                    path.move(to: lead)
                    path.addLine(to: coords[0])
                } else {
                    firstX = coords[i].x
                    path.move(to: coords[i])
                }
            } else if isSpeedUnit || coords[i].x <= coords[i - 1].x {
                path.addLine(to: coords[i])
            } else {
                let a = coords[i - 1], b = coords[i]
                let dx = (b.x - a.x) / 3
                path.addCurve(to: b,
                    control1: CGPoint(x: a.x + dx, y: a.y + dx * tangent(coords, at: i - 1)),
                    control2: CGPoint(x: b.x - dx, y: b.y - dx * tangent(coords, at: i)))
            }
            if let y = baseline, i == coords.count - 1 || startsSegment(i + 1) {
                path.addLine(to: CGPoint(x: coords[i].x, y: y))
                path.addLine(to: CGPoint(x: firstX, y: y))
                path.closeSubpath()
            }
        }
        return path
    }

    private func markers(_ coords: [CGPoint]) -> Path {
        var path = Path()
        for i in coords.indices where isSpeedUnit || (startsSegment(i) && (i == coords.count - 1 || startsSegment(i + 1))) {
            path.addEllipse(in: CGRect(x: coords[i].x - 2, y: coords[i].y - 2, width: 4, height: 4))
        }
        return path
    }

    private func formatWithUnit(_ val: Double) -> String {
        if unitSuffix.isEmpty {
            return formatVal(val)
        }
        return "\(formatVal(val)) \(unitSuffix)"
    }

    private func formatVal(_ val: Double) -> String {
        guard Metric.valid(val) != nil else { return "—" }
        if fractional { return String(format: "%.1f", val) }
        if isSpeedUnit {
            return val < 1.0 ? String(format: "%.2f", val) : String(format: "%.1f", val)
        }
        return "\(Metric.rounded(val))"
    }

    private func formatScale(_ val: Double) -> String {
        guard Metric.valid(val) != nil else { return "—" }
        if fractional { return String(format: "%.1f", val) }
        if isSpeedUnit {
            return val < 10.0 ? String(format: "%.1f", val) : "\(Metric.rounded(val))"
        }
        return "\(Metric.rounded(val))"
    }
}
