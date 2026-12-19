import Foundation

public enum HopRole: String, Equatable {
    case router
    case isp
    case transit
    case target
    case unknown

    public func label(_ l: L10n) -> String {
        switch self {
        case .router: return l.t("Router", "Роутер")
        case .isp: return l.t("ISP", "Провайдер")
        case .transit: return l.t("Transit", "Транзит")
        case .target: return l.t("Target", "Цель")
        case .unknown: return l.t("Hop", "Узел")
        }
    }
}

public struct HopStats: Identifiable, Equatable {
    public var id: Int { ttl }
    public let ttl: Int
    public let ip: String?
    public let role: HopRole
    public var sent: Int
    public var received: Int
    public var lastMs: Double?
    public var minMs: Double?
    public var avgMs: Double?
    public var maxMs: Double?
    public var jitterMs: Double?
    public var rateLimited: Bool
    public var icmpFiltered: Bool

    public init(
        ttl: Int,
        ip: String?,
        role: HopRole,
        sent: Int = 0,
        received: Int = 0,
        lastMs: Double? = nil,
        minMs: Double? = nil,
        avgMs: Double? = nil,
        maxMs: Double? = nil,
        jitterMs: Double? = nil,
        rateLimited: Bool = false,
        icmpFiltered: Bool = false
    ) {
        self.ttl = ttl
        self.ip = ip
        self.role = role
        self.sent = sent
        self.received = received
        self.lastMs = lastMs
        self.minMs = minMs
        self.avgMs = avgMs
        self.maxMs = maxMs
        self.jitterMs = jitterMs
        self.rateLimited = rateLimited
        self.icmpFiltered = icmpFiltered
    }

    public var lossPct: Double {
        guard sent > 0 else { return ip == nil ? 100.0 : 0.0 }
        return Double(max(0, sent - received)) * 100.0 / Double(sent)
    }
}

public enum RouteSeverity: Equatable {
    case good
    case warning
    case critical
}

public enum RouteBottleneck: Equatable {
    case healthy
    case router(hop: Int, ip: String?)
    case isp(hop: Int, ip: String?)
    case transit(hop: Int, ip: String?)
    case target(ip: String)
    case noRoute
}

public struct RouteDiagnosis: Equatable {
    public let bottleneck: RouteBottleneck
    public let severity: RouteSeverity
    public let firstProblemTTL: Int?
    public let lossPct: Double?
    public let latencyJumpMs: Double?
    public let jitterMs: Double?

    public func headline(_ l: L10n) -> String {
        switch bottleneck {
        case .healthy:
            return l.t("Route looks healthy", "Маршрут в порядке")
        case .router(let hop, _):
            return l.t("Issue at your router / local network (Hop \(hop))", "Проблема на роутере или в локальной сети (узел \(hop))")
        case .isp(let hop, _):
            return l.t("Issue at your ISP (Hop \(hop))", "Проблема у провайдера (узел \(hop))")
        case .transit(let hop, _):
            return l.t("Issue in upstream transit (Hop \(hop))", "Проблема на магистрали (узел \(hop))")
        case .target(let ip):
            return l.t("Destination \(ip) is dropping or slowing replies", "Узел \(ip) теряет пакеты или отвечает с задержкой")
        case .noRoute:
            return l.t("No route or all hops unreachable", "Нет маршрута или все узлы недоступны")
        }
    }

    public func detail(_ l: L10n) -> String {
        switch bottleneck {
        case .healthy:
            return l.t("No propagating packet loss or severe latency spikes along the path.", "По пути нет устойчивых потерь пакетов и резких скачков задержки.")
        case .router(_, let ip):
            let host = ip ?? "*"
            if let loss = lossPct, loss >= 99.9 {
                return l.t("Packets stop at \(host). Check Wi-Fi signal, cable, or reboot your router.", "Пакеты не проходят дальше \(host). Проверьте сигнал Wi-Fi и кабель или перезагрузите роутер.")
            }
            if let loss = lossPct, loss >= 5 {
                return l.t("\(Int(loss.rounded()))% packet loss starts at \(host) and continues downstream.", "Начиная с узла \(host) теряется \(Int(loss.rounded()))% пакетов.")
            }
            return l.t("High delay or jitter starts at local gateway \(host).", "Задержка или её колебания растут с локального шлюза \(host).")
        case .isp(_, let ip):
            let host = ip ?? "*"
            if let loss = lossPct, loss >= 99.9 {
                return l.t("Traffic reaches your router but fails at ISP hop \(host).", "Пакеты доходят до роутера, но теряются на узле провайдера \(host).")
            }
            if let loss = lossPct, loss >= 5 {
                return l.t("\(Int(loss.rounded()))% loss begins at ISP hop \(host) and propagates to target.", "От узла провайдера \(host) до цели теряется \(Int(loss.rounded()))% пакетов.")
            }
            return l.t("Latency spike begins at ISP hop \(host).", "На узле провайдера \(host) резко растёт задержка.")
        case .transit(_, let ip):
            let host = ip ?? "*"
            if let loss = lossPct, loss >= 5 {
                return l.t("Router and ISP hops are clean; \(Int(loss.rounded()))% loss starts at \(host).", "Роутер и сеть провайдера в порядке. С узла \(host) теряется \(Int(loss.rounded()))% пакетов.")
            }
            return l.t("Router and ISP hops are clean; delay increases at upstream \(host).", "Роутер и сеть провайдера в порядке. Начиная с узла \(host) растёт задержка.")
        case .target(let ip):
            if let loss = lossPct, loss >= 5 {
                return l.t("Intermediate hops are clean; only \(ip) shows \(Int(loss.rounded()))% loss.", "Промежуточные узлы в порядке. Потери \(Int(loss.rounded()))% наблюдаются только на \(ip).")
            }
            return l.t("Intermediate hops are clean; delay increases at destination \(ip).", "Промежуточные узлы в порядке. Задержка растёт только на \(ip).")
        case .noRoute:
            return l.t("Check that this interface is connected and has an active gateway.", "Проверьте подключение и доступность шлюза.")
        }
    }
}

public enum TTLProbeReply: Equatable {
    case intermediate(ip: String)
    case destination(ip: String, rttMs: Double?)
    case timeout
}

public enum RouteTracer {
    public static func sanitizedHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64, !trimmed.hasPrefix("-") else { return "1.1.1.1" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard trimmed.rangeOfCharacter(from: allowed.inverted) == nil else { return "1.1.1.1" }
        return trimmed
    }

    public static func isIPv4(_ value: String) -> Bool {
        var addr = in_addr()
        return value.withCString { inet_pton(AF_INET, $0, &addr) } == 1
    }

    public static func resolveIPv4(_ host: String) async -> String? {
        let safe = sanitizedHost(host)
        if isIPv4(safe) { return safe }
        return await Task.detached(priority: .utility) {
            var hints = addrinfo(
                ai_flags: 0,
                ai_family: AF_INET,
                ai_socktype: SOCK_STREAM,
                ai_protocol: 0,
                ai_addrlen: 0,
                ai_canonname: nil,
                ai_addr: nil,
                ai_next: nil
            )
            var result: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(safe, nil, &hints, &result) == 0, let first = result else {
                return nil
            }
            defer { freeaddrinfo(first) }
            var current: UnsafeMutablePointer<addrinfo>? = first
            while let info = current {
                if info.pointee.ai_family == AF_INET, let sa = info.pointee.ai_addr {
                    var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        return String(cString: buffer)
                    }
                }
                current = info.pointee.ai_next
            }
            return nil
        }.value
    }

    public static func parseTTLProbeOutput(_ output: String, targetIP: String) -> TTLProbeReply {
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let fromRange = line.range(of: "from "),
                  let colonRange = line.range(of: ":", range: fromRange.upperBound..<line.endIndex) else {
                continue
            }
            let ip = String(line[fromRange.upperBound..<colonRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard isIPv4(ip) else { continue }
            if line.localizedCaseInsensitiveContains("Time to live exceeded") {
                return .intermediate(ip: ip)
            }
            if line.contains("icmp_seq=") {
                return .destination(ip: ip, rttMs: parseSinglePingRTT(output))
            }
        }
        return .timeout
    }

    public static func parseSinglePingRTT(_ output: String) -> Double? {
        for rawLine in output.components(separatedBy: .newlines) {
            guard rawLine.contains("icmp_seq="),
                  let timeRange = rawLine.range(of: "time=") else { continue }
            let tail = rawLine[timeRange.upperBound...]
            let token = tail.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            if let ms = Metric.valid(Double(token)) {
                return ms
            }
        }
        return InterfaceProber.parsePingOutput(output).avgMs
    }

    public static func isPrivateOrCGNAT(_ ip: String) -> (isPrivate: Bool, isCGNAT: Bool) {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return (false, false) }
        let a = parts[0], b = parts[1]
        if a == 10 { return (true, false) }
        if a == 172 && (16...31).contains(b) { return (true, false) }
        if a == 192 && b == 168 { return (true, false) }
        if a == 100 && (64...127).contains(b) { return (false, true) }
        return (false, false)
    }

    public static func classifyRole(ttl: Int, ip: String?, gateway: String?, isTarget: Bool) -> HopRole {
        if isTarget { return .target }
        if ttl == 1 || (ip != nil && gateway != nil && ip == gateway) { return .router }
        if let ip = ip, isPrivateOrCGNAT(ip).isCGNAT { return .isp }
        if ttl <= 3 { return .isp }
        if ip != nil { return .transit }
        return .unknown
    }

    public static func diagnose(hops rawHops: [HopStats], targetIP: String) -> (hops: [HopStats], diagnosis: RouteDiagnosis) {
        var hops = rawHops
        for i in hops.indices {
            hops[i].rateLimited = false
            hops[i].icmpFiltered = false
        }

        // Annotate intermediate hops that drop ICMP while downstream hops respond cleanly.
        for i in hops.indices {
            guard hops[i].role != .target, hops[i].sent > 0, hops[i].lossPct >= 10.0 else { continue }
            let downstreamHealthy = hops[(i + 1)...].contains { next in
                next.ip != nil && next.sent > 0 && next.received > 0 && next.lossPct < 5.0
            }
            if downstreamHealthy {
                hops[i].rateLimited = true
                if hops[i].ip != nil && hops[i].received == 0 {
                    hops[i].icmpFiltered = true
                }
            }
        }

        let anyResponded = hops.contains { $0.received > 0 }
        guard anyResponded else {
            return (hops, RouteDiagnosis(
                bottleneck: .noRoute,
                severity: .critical,
                firstProblemTTL: hops.first?.ttl,
                lossPct: 100,
                latencyJumpMs: nil,
                jitterMs: nil
            ))
        }

        let destHop = hops.last(where: { $0.role == .target || $0.ip == targetIP })

        // Case 1: Destination unreachable or 100% loss.
        if destHop == nil || (destHop?.sent ?? 0) > 0 && (destHop?.lossPct ?? 100) >= 99.9 {
            guard let first = hops.first else {
                return (hops, RouteDiagnosis(bottleneck: .noRoute, severity: .critical, firstProblemTTL: nil, lossPct: 100, latencyJumpMs: nil, jitterMs: nil))
            }
            if first.received == 0 || first.lossPct >= 20.0 {
                return (hops, RouteDiagnosis(
                    bottleneck: .router(hop: first.ttl, ip: first.ip),
                    severity: .critical,
                    firstProblemTTL: first.ttl,
                    lossPct: 100,
                    latencyJumpMs: nil,
                    jitterMs: nil
                ))
            }
            let lastAliveIdx = hops.lastIndex(where: { $0.received > 0 }) ?? 0
            let nextIdx = min(lastAliveIdx + 1, hops.count - 1)
            let suspect = hops[nextIdx]
            let bottleneck: RouteBottleneck = {
                switch suspect.role {
                case .router: return .router(hop: suspect.ttl, ip: suspect.ip)
                case .isp: return .isp(hop: suspect.ttl, ip: suspect.ip)
                case .target: return .target(ip: suspect.ip ?? targetIP)
                case .transit, .unknown:
                    return suspect.ttl <= 3
                        ? .isp(hop: suspect.ttl, ip: suspect.ip)
                        : .transit(hop: suspect.ttl, ip: suspect.ip)
                }
            }()
            return (hops, RouteDiagnosis(
                bottleneck: bottleneck,
                severity: .critical,
                firstProblemTTL: suspect.ttl,
                lossPct: 100,
                latencyJumpMs: nil,
                jitterMs: nil
            ))
        }

        // Case 2: Destination has real packet loss >= 5%.
        if let dest = destHop, dest.lossPct >= 5.0 {
            let candidates = hops.filter { $0.ip != nil && $0.sent > 0 && !$0.rateLimited }
            var blamed = dest
            for idx in candidates.indices {
                let tail = candidates[idx...]
                if tail.allSatisfy({ $0.lossPct >= 5.0 }) {
                    blamed = candidates[idx]
                    break
                }
            }
            let severity: RouteSeverity = dest.lossPct >= 20.0 ? .critical : .warning
            let bottleneck = bottleneckForHop(blamed, targetIP: targetIP)
            return (hops, RouteDiagnosis(
                bottleneck: bottleneck,
                severity: severity,
                firstProblemTTL: blamed.ttl,
                lossPct: blamed.lossPct,
                latencyJumpMs: nil,
                jitterMs: blamed.jitterMs
            ))
        }

        // Case 3: Loss < 5%, check sustained latency spike (+40 ms) or high jitter (>= 25 ms).
        let destAvg = destHop?.avgMs ?? 0
        let destJitter = destHop?.jitterMs ?? 0
        var prevAvg: Double?
        for hop in hops where hop.received > 0 && !hop.rateLimited {
            guard let avg = hop.avgMs else { continue }
            let delta = prevAvg.map { avg - $0 } ?? avg
            let hasLatencySpike = delta >= 40.0 && destAvg >= 60.0
            let hasJitterSpike = (hop.jitterMs ?? 0) >= 25.0 && destJitter >= 20.0
            if hasLatencySpike || hasJitterSpike {
                let bottleneck = bottleneckForHop(hop, targetIP: targetIP)
                return (hops, RouteDiagnosis(
                    bottleneck: bottleneck,
                    severity: .warning,
                    firstProblemTTL: hop.ttl,
                    lossPct: hop.lossPct,
                    latencyJumpMs: hasLatencySpike ? delta : nil,
                    jitterMs: hasJitterSpike ? hop.jitterMs : nil
                ))
            }
            prevAvg = avg
        }

        return (hops, RouteDiagnosis(
            bottleneck: .healthy,
            severity: .good,
            firstProblemTTL: nil,
            lossPct: destHop?.lossPct ?? 0,
            latencyJumpMs: nil,
            jitterMs: destHop?.jitterMs
        ))
    }

    private static func bottleneckForHop(_ hop: HopStats, targetIP: String) -> RouteBottleneck {
        switch hop.role {
        case .router: return .router(hop: hop.ttl, ip: hop.ip)
        case .isp: return .isp(hop: hop.ttl, ip: hop.ip)
        case .transit, .unknown: return .transit(hop: hop.ttl, ip: hop.ip)
        case .target: return .target(ip: hop.ip ?? targetIP)
        }
    }

    public static func formatTextReport(
        channelName: String,
        interface: String,
        targetHost: String,
        targetIP: String,
        hops: [HopStats],
        diagnosis: RouteDiagnosis?,
        l10n: L10n
    ) -> String {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var lines = [
            "LinkPulse Route Diagnostics (\(stamp))",
            "Channel: \(channelName) (\(interface))",
            "Target: \(targetHost) (\(targetIP))"
        ]
        if let diagnosis = diagnosis {
            lines.append("Verdict: \(diagnosis.headline(l10n))")
            lines.append("Detail: \(diagnosis.detail(l10n))")
        }
        lines.append("")
        lines.append("TTL  Role      IP               Loss    Avg      Max      Note")
        for hop in hops {
            let ttlStr = String(format: "%-4d", hop.ttl)
            let roleStr = hop.role.label(l10n).padding(toLength: 9, withPad: " ", startingAt: 0)
            let ipStr = (hop.ip ?? "*").padding(toLength: 16, withPad: " ", startingAt: 0)
            let lossStr = String(format: "%4.0f%%", hop.lossPct).padding(toLength: 7, withPad: " ", startingAt: 0)
            let avgStr = hop.avgMs.map { String(format: "%5.1fms", $0) } ?? "   —   "
            let maxStr = hop.maxMs.map { String(format: "%5.1fms", $0) } ?? "   —   "
            let note = hop.rateLimited ? "ICMP rate-limit" : ""
            lines.append("\(ttlStr) \(roleStr) \(ipStr) \(lossStr) \(avgStr)  \(maxStr)  \(note)")
        }
        return lines.joined(separator: "\n")
    }
}

@MainActor
public final class RouteTraceController: ObservableObject {
    public enum Phase: Equatable {
        case idle
        case resolving
        case discovering
        case probing(round: Int, total: Int)
        case completed
        case failed(String)
    }

    @Published public private(set) var hops: [HopStats] = []
    @Published public private(set) var diagnosis: RouteDiagnosis?
    @Published public private(set) var isRunning = false
    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var resolvedTargetIP: String?

    public let totalRounds = 10
    private var traceTask: Task<Void, Never>?

    public init() {}

    public func start(
        interface: String,
        channelName: String,
        gateway: String?,
        targetHost: String,
        l10n: L10n
    ) {
        stop()
        let cleanHost = RouteTracer.sanitizedHost(targetHost)
        hops = []
        diagnosis = nil
        resolvedTargetIP = nil
        isRunning = true
        phase = .resolving

        traceTask = Task { [weak self] in
            guard let self = self else { return }
            guard let targetIP = await RouteTracer.resolveIPv4(cleanHost) else {
                if !Task.isCancelled {
                    self.phase = .failed(l10n.t("Could not resolve \(cleanHost)", "Не удалось определить IP-адрес для \(cleanHost)"))
                    self.isRunning = false
                }
                return
            }
            guard !Task.isCancelled else { return }
            self.resolvedTargetIP = targetIP
            self.phase = .discovering

            // Phase 1: Discover hops 1...16 in parallel.
            let discoveredReplies: [Int: TTLProbeReply] = await withTaskGroup(of: (Int, TTLProbeReply).self) { group in
                for ttl in 1...16 {
                    group.addTask {
                        let res = await ShellRunner.run(
                            executable: "/sbin/ping",
                            arguments: ["-n", "-b", interface, "-m", "\(ttl)", "-c", "1", "-W", "1000", targetIP],
                            timeout: 2.0
                        )
                        return (ttl, RouteTracer.parseTTLProbeOutput(res.stdout, targetIP: targetIP))
                    }
                }
                var map: [Int: TTLProbeReply] = [:]
                for await (ttl, reply) in group {
                    map[ttl] = reply
                }
                return map
            }

            guard !Task.isCancelled else { return }

            var destTTL: Int?
            var lastRespondingTTL = 0
            for ttl in 1...16 {
                switch discoveredReplies[ttl] ?? .timeout {
                case .destination:
                    if destTTL == nil { destTTL = ttl }
                    lastRespondingTTL = ttl
                case .intermediate:
                    lastRespondingTTL = ttl
                case .timeout:
                    break
                }
            }

            let maxTTL: Int
            if let d = destTTL {
                maxTTL = d
            } else if lastRespondingTTL > 0 {
                maxTTL = min(16, lastRespondingTTL + 1)
            } else {
                maxTTL = 3
            }

            var currentHops: [HopStats] = []
            var samplesByTTL: [Int: [Double]] = [:]
            for ttl in 1...maxTTL {
                let reply = discoveredReplies[ttl] ?? .timeout
                switch reply {
                case .intermediate(let ip):
                    let role = RouteTracer.classifyRole(ttl: ttl, ip: ip, gateway: gateway, isTarget: false)
                    currentHops.append(HopStats(ttl: ttl, ip: ip, role: role))
                case .destination(let ip, let rtt):
                    let role = RouteTracer.classifyRole(ttl: ttl, ip: ip, gateway: gateway, isTarget: true)
                    var hop = HopStats(ttl: ttl, ip: ip, role: role, sent: 1, received: rtt != nil ? 1 : 0, lastMs: rtt, minMs: rtt, avgMs: rtt, maxMs: rtt, jitterMs: 0)
                    if let rtt = rtt { samplesByTTL[ttl] = [rtt] }
                    hop.sent = 1
                    currentHops.append(hop)
                case .timeout:
                    let role = RouteTracer.classifyRole(ttl: ttl, ip: nil, gateway: gateway, isTarget: false)
                    currentHops.append(HopStats(ttl: ttl, ip: nil, role: role, sent: 1, received: 0))
                }
            }

            let initialDiag = RouteTracer.diagnose(hops: currentHops, targetIP: targetIP)
            self.hops = initialDiag.hops
            self.diagnosis = initialDiag.diagnosis

            // Phase 2: 10 parallel rounds across discovered hop IPs.
            let targets = currentHops.compactMap { hop -> (Int, String)? in
                guard let ip = hop.ip else { return nil }
                return (hop.ttl, ip)
            }

            for round in 1...self.totalRounds {
                guard !Task.isCancelled else { break }
                self.phase = .probing(round: round, total: self.totalRounds)

                let roundResults: [Int: Double?] = await withTaskGroup(of: (Int, Double?).self) { group in
                    for (ttl, ip) in targets {
                        group.addTask {
                            let res = await ShellRunner.run(
                                executable: "/sbin/ping",
                                arguments: ["-n", "-b", interface, "-c", "1", "-W", "900", ip],
                                timeout: 1.8
                            )
                            return (ttl, RouteTracer.parseSinglePingRTT(res.stdout))
                        }
                    }
                    var map: [Int: Double?] = [:]
                    for await (ttl, rtt) in group {
                        map[ttl] = rtt
                    }
                    return map
                }

                guard !Task.isCancelled else { break }

                for idx in currentHops.indices {
                    let ttl = currentHops[idx].ttl
                    if currentHops[idx].ip == nil {
                        currentHops[idx].sent += 1
                        continue
                    }
                    currentHops[idx].sent += 1
                    if let rtt = roundResults[ttl] ?? nil {
                        currentHops[idx].received += 1
                        currentHops[idx].lastMs = rtt
                        var list = samplesByTTL[ttl] ?? []
                        list.append(rtt)
                        samplesByTTL[ttl] = list
                        currentHops[idx].minMs = list.min()
                        currentHops[idx].maxMs = list.max()
                        currentHops[idx].avgMs = list.reduce(0, +) / Double(list.count)
                        if list.count >= 2 {
                            var diffs = 0.0
                            for k in 1..<list.count {
                                diffs += abs(list[k] - list[k - 1])
                            }
                            currentHops[idx].jitterMs = diffs / Double(list.count - 1)
                        } else {
                            currentHops[idx].jitterMs = 0
                        }
                    }
                }

                let analyzed = RouteTracer.diagnose(hops: currentHops, targetIP: targetIP)
                currentHops = analyzed.hops
                self.hops = analyzed.hops
                self.diagnosis = analyzed.diagnosis

                if round < self.totalRounds {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }

            if !Task.isCancelled {
                self.phase = .completed
                self.isRunning = false
            }
        }
    }

    public func stop() {
        traceTask?.cancel()
        traceTask = nil
        isRunning = false
        if case .discovering = phase { phase = .idle }
        if case .resolving = phase { phase = .idle }
        if case .probing = phase { phase = .completed }
    }
}
