import Foundation

private enum ServiceNameScenario: CaseIterable {
    case stored, localized, manualChange, timeout, denied, offlineRemoved
}

@MainActor
func testServiceNames() async {
    for scenario in ServiceNameScenario.allCases {
        let suite = "LinkPulse.ServiceNames.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        func entry(_ name: String, _ stored: String?, _ device: String, enabled: Bool = true) -> NetworkServiceEntry {
            var service = NetworkServiceEntry(index: 1, name: name, hardwarePort: name,
                                              device: device, isEnabled: enabled)
            service.storedName = stored
            return service
        }
        let dock = entry("Dock", nil, "en19")
        let wifi = entry("Сеть офиса", "Office Wireless", "en14")
        let disabled = entry("Отключено", "Inactive connection", "", enabled: false)
        let usb = entry("Телефон", "Mobile adapter", "en22")
        let initial = [dock, wifi, disabled, usb]
        let switched = [usb, dock, wifi, disabled]
        let manual = [wifi, dock, disabled, usb]
        if scenario == .stored {
            func subset(_ list: String) -> (names: [String], keys: Set<String>)? {
                RouteSwitcher.commandSubset(list, ordered: switched, active: [usb.device, wifi.device])
            }
            let listed = subset("An asterisk (*) denotes that a network service is disabled.\nOffice Wireless\n*Inactive connection\nТелефон\n")
            expect(listed?.names == ["Телефон", "Office Wireless", "Inactive connection"],
                   "A shorter command list can mix stored and display names and include disabled services")
            let placed = RouteSwitcher.keepingUnlistedSlots(initial.map(\.name), switched.map(\.name),
                listed: listed?.keys ?? [])
            expect(placed == [dock.name, usb.name, wifi.name, disabled.name] &&
                   RouteSwitcher.keepingUnlistedSlots(placed, initial.map(\.name), listed: listed?.keys ?? []) == initial.map(\.name),
                   "Retain the hidden service slot in the journal and put the original order back")
            expect(subset("Dock\nOffice Wireless") == nil && subset("Телефон\n*Office Wireless") == nil,
                   "Never skip an active interface or accept a stale disabled flag")
            expect(subset("Телефон\nOffice Wireless\nMobile adapter") == nil &&
                   subset("Телефон\nOffice Wireless\nUnknown") == nil,
                   "Reject conflicting aliases and unrecognized services")
        }
        func stored(_ entries: [NetworkServiceEntry]) -> [String] {
            entries.map { $0.storedName ?? $0.name }
        }
        var current = initial
        var writes: [[String]] = []
        var unexpected = false
        let route = RouteSwitcher(settingsStore: store, services: { current }, run: { executable, args, _ in
            func response(_ code: Int32 = 0, out: String = "", err: String = "", timeout: Bool = false) -> CommandResult {
                CommandResult(exitCode: code, stdout: out, stderr: err, timedOut: timeout)
            }
            if executable == "/usr/sbin/netstat" {
                let active = current.first?.device == usb.device ? usb.device : wifi.device
                return response(out: "default 192.0.2.1 UGScg " + active)
            }
            if executable == "/usr/bin/sudo", args.contains("-l") { return response() }
            if executable == "/usr/sbin/networksetup", args == ["-listallnetworkservices"], scenario == .offlineRemoved {
                return response(out: "Office Wireless\n*Inactive connection\nMobile adapter\n")
            }
            guard executable == "/usr/bin/sudo",
                  args.starts(with: ["-n", "/usr/sbin/networksetup", "-ordernetworkservices"]) else {
                unexpected = true
                return response(1)
            }
            let names = Array(args.dropFirst(3))
            writes.append(names)
            let rejected = "Mobile adapter is not a recognized network service."
            switch scenario {
            case .offlineRemoved:
                if names.count == 4 { return response(4, out: "Wrong number of network services... No changes have been made.") }
                let requested = (current == initial ? switched : initial).filter { $0 != dock }
                guard names == stored(requested) else { unexpected = true; return response(1) }
                current = requested
                return response()
            case .manualChange:
                current = manual
                return response(4, out: rejected)
            case .timeout:
                return response(-2, out: rejected, timeout: true)
            case .denied:
                return response(1, err: "sudo: a password is required")
            case .localized where names.contains("Mobile adapter"):
                return response(4, out: rejected)
            default:
                let expected = current == initial ? switched : initial
                let accepted = scenario == .stored ? stored(expected) : expected.map(\.name)
                guard names == accepted else {
                    unexpected = true
                    return response(1)
                }
                current = expected
                return response()
            }
        })
        let phone = makeChannel(iface: usb.device, service: usb.name, kind: .iphoneUSB, isActive: false)
        let result = await route.switchTo(channel: phone)
        expect(writes.first == stored(switched), "\(scenario): prefer stored names, preserving every disabled and offline service")
        switch scenario {
        case .offlineRemoved:
            guard case .success = result else { expect(false, "Retry only the services exposed by macOS"); continue }
            expect(current == switched.filter { $0 != dock } && writes.count == 2,
                   "A successful write can leave an unplugged adapter configured but outside ServiceOrder")
            let home = makeChannel(iface: wifi.device, service: wifi.name, kind: .wifi, isActive: false, isHome: true)
            if case .success = await route.switchTo(channel: home) {
                expect(current == initial.filter { $0 != dock } && store.loadOriginalServiceOrder() == nil,
                       "Restore the relative order of every remaining service after macOS drops an offline adapter")
            } else { expect(false, "Recover after a shorter ServiceOrder") }
        case .stored, .localized:
            let expected = scenario == .stored ? [stored(switched)] : [stored(switched), switched.map(\.name)]
            guard case .success = result else {
                expect(false, "\(scenario): switch to the phone using the accepted service names")
                continue
            }
            expect(writes == expected && current == switched,
                   "\(scenario): retry with localized names only after an explicit service-name rejection")
            let home = makeChannel(iface: wifi.device, service: wifi.name, kind: .wifi, isActive: false, isHome: true)
            if case .success = await route.switchTo(channel: home) {
                expect(current == initial && store.loadOriginalServiceOrder() == nil &&
                       writes.last == (scenario == .stored ? stored(initial) : initial.map(\.name)),
                       "\(scenario): restore the exact initial order and clear the journal on return")
            } else {
                expect(false, "\(scenario): automatic return to Wi-Fi succeeds")
            }
        case .manualChange, .timeout, .denied:
            if case .success = result { expect(false, "\(scenario): a rejected order cannot succeed") }
            expect(writes.count == 1 && current == (scenario == .manualChange ? manual : initial),
                   "\(scenario): do not retry an unsafe service-order change")
        }
        expect(!unexpected, "\(scenario): no fallback gateway command or partial service order")
    }
}
