import Foundation

private final class SimulatedPhone: NSObject {
    @objc let deviceIdentifier: String
    @objc let deviceName = "Test iPhone"
    init(_ id: String) { deviceIdentifier = id }
}

private final class SimulatedSession: NSObject {
    @objc weak var delegate: NSObject?
    @objc func startBrowsing() {
        let devices = [SimulatedPhone("first"), SimulatedPhone("second"),
                       SimulatedPhone("first"), SimulatedPhone("")]
        (delegate as? InstantHotspot)?.receive(self, found: devices)
    }
    @objc func stopBrowsing() {}
    @objc(enableHotspotForDevice:withCompletionHandler:)
    func enable(_ device: NSObject, reply: @escaping SharingBridge.Reply) {
        let id = (device as? SimulatedPhone)?.deviceIdentifier
        reply(id as NSString?, "test-value" as NSString, nil, nil)
    }
}

// Exercises the native callback signatures without loading Sharing, scanning
// nearby devices, requesting permissions or changing network configuration.
@MainActor
func runHotspotAdapterTests() async {
    let unavailable = InstantHotspot(provider: { NSObject.self })
    unavailable.start()
    expect(!unavailable.isAvailable, "A session missing required selectors is rejected")
    let adapter = InstantHotspot(provider: { SimulatedSession.self })
    expect(adapter.isAvailable, "A compatible Instant Hotspot session is recognized")
    guard adapter.isAvailable else { return }
    adapter.start()
    try? await Task.sleep(nanoseconds: 20_000_000)
    expect(adapter.devices.count == 2 && Set(adapter.devices.map(\.id)) == ["first", "second"],
           "Use exact device IDs, even when two phones have the same display name")
    let callback: String? = await withCheckedContinuation { result in
        SharingBridge.wake(SimulatedPhone("second"), on: SimulatedSession()) { id, _ in
            result.resume(returning: id)
        }
    }
    expect(callback == "second", "A wake request reaches the selected handset")
    adapter.stop()
    adapter.start()
    adapter.stop()
    try? await Task.sleep(nanoseconds: 20_000_000)
    expect(adapter.devices.isEmpty, "A stopped browser ignores queued discovery callbacks")
    let cancelled = Task { @MainActor in
        do { _ = try await adapter.joinPhone(id: "first"); return false }
        catch is CancellationError { return true }
        catch { return false }
    }
    cancelled.cancel()
    let result = await cancelled.value
    expect(result && !adapter.isJoining, "Cancellation prevents a pending wireless join")
}
