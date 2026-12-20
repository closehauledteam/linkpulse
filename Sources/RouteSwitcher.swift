import Foundation

public enum SwitchOutcome {
    case success
    case needsAuthorization
    case failed(String)
}

public final class RouteSwitcher {
    public static let sudoersPath = "/etc/sudoers.d/linkpulse"
    private let settingsStore: SettingsStore
    private let authLock = NSLock()
    private var cachedAuthorized: Bool?

    private let queue = DispatchQueue(label: "LinkPulse.routes", qos: .userInitiated)
    typealias Command = (String, [String], TimeInterval) -> CommandResult
    typealias ServiceReader = () -> [NetworkServiceEntry]?
    private let run: Command
    private let readServices: ServiceReader
    private let expectedOrder = "LinkPulse.appliedOrder"
    private let originalPrimary = "LinkPulse.originalPrimaryService"
    private let expectedGateway = "LinkPulse.appliedGateway"
    private var closing = false

    convenience init(settingsStore: SettingsStore) {
        self.init(settingsStore: settingsStore, services: NetworkDiscovery.systemServiceOrder, run: ShellRunner.runSync)
    }

    // Command-only simulations must never read the host's network services.
    convenience init(settingsStore: SettingsStore, run: @escaping Command) {
        self.init(settingsStore: settingsStore, services: {
            let result = run("/usr/sbin/networksetup", ["-listnetworkserviceorder"], 3)
            guard result.exitCode == 0 else { return nil }
            return NetworkDiscovery.parseNetworkServiceOrder(result.stdout)
        }, run: run)
    }

    init(settingsStore: SettingsStore, services: @escaping ServiceReader, run: @escaping Command) {
        self.run = run
        self.readServices = services
        self.settingsStore = settingsStore
    }

    public func isAuthorized() -> Bool {
        authLock.lock()
        let cached = cachedAuthorized
        authLock.unlock()
        if let cached = cached {
            return cached
        }
        return refreshAuthorization()
    }

    @discardableResult
    public func refreshAuthorization() -> Bool {
        // Check the existing permission using a service actually present on this Mac.
        // sudo -l only lists permission and never applies the order.
        guard let name = readServices()?.first(where: { $0.isEnabled && !$0.name.isEmpty })?.name else {
            invalidateAuthorizationCache()
            return false
        }
        let ok = run("/usr/bin/sudo", ["-n", "-l", "/usr/sbin/networksetup", "-ordernetworkservices", name], 2).exitCode == 0
        authLock.lock()
        cachedAuthorized = ok
        authLock.unlock()
        return ok
    }

    public func invalidateAuthorizationCache() {
        authLock.lock()
        cachedAuthorized = nil
        authLock.unlock()
    }

    public func installSudoersRule() async -> Bool {
        let username = NSUserName()
        let ruleLine = "\(username) ALL=(root) NOPASSWD: /usr/sbin/networksetup -ordernetworkservices *, /sbin/route -n change default *"
        let script = """
        set -e
        TMP_FILE="$(mktemp /tmp/linkpulse_sudoers.XXXXXX)"
        trap 'rm -f "$TMP_FILE"' EXIT
        cat << 'EOF' > "$TMP_FILE"
        \(ruleLine)
        EOF
        /usr/sbin/visudo -cf "$TMP_FILE"
        /usr/bin/install -m 0440 -o root -g wheel "$TMP_FILE" '\(Self.sudoersPath)'
        """

        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")

        let osa = await ShellRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", "do shell script \"\(escaped)\" with administrator privileges"],
            timeout: 60.0
        )

        if osa.exitCode != 0 {
            return false
        }
        return refreshAuthorization()
    }

    public func removeSudoersRule() async -> Bool {
        let cmd = "rm -f '\(Self.sudoersPath)'"
        let osa = await ShellRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", "do shell script \"\(cmd)\" with administrator privileges"],
            timeout: 60.0
        )
        _ = refreshAuthorization()
        return osa.exitCode == 0
    }

    private func services() -> [NetworkServiceEntry]? {
        guard let list = readServices(), !list.isEmpty,
              !list.contains(where: { $0.name.isEmpty }),
              Set(list.map(\.name)).count == list.count else { return nil }
        return list
    }

    private func route() -> (device: String, gateway: String)? {
        let result = run("/usr/sbin/netstat", ["-rn", "-f", "inet"], 3)
        guard result.exitCode == 0 else { return nil }
        let routing = NetworkDiscovery.parseRoutingGateways(result.stdout)
        guard let device = routing.defaultInterface, let gw = routing.gatewaysByInterface[device] else { return nil }
        return (device, gw)
    }

    private func verify(_ condition: () -> Bool) -> Bool {
        for index in 0..<6 {
            if index > 0 { Thread.sleep(forTimeInterval: 0.2) }
            if condition() { return true }
        }
        return false
    }

    // macOS may briefly publish the requested route while reconfiguring DHCP.
    // Require consecutive unscoped defaults, not just a single matching snapshot.
    private func stableRoute(_ interface: String) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        var matches = 0
        repeat {
            matches = route()?.device == interface ? matches + 1 : 0
            if matches == 3 { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    private func reorder(_ order: [String]) -> CommandResult {
        run("/usr/bin/sudo", ["-n", "/usr/sbin/networksetup", "-ordernetworkservices"] + order, 6)
    }

    private func changeGateway(_ gateway: String) -> CommandResult {
        run("/usr/bin/sudo", ["-n", "/sbin/route", "-n", "change", "default", gateway], 3)
    }

    func switchTo(channel: NetworkChannel) async -> SwitchOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.apply(channel))
            }
        }
    }

    // All mutations and restoration share the same serial queue, including termination.
    private func apply(_ channel: NetworkChannel) -> SwitchOutcome {
        guard !closing, isAuthorized() else { return .needsAuthorization }
        let defaults = settingsStore.defaults
        let l = L10n(lang: settingsStore.loadSettings().language)
        let unconfirmed = l.t("IPv4 route not confirmed", "Маршрут IPv4 не подтверждён")
        let result: CommandResult
        if let displayName = channel.serviceName {
            guard let list = services(), !channel.interfaceName.isEmpty else {
                return .failed(l.t("Network service unavailable", "Сетевая служба недоступна"))
            }
            // A localized name may differ from the actual service name. Only
            // use the unique enabled service associated with the probed device.
            let matches = list.filter { $0.isEnabled && $0.device == channel.interfaceName }
            guard matches.count == 1, let target = matches.first?.name,
                  !list.contains(where: { $0.name == displayName && $0.name != target }) else {
                return .failed(l.t("Network service unavailable or ambiguous", "Не удалось определить сетевую службу"))
            }
            let current = list.map(\.name)
            let saved = settingsStore.loadOriginalServiceOrder()
            let ownsOrder = defaults.stringArray(forKey: expectedOrder) == current && saved != nil
            let returning = ownsOrder && defaults.string(forKey: originalPrimary) == target &&
                saved?.count == current.count && Set(saved ?? []) == Set(current)
            // Return to the exact original order, including currently unplugged adapters.
            let next = returning ? (saved ?? current) : [target] + current.filter { $0 != target }
            if current != next {
                if !ownsOrder {
                    let active = route()?.device
                    let previous = list.filter { $0.isEnabled && !$0.device.isEmpty && $0.device == active }
                    defaults.set(previous.count == 1 ? previous.first?.name : nil, forKey: originalPrimary)
                    settingsStore.saveOriginalServiceOrder(current)
                }
                defaults.set(next, forKey: expectedOrder)
                result = reorder(next)
                guard result.exitCode == 0 else {
                    if services()?.map(\.name) == current { defaults.set(current, forKey: expectedOrder) }
                    return failure(result)
                }
            }
            if settingsStore.loadDidOverrideDefaultRoute(), route()?.device != channel.interfaceName {
                guard let gateway = channel.gateway else {
                    _ = restore()
                    return .failed(l.errNoGateway(channel.interfaceName))
                }
                let change = changeGateway(gateway)
                guard change.exitCode == 0 else {
                    _ = restore()
                    return failure(change)
                }
            }
        } else {
            guard let gateway = channel.gateway, let current = route() else { return .failed(l.errNoGateway(channel.interfaceName)) }
            if current.device == channel.interfaceName {
                return stableRoute(channel.interfaceName) ? .success : .failed(unconfirmed)
            }
            if !settingsStore.loadDidOverrideDefaultRoute() || defaults.string(forKey: expectedGateway) != current.gateway {
                settingsStore.saveOriginalDefaultGateway(current.gateway)
            }
            defaults.set(gateway, forKey: expectedGateway)
            settingsStore.saveDidOverrideDefaultRoute(true)
            result = changeGateway(gateway)
            guard result.exitCode == 0 else {
                if route()?.gateway == current.gateway { defaults.set(current.gateway, forKey: expectedGateway) }
                return failure(result)
            }
        }
        guard stableRoute(channel.interfaceName) else {
            _ = restore()
            return .failed(unconfirmed + " · " + channel.interfaceName)
        }
        if channel.serviceName != nil {
            clearGateway()
            if let original = settingsStore.loadOriginalServiceOrder(),
               original == defaults.stringArray(forKey: expectedOrder), original == services()?.map(\.name) {
                clearOrder()
            }
        }
        return .success
    }

    private func failure(_ result: CommandResult) -> SwitchOutcome {
        let text = (result.stderr + "\n" + result.stdout).lowercased()
        if text.contains("password is required") || text.contains("not allowed") {
            invalidateAuthorizationCache()
            return .needsAuthorization
        }
        // Keep command output, which can include network names, out of diagnostics.
        let l = L10n(lang: settingsStore.loadSettings().language)
        if result.timedOut {
            return .failed(l.t("Network change timed out", "Истекло время ожидания смены сети"))
        }
        if text.contains("service") || text.contains("order") {
            return .failed(l.t("macOS rejected the service order", "macOS отклонила порядок сетевых служб") +
                           " (\(result.exitCode))")
        }
        return .failed(l.t("Network command failed", "Ошибка смены сети") + " (\(result.exitCode))")
    }

    private func clearOrder() {
        settingsStore.saveOriginalServiceOrder(nil)
        settingsStore.defaults.removeObject(forKey: expectedOrder)
        settingsStore.defaults.removeObject(forKey: originalPrimary)
    }

    private func clearGateway() {
        settingsStore.saveDidOverrideDefaultRoute(false)
        settingsStore.saveOriginalDefaultGateway(nil)
        settingsStore.defaults.removeObject(forKey: expectedGateway)
    }

    @discardableResult
    func restoreOriginalOrderSync(closing: Bool = false) -> Bool {
        queue.sync {
            if closing { self.closing = true }
            return restore()
        }
    }

    func recover() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.restore()) }
        }
    }

    private func restore() -> Bool {
        let defaults = settingsStore.defaults
        if let original = settingsStore.loadOriginalServiceOrder() {
            guard isAuthorized(), let current = services()?.map(\.name) else { return false }
            let expected = defaults.stringArray(forKey: expectedOrder)
            let common = Set(current).intersection(expected ?? original)
            // Preserve manual changes and the positions of newly added services.
            if let expected = expected, current.filter(common.contains) == expected.filter(common.contains) {
                let surviving = Set(current).intersection(original)
                var iterator = original.filter(surviving.contains).makeIterator()
                let restored = current.map { surviving.contains($0) ? iterator.next() ?? $0 : $0 }
                if current != restored {
                    guard Set(restored) == Set(current), reorder(restored).exitCode == 0,
                          verify({ services()?.map(\.name) == restored }) else { return false }
                }
            }
            clearOrder()
        }
        if settingsStore.loadDidOverrideDefaultRoute() {
            guard isAuthorized(), let gateway = settingsStore.loadOriginalDefaultGateway(),
                  let current = route() else { return false }
            if current.gateway != gateway && current.gateway == defaults.string(forKey: expectedGateway) {
                guard changeGateway(gateway).exitCode == 0, verify({ route()?.gateway == gateway }) else { return false }
            }
            clearGateway()
        }
        return true
    }
}
