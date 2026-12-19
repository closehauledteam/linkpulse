import Foundation

func testUploadProbes() {
    func parse(_ text: String, _ exitCode: Int32 = 0, _ timedOut: Bool = false)
        -> (bytes: Double, speedMbps: Double?, failure: SpeedFailure?) {
        let result = CommandResult(exitCode: exitCode, stdout: text, stderr: "", timedOut: timedOut)
        return InterfaceProber.parseTransfer(result, expectedBytes: 262_144, expectedIP: "192.0.2.1")
    }

    let complete = parse("200 262144 0.050 0.550 192.0.2.1")
    expect(complete.bytes == 262_144 && complete.speedMbps == 4.194304 && complete.failure == nil,
           "upload rate excludes TLS setup and includes waiting for the server acknowledgement")
    expect(parse("200 262144 0,050 0,550 192.0.2.1").speedMbps == 4.194304, "localized transfer times")
    expect(parse("200 262144 0 0 192.0.2.1").failure == .invalid, "zero transfer duration rejected")
    expect(parse("200 262144 0.1 0.7 192.0.2.2").failure == .invalid, "wrong local address rejected")
    expect(parse("403 262144 0.1 0.7 192.0.2.1").failure == .http(403), "HTTP rejection is not a slow upload")
    expect(parse("200 10 0.1 0.7 192.0.2.1").failure == .invalid, "truncated payload rejected")
    expect(parse("200 262144 0.1 0.7 192.0.2.1", 45).failure == .transport(45), "transport failure wins over HTTP")
    expect(parse("000 112 0 1 192.0.2.1", 28).bytes == 112, "partial transfer counted on timeout")
    expect(parse("", -2, true).bytes == 262_144, "watchdog timeout reserves payload against budget")
    expect(parse("", -2, true).failure == .timeout, "watchdog timeout is not a zero speed")
    expect(parse("200 262144 0.1 nan 192.0.2.1").failure == .invalid, "non-finite transfer time rejected")
    expect(parse("200 262144 -0.1 0.5 192.0.2.1").failure == .invalid, "negative time rejected")
    expect(parse("200 262144 0.10 0.02 192.0.2.1").failure == .invalid, "out-of-order timestamps rejected")
    expect(parse("").failure == .invalid, "empty transfer result rejected")

    expect(InterfaceProber.uploadSizeKB(0) == 64, "upload has a lower size bound")
    expect(InterfaceProber.uploadSizeKB(512) == 256, "upload is capped independently of download")
    expect(InterfaceProber.uploadSizeKB(128) == 128, "upload respects smaller probes")
    do {
        let url = try InterfaceProber.makeUploadPayload(sizeKB: 512)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = try Data(contentsOf: url)
        expect(data.count == 256 * 1024 && Set(data).count > 200, "synthetic payload length and byte variety")
    } catch {
        expect(false, "could not generate synthetic upload payload")
    }
}
