import Foundation
import Network
import Darwin

public struct PingStats: Equatable {
    public let transmitted: Int
    public let received: Int
    public let packetLossPct: Double
    public let minMs: Double?
    public let avgMs: Double?
    public let maxMs: Double?
    public let jitterMs: Double?
}

public struct HealthProbeResult: Equatable {
    public let interfaceName: String
    public let ping: PingStats
    public let httpOK: Bool
    public let ttfbMs: Double?
}

public struct SpeedProbeResult: Equatable {
    public let interfaceName: String
    public let speedMbps: Double?
    public let bytesDownloaded: Double
    var failure: SpeedFailure? = nil
    public var uploadMbps: Double? = nil
    public var bytesUploaded: Double = 0
    var uploadFailure: SpeedFailure? = nil
}

protocol ChannelProbing: Sendable {
    func probeHealth(interface: String, targetHost: String, packetCount: Int) async -> HealthProbeResult
    func probeSpeed(interface: String, sizeKB: Int) async -> SpeedProbeResult
}

public actor InterfaceProber: ChannelProbing {
    private var cachedCloudflareSpeedIP: [String: (ip: String, expiresAt: Date)] = [:]
    private let fallbackCloudflareIP = "162.159.140.220"

    public init() {}

    public func probeHealth(
        interface: String,
        targetHost: String = "1.1.1.1",
        packetCount: Int = 4
    ) async -> HealthProbeResult {
        let safeHost = Self.sanitizedPingHost(targetHost)
        let safeCount = max(2, min(10, packetCount))
        let pingTimeout = Double(safeCount) * 0.25 + 2.0

        async let pingTask = ShellRunner.run(
            executable: "/sbin/ping",
            arguments: ["-n", "-b", interface, "-c", "\(safeCount)", "-i", "0.25", "-W", "1200", safeHost],
            timeout: pingTimeout
        )
        async let web = checkHTTPS(interface)
        let (pingRes, curlStats) = await (pingTask, web)
        let pingStats = Self.parsePingOutput(pingRes.stdout)
        return HealthProbeResult(
            interfaceName: interface,
            ping: pingStats,
            httpOK: curlStats.httpOK,
            ttfbMs: curlStats.ttfbMs
        )
    }

    private lazy var paths: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "LinkPulse.paths", qos: .utility))
        return monitor
    }()

    private func checkHTTPS(_ interface: String) async -> (httpOK: Bool, ttfbMs: Double?) {
        if let device = paths.currentPath.availableInterfaces.first(where: { $0.name == interface }) {
            let request = BoundHTTPS(device)
            if let ms = await request.measure() { return (true, ms) }
        } else {
            // Some USB bridges are not advertised by NWPathMonitor.
            let result = await ShellRunner.run(executable: "/usr/bin/curl", arguments: [
                "-q", "--noproxy", "*", "--interface", "if!\(interface)", "-4", "-s", "-o", "/dev/null", "--max-time", "2",
                "-w", "%{http_code} %{time_starttransfer}", "https://1.1.1.1/cdn-cgi/trace"
            ], timeout: 3)
            let trace = Self.parseCurlTrace(result.stdout)
            if trace.httpOK { return trace }
        }
        guard !Task.isCancelled else { return (false, nil) }
        let fallback = await ShellRunner.run(executable: "/usr/bin/curl", arguments: [
            "-q", "--noproxy", "*", "--interface", "if!\(interface)", "-4", "-s", "-o", "/dev/null",
            "--resolve", "dns.google:443:8.8.8.8", "--max-time", "2",
            "-w", "%{http_code} %{time_starttransfer}", "https://dns.google/resolve?name=example.com&type=A"
        ], timeout: 3)
        return Self.parseCurlTrace(fallback.stdout)
    }

    nonisolated public static func uploadSizeKB(_ sizeKB: Int) -> Int {
        min(256, max(64, sizeKB))
    }

    public func probeSpeed(interface: String, sizeKB: Int = 512) async -> SpeedProbeResult {
        let invalid = SpeedProbeResult(interfaceName: interface, speedMbps: nil,
                                       bytesDownloaded: 0, failure: .invalid, uploadFailure: .invalid)
        guard let ip = NetworkDiscovery.activeIPv4Addresses()[interface], !Task.isCancelled else { return invalid }
        let resolvedIP = await resolveSpeedHostViaDoH(interface: interface)
        let downloadBytes = max(64, min(4096, sizeKB)) * 1024
        let uploadBytes = Self.uploadSizeKB(sizeKB) * 1024

        // Never let one direction compete with the other, or report a measurement
        // for the original network if Wi-Fi changed during this pair of probes.
        func transfer(_ bytes: Int, uploadFile: URL? = nil) async -> (bytes: Double, speedMbps: Double?, failure: SpeedFailure?) {
            guard !Task.isCancelled, NetworkDiscovery.activeIPv4Addresses()[interface] == ip else {
                return (0, nil, .invalid)
            }
            let seconds = bytes >= 1_048_576 ? 12 : 8
            let counter = uploadFile == nil ? "%{size_download}" : "%{size_upload}"
            var args = [
                "-q", "--noproxy", "*", "--interface", "if!\(interface)", "-4", "-s", "-o", "/dev/null",
                "--max-time", String(seconds), "--max-filesize", String(bytes),
                "--resolve", "speed.cloudflare.com:443:\(resolvedIP)",
                "-w", "%{http_code} \(counter) %{time_pretransfer} %{time_total} %{local_ip}"
            ]
            if let file = uploadFile {
                args += ["-H", "Content-Type: application/octet-stream", "-H", "Expect:",
                         "--data-binary", "@\(file.path)", "https://speed.cloudflare.com/__up"]
            } else {
                args += ["https://speed.cloudflare.com/__down?bytes=\(bytes)"]
            }
            let result = await ShellRunner.run(executable: "/usr/bin/curl", arguments: args,
                                               timeout: Double(seconds) + 1.5)
            return Self.parseTransfer(result, expectedBytes: bytes, expectedIP: ip)
        }

        let down = await transfer(downloadBytes)
        var result = SpeedProbeResult(interfaceName: interface, speedMbps: down.speedMbps,
                                      bytesDownloaded: down.bytes, failure: down.failure, uploadFailure: .invalid)
        guard !Task.isCancelled else { return result }
        do {
            let file = try Self.makeUploadPayload(sizeKB: sizeKB)
            defer { try? FileManager.default.removeItem(at: file) }
            let up = await transfer(uploadBytes, uploadFile: file)
            result.uploadMbps = up.speedMbps
            result.uploadFailure = up.failure
            result.bytesUploaded = up.bytes
        } catch {
            // A local file error is not evidence that the upstream is slow.
            result.uploadFailure = .invalid
        }
        guard NetworkDiscovery.activeIPv4Addresses()[interface] == ip else {
            return SpeedProbeResult(interfaceName: interface, speedMbps: nil, bytesDownloaded: down.bytes,
                                    failure: .invalid, bytesUploaded: result.bytesUploaded, uploadFailure: .invalid)
        }
        return result
    }

    // This is the only file ever supplied to curl. No user data is read.
    nonisolated static func makeUploadPayload(sizeKB: Int) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("LinkPulse-\(UUID().uuidString).bin")
        var payload = Data(count: uploadSizeKB(sizeKB) * 1024)
        payload.withUnsafeMutableBytes { raw in
            if let pointer = raw.baseAddress { arc4random_buf(pointer, raw.count) }
        }
        try payload.write(to: file, options: .withoutOverwriting)
        return file
    }

    // Measure through the server's acknowledgement, excluding TLS setup. For an
    // upload, socket write completion alone could just measure the OS send buffer.
    nonisolated static func parseTransfer(_ command: CommandResult, expectedBytes: Int, expectedIP: String)
        -> (bytes: Double, speedMbps: Double?, failure: SpeedFailure?) {
        let parts = command.stdout.split(whereSeparator: { $0.isWhitespace })
        let timeout = command.timedOut || command.exitCode == 28
        let reported = parts.count >= 2 ? Metric.valid(Double(parts[1]), max: 100_000_000) : nil
        // Account for partial transfers, conservatively reserving the payload
        // if the watchdog had to kill curl before it printed its counters.
        let bytes = reported ?? (timeout ? Double(expectedBytes) : 0)
        if timeout { return (bytes, nil, .timeout) }
        if command.exitCode != 0 { return (bytes, nil, .transport(command.exitCode)) }
        guard let code = parts.first.flatMap({ Int($0) }) else { return (bytes, nil, .invalid) }
        guard (200...299).contains(code) else { return (bytes, nil, .http(code)) }
        guard parts.count == 5, parts[4] == expectedIP, bytes > 0, bytes == Double(expectedBytes),
              let start = Metric.valid(Double(parts[2].replacingOccurrences(of: ",", with: "."))),
              let end = Metric.valid(Double(parts[3].replacingOccurrences(of: ",", with: "."))),
              end > start, let rate = Metric.valid(bytes * 8 / (end - start) / 1_000_000), rate > 0 else {
            return (bytes, nil, .invalid)
        }
        return (bytes, rate, nil)
    }

    nonisolated private static func sanitizedPingHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return "1.1.1.1" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard trimmed.rangeOfCharacter(from: allowed.inverted) == nil else { return "1.1.1.1" }
        return trimmed
    }

    private func resolveSpeedHostViaDoH(interface: String) async -> String {
        if let cached = cachedCloudflareSpeedIP[interface], cached.expiresAt > Date() {
            return cached.ip
        }

        let res = await ShellRunner.run(
            executable: "/usr/bin/curl",
            arguments: [
                "-q", "--noproxy", "*", "--interface", "if!\(interface)",
                "-4",
                "-s",
                "--max-time", "3",
                "-H", "Accept: application/dns-json",
                "https://1.1.1.1/dns-query?name=speed.cloudflare.com&type=A"
            ],
            timeout: 4.0
        )

        if res.exitCode == 0, let data = res.stdout.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let answers = json["Answer"] as? [[String: Any]] {
            for ans in answers {
                if let type = ans["type"] as? Int, type == 1,
                   let ip = ans["data"] as? String, IPv4Address(ip) != nil {
                    cachedCloudflareSpeedIP[interface] = (ip, Date().addingTimeInterval(600))
                    return ip
                }
            }
        }

        return fallbackCloudflareIP
    }

    // MARK: - Pure Parsers & Scoring (Unit-Testable)

    nonisolated public static func parsePingOutput(_ output: String) -> PingStats {
        var transmitted = 0
        var received = 0
        var lossPct = 100.0
        var minMs: Double?
        var avgMs: Double?
        var maxMs: Double?
        var jitterMs: Double?

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("packets transmitted") {
                // Example: "4 packets transmitted, 4 packets received, 0.0% packet loss"
                let parts = line.components(separatedBy: ",")
                if parts.count >= 3 {
                    if let tx = Int(parts[0].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) {
                        transmitted = tx
                    }
                    if let rx = Int(parts[1].components(separatedBy: CharacterSet.decimalDigits.inverted).joined()) {
                        received = rx
                    }
                    let lossStr = parts[2]
                        .replacingOccurrences(of: "packet loss", with: "")
                        .replacingOccurrences(of: "%", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if let loss = Metric.valid(Double(lossStr), max: 100) {
                        lossPct = loss
                    }
                }
            } else if line.hasPrefix("round-trip min/avg/max/stddev =") {
                // Example: "round-trip min/avg/max/stddev = 28.551/57.895/241.717/61.756 ms"
                let rhs = line.replacingOccurrences(of: "round-trip min/avg/max/stddev =", with: "")
                    .replacingOccurrences(of: "ms", with: "")
                    .trimmingCharacters(in: .whitespaces)
                let nums = rhs.split(separator: "/", omittingEmptySubsequences: false).map { Metric.valid(Double($0)) }
                if nums.count != 4 || nums.contains(where: { $0 == nil }) { Diagnostics.shared.log("invalid ping metric") }
                if nums.count == 4 {
                    minMs = nums[0]
                    avgMs = nums[1]
                    maxMs = nums[2]
                    jitterMs = nums[3]
                }
            }
        }

        return PingStats(
            transmitted: transmitted,
            received: received,
            packetLossPct: lossPct,
            minMs: minMs,
            avgMs: avgMs,
            maxMs: maxMs,
            jitterMs: jitterMs
        )
    }

    nonisolated public static func parseCurlTrace(_ output: String) -> (httpOK: Bool, ttfbMs: Double?) {
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard parts.count >= 2,
              let code = Int(parts[0]),
              let ttfbSec = Double(parts[1].replacingOccurrences(of: ",", with: ".")) else {
            return (false, nil)
        }
        let ok = (200...299).contains(code)
        return (ok, ok ? Metric.valid(ttfbSec * 1000.0) : nil)
    }

    nonisolated public static func parseCurlSpeed(_ output: String) -> (httpOK: Bool, bytes: Double, speedMbps: Double?) {
        let parts = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard parts.count >= 4,
              let code = Int(parts[0]),
              let bytes = Metric.valid(Double(parts[1]), max: 100_000_000),
              let bytesPerSec = Double(parts[2].replacingOccurrences(of: ",", with: ".")) else {
            return (false, 0, nil)
        }
        let ok = (200...299).contains(code) && bytes > 0 && bytesPerSec > 0
        let mbps = ok ? Metric.valid((bytesPerSec * 8.0) / 1_000_000.0) : nil
        return (ok, bytes, mbps)
    }

    nonisolated public static func computeHealthScore(
        avgPingMs: Double?,
        jitterMs: Double?,
        packetLossPct: Double,
        httpOK: Bool,
        speedMbps: Double?,
        ttfbMs: Double? = nil
    ) -> Int {
        breakdown(avgPingMs: avgPingMs, jitterMs: jitterMs, packetLossPct: packetLossPct,
                  httpOK: httpOK, speedMbps: speedMbps, ttfbMs: ttfbMs).score
    }

    struct Breakdown {
        let score: Int
        let base, loss, delay, jitter, https: Double
    }

    nonisolated static func breakdown(
        avgPingMs: Double?,
        jitterMs: Double?,
        packetLossPct: Double,
        httpOK: Bool,
        speedMbps: Double?,
        ttfbMs: Double? = nil
    ) -> Breakdown {
        let avgPingMs = Metric.valid(avgPingMs)
        let jitterMs = Metric.valid(jitterMs)
        let ttfbMs = Metric.valid(ttfbMs)
        let packetLossPct = Metric.valid(packetLossPct, max: 100) ?? 100
        if !httpOK && (packetLossPct >= 99.9 || avgPingMs == nil) {
            return Breakdown(score: 0, base: 0, loss: 0, delay: 0, jitter: 0, https: 0)
        }

        var baseScore: Double
        if let speed = Metric.valid(speedMbps), speed > 0 {
            // Logarithmic curve: 0.25 Mbps -> ~20, 1 Mbps -> ~45, 5 Mbps -> ~74, 20+ Mbps -> ~95
            let clamped = max(0.05, min(speed, 100.0))
            baseScore = 45.0 + 38.0 * log10(clamped)
            baseScore = max(12.0, min(98.0, baseScore))
        } else if httpOK {
            // A provisional estimate is capped below high-throughput measured links.
            baseScore = 80 - min(20, (ttfbMs ?? 300) / 40)
        } else {
            baseScore = 35.0
        }

        let noICMP = httpOK && avgPingMs == nil && packetLossPct >= 99.9
        let lossPenalty = noICMP ? 0 : packetLossPct * 2.5
        let pingPenalty: Double = {
            guard let ping = avgPingMs else { return min(20, (ttfbMs ?? 300) / 30) }
            if ping <= 60 { return 0.0 }
            return min(25.0, (ping - 60.0) / 12.0)
        }()
        let jitterPenalty: Double = {
            guard let jitter = jitterMs else { return 0.0 }
            if jitter <= 20 { return 0.0 }
            return min(15.0, (jitter - 20.0) / 8.0)
        }()
        let httpPenalty = httpOK ? 0.0 : 25.0

        var raw = baseScore - lossPenalty - pingPenalty - jitterPenalty - httpPenalty
        if !httpOK && avgPingMs != nil && packetLossPct < 50.0 {
            raw = max(10.0, raw)
        }
        let score = Metric.rounded(max(httpOK ? 1 : 0, min(100, raw.rounded())))
        return Breakdown(score: score, base: baseScore, loss: lossPenalty,
                         delay: pingPenalty, jitter: jitterPenalty, https: httpPenalty)
    }

    nonisolated public static func classifyStatus(score: Int, httpOK: Bool, packetLossPct: Double, avgPingMs: Double? = 0) -> ChannelStatus {
        if (!httpOK && packetLossPct >= 99.9) || (!httpOK && avgPingMs == nil) {
            return .offline
        }
        if !httpOK || (avgPingMs != nil && packetLossPct >= 10.0) || score < 45 {
            return .degraded
        }
        return .healthy
    }
}

// Each request owns a serial queue. Timeout, cancellation and callbacks all
// finish on that queue so a late TLS callback cannot resume a second time.
private final class BoundHTTPS: @unchecked Sendable {
    private let queue = DispatchQueue(label: "LinkPulse.https", qos: .utility)
    private let connection: NWConnection
    private var pending: CheckedContinuation<Double?, Never>?
    private var cancelled = false
    private var started = DispatchTime.now()
    private var prefix = Data()

    init(_ device: NWInterface) {
        let parameters = NWParameters.tls
        parameters.requiredInterface = device
        connection = NWConnection(host: "1.1.1.1", port: 443, using: parameters)
    }

    func measure() async -> Double? {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                queue.async {
                    self.pending = continuation
                    guard !self.cancelled else { self.finish(false); return }
                    self.started = .now()
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready:
                            let request = "GET /cdn-cgi/trace HTTP/1.1\r\nHost: 1.1.1.1\r\nConnection: close\r\n\r\n"
                            self.connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                                if error != nil { self.finish(false) } else { self.readStatus() }
                            })
                        case .failed, .cancelled: self.finish(false)
                        default: break
                        }
                    }
                    self.connection.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.finish(false) }
                }
            }
        }, onCancel: {
            self.queue.async {
                self.cancelled = true
                self.finish(false)
            }
        })
    }

    private func readStatus() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 512) { data, _, done, error in
            if let bytes = data { self.prefix.append(bytes) }
            if let end = self.prefix.firstIndex(of: 10) {
                let line = String(decoding: self.prefix[..<end], as: UTF8.self)
                self.finish(line.hasPrefix("HTTP/1.1 200 ") || line.hasPrefix("HTTP/1.0 200 "))
            } else if error != nil || done || self.prefix.count >= 512 {
                self.finish(false)
            } else {
                self.readStatus()
            }
        }
    }

    private func finish(_ ok: Bool) {
        guard let continuation = pending else { return }
        pending = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds
        continuation.resume(returning: ok ? Double(elapsed) / 1_000_000 : nil)
    }
}
