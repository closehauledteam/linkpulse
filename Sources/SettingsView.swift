import SwiftUI
import CoreWLAN
import ServiceManagement

// Keep the popover material visible under grouped system controls.
struct ConnectionSection<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 9, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .font(.system(size: 12))
            .controlSize(.small)
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.white.opacity(scheme == .dark ? 0.065 : 0.55))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.075), lineWidth: 0.75)
                    }
            }
    }
}

struct ConnectionTitle: View {
    let title: String
    let icon: String
    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 19, height: 20)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        }
    }
}

// Save only a complete edit. The automatic engine must not react to individual keystrokes.
struct WiFiNameField: View {
    let l: L10n
    let label: String
    let placeholder: String
    let choices: [String]
    let saved: String
    @Binding var name: String
    let canSave: Bool
    let save: () -> Void

    var body: some View {
        let changed = !name.utf8.elementsEqual(saved.utf8)
        HStack(spacing: 7) {
            TextField(placeholder, text: $name)
                .font(.system(size: 13, weight: .medium))
                .controlSize(.regular)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
                .onSubmit { if canSave { save() } }
            if changed || canSave {
                Button { name = saved } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help(l.t("Undo edit", "Отменить ввод"))
                .accessibilityLabel(l.t("Undo edit", "Отменить ввод"))
                Button(l.saveButton, action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
                    .fixedSize()
            } else if !choices.isEmpty {
                Menu {
                    ForEach(choices, id: \.self) { ssid in
                        Button {
                            name = ssid
                            save()
                        } label: {
                            if saved.utf8.elementsEqual(ssid.utf8) {
                                Label(ssid, systemImage: "checkmark")
                            } else {
                                Text(verbatim: ssid)
                            }
                        }
                    }
                } label: {
                    Text(l.t("Known networks", "Из списка"))
                }
                .fixedSize()
                .accessibilityLabel(l.t("Known Wi-Fi networks", "Известные сети Wi-Fi"))
            }
        }
    }
}

public struct SettingsView: View {
    @ObservedObject public var engine: FailoverEngine
    public let onBack: () -> Void
    @State private var homeSSIDInput: String = ""
    @State private var pingHostInput: String = ""
    @State private var knownNetworks: [String] = []
    @State private var noCurrentNetwork = false

    public init(engine: FailoverEngine, onBack: @escaping () -> Void) {
        self.engine = engine
        self.onBack = onBack
        self._homeSSIDInput = State(initialValue: engine.settings.homeWiFiSSID)
        self._pingHostInput = State(initialValue: engine.settings.pingTargetHost)
    }

    public var body: some View {
        let l = engine.l10n
        VStack(alignment: .leading, spacing: 9) {
            navigationBar(l)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    homeNetwork(l)
                    FailoverSettingsView(engine: engine, hotspot: engine.hotspot, knownNetworks: knownNetworks,
                                         homeEdited: !homeSSIDInput.utf8.elementsEqual(engine.settings.homeWiFiSSID.utf8))
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 12) {
                            secondarySettings(l)
                            networkSettings(l)
                        }
                        .padding(.top, 8)
                    } label: {
                        Text(l.t("Advanced", "Дополнительно"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                }
                .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .task(id: engine.isWiFiLocationAuthorized) {
            // Profile names only, never ask for passwords or scan the air on opening Settings.
            guard engine.isWiFiLocationAuthorized, Bundle.main.bundleURL.pathExtension == "app" else {
                knownNetworks = []
                return
            }
            let networks = await Task.detached(priority: .utility) {
                let profiles = CWWiFiClient.shared().interface()?.configuration()?.networkProfiles
                let names: [String] = profiles?.compactMap { item in
                    guard let profile = item as? CWNetworkProfile,
                          let ssid = profile.ssid, HotspotDevice.validSavedName(ssid),
                          profile.security != .none, profile.security != .WEP,
                          profile.security != .dynamicWEP else { return nil }
                    return ssid
                } ?? []
                return Set(names).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            }.value
            if !Task.isCancelled { knownNetworks = networks }
        }
    }

    private func navigationBar(_ l: L10n) -> some View {
        ZStack {
            Text(l.settingsTitle).font(.system(size: 15, weight: .semibold))
            HStack {
                Button(action: onBack) {
                    Label(l.backButton, systemImage: "chevron.left")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.accentColor)
                Spacer()
                Menu {
                    Picker(l.languageLabel, selection: $engine.settings.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label(engine.settings.language.rawValue.uppercased(), systemImage: "globe")
                        .font(.system(size: 12, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(l.languageLabel)
                .accessibilityLabel(l.languageLabel + " · " + engine.settings.language.displayName)
            }
        }
        .frame(height: 27)
    }

    private func hint(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func homeNetwork(_ l: L10n) -> some View {
        let home = engine.settings.homeWiFiSSID
        let changed = !homeSSIDInput.utf8.elementsEqual(home.utf8)
        let backup = engine.settings.backupMode == .device ? "" : engine.settings.wireless.deviceName
        return ConnectionSection {
            HStack {
                ConnectionTitle(title: l.t("Primary Wi-Fi", "Основная сеть Wi-Fi"), icon: "wifi")
                Spacer(minLength: 4)
                if !engine.canReturnHome {
                    Button(l.t("Use current Wi-Fi", "Использовать текущую")) {
                        if let ssid = engine.hotspot.currentSSID() ?? engine.channels.first(where: { $0.kind == .wifi })?.ssid,
                           HotspotDevice.validSavedName(ssid) {
                            homeSSIDInput = ssid
                            saveHomeSSID()
                        } else if !engine.isWiFiLocationAuthorized {
                            engine.requestWiFiLocationAccess()
                        } else {
                            noCurrentNetwork = true
                            engine.checkBackups()
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(engine.isSwitching)
                    .fixedSize()
                }
            }
            WiFiNameField(l: l, label: l.t("Primary Wi-Fi name", "Название основной сети"),
                          placeholder: l.t("Network name", "Название сети"),
                          choices: knownNetworks.filter { $0 != backup }, saved: home,
                          name: $homeSSIDInput, canSave: changed && validHomeInput, save: saveHomeSSID)
                .disabled(engine.isSwitching)
                .onChange(of: home) { homeSSIDInput = $0 }
                .onChange(of: homeSSIDInput) { _ in noCurrentNetwork = false }

            if !validHomeInput {
                hint(homeSSIDInput == backup
                        ? l.t("Primary and backup Wi-Fi must differ.", "Основная и резервная сети должны отличаться.")
                        : l.t("Enter a Wi-Fi name of up to 32 bytes.", "Название сети не должно превышать 32 байта."),
                     warning: true)
            } else if noCurrentNetwork {
                hint(l.t("Connect the Mac to Wi-Fi first.", "Сначала подключи Mac к сети Wi-Fi."), warning: true)
            }
            if #available(macOS 14, *), !engine.isWiFiLocationAuthorized {
                HStack(spacing: 8) {
                    hint(l.t("macOS needs Location access to identify Wi-Fi.",
                             "Для определения сети Wi-Fi нужен доступ к геолокации."))
                    Button(l.t("Allow Location", "Разрешить геолокацию")) {
                        engine.requestWiFiLocationAccess()
                    }
                    .fixedSize()
                }
            }
        }
    }

    private var validHomeInput: Bool {
        let config = engine.settings.wireless
        return homeSSIDInput.isEmpty || (HotspotDevice.validSavedName(homeSSIDInput) &&
            (engine.settings.backupMode == .device || config.deviceName != homeSSIDInput))
    }

    private func saveHomeSSID() {
        guard validHomeInput, !engine.isSwitching else { return }
        noCurrentNetwork = false
        engine.settings.homeWiFiSSID = homeSSIDInput
    }

    private func secondarySettings(_ l: L10n) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(l.t("Switching", "Выбор сети"), selection: $engine.settings.routingPolicy) {
                Text(l.t("Prefer primary Wi-Fi", "Основная сеть Wi-Fi")).tag(RoutingPolicy.preferHome)
                Text(l.t("Best quality", "Лучшее качество")).tag(RoutingPolicy.bestQuality)
                Text(l.t("Failover only", "Только при сбое")).tag(RoutingPolicy.failoverOnly)
            }
            .controlSize(.small)
            if engine.settings.backupMode != .wifi && engine.isAuthorized {
                Button(l.t("Revoke switching permission", "Отменить разрешение на переключение")) {
                    Task { await engine.removeSystemAuthorization() }
                }
                .disabled(engine.isSwitching)
                .controlSize(.small)
            }
            if engine.settings.backupMode != .device {
                Stepper(l.t("Recheck primary Wi-Fi every \(engine.settings.wireless.retryMinutes) min",
                            "Проверять основную сеть каждые \(engine.settings.wireless.retryMinutes) мин"),
                        value: $engine.settings.wireless.retryMinutes, in: 1...60)
                hint(l.t("Rechecks briefly disconnect backup Wi-Fi.",
                         "При проверке связь по запасной сети ненадолго прервётся."))
            }
            // Test payload size
            VStack(alignment: .leading, spacing: 5) {
                Text(l.t("Download test size", "Объём скачивания за тест"))
                    .font(.system(size: 12, weight: .semibold))

                Picker("", selection: Binding(
                    get: { engine.settings.speedtestSizeKB },
                    set: { engine.settings.speedtestSizeKB = $0 }
                )) {
                    Text(l.sizeKB(256)).tag(256)
                    Text(l.sizeKB(512)).tag(512)
                    Text(l.sizeKB(1024)).tag(1024)
                    Text(l.sizeKB(2048)).tag(2048)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Text(l.t("Each test also sends up to 256 KiB of sample data. Daily limits include both directions.",
                     "При каждом тесте Mac отправляет ещё до 256 КиБ пробных данных. Суточный лимит учитывает оба направления."))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker(l.t("Menu bar", "В строке меню"), selection: $engine.settings.menuMetric) {
                Text(l.t("Speed or ping", "Скорость или пинг")).tag(MenuMetric.automatic)
                Text(l.chartScore).tag(MenuMetric.score)
                Text(l.chartPing).tag(MenuMetric.latency)
                Text(l.t("Speed + ping", "Скорость и пинг")).tag(MenuMetric.combined)
                Text(l.t("Connection", "Подключение")).tag(MenuMetric.connection)
                Text(l.t("Icon only", "Только значок")).tag(MenuMetric.minimal)
            }.controlSize(.small)
            hint(l.t("If the backup is unavailable, the menu bar always shows the current connection.",
                     "Если резерв недоступен, в строке меню всегда видно название текущего подключения."))
            if engine.settings.menuMetric != .minimal && engine.settings.menuMetric != .connection {
                Toggle(l.t("Hide connection name", "Скрыть название сети"), isOn: $engine.settings.compactMenuBar)
                    .font(.system(size: 11.5))
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(10)
    }

    @ViewBuilder private func networkSettings(_ l: L10n) -> some View {
        // Presets
        VStack(alignment: .leading, spacing: 6) {
            Text(l.presetsHeader)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)

            HStack(spacing: 6) {
                presetButton(.eco, title: l.presetTitle(.eco), subtitle: l.presetEcoSub)
                presetButton(.balanced, title: l.presetTitle(.balanced), subtitle: l.presetBalancedSub)
                presetButton(.max, title: l.presetTitle(.max), subtitle: l.presetMaxSub)
            }
        }

        if #available(macOS 13, *) {
            LoginOption(l: l)
        }
        linkOptions(l)
        DiagnosticSettings(engine: engine, l: l)

        // Advanced settings
        VStack(alignment: .leading, spacing: 10) {
            Text(l.advancedHeader)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundColor(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text(l.primaryCheckIntervalLabel)
                    .font(.system(size: 12, weight: .semibold))

                Picker("", selection: Binding(
                    get: { engine.settings.pingIntervalSec },
                    set: { engine.settings.pingIntervalSec = $0 }
                )) {
                    Text(l.secFull(3)).tag(3)
                    Text(l.secFull(5)).tag(5)
                    Text(l.secFull(10)).tag(10)
                    Text(l.secFull(15)).tag(15)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 3) {
                Toggle(l.adaptiveBackupLabel, isOn: Binding(
                    get: { engine.settings.adaptiveBackupProbing },
                    set: { engine.settings.adaptiveBackupProbing = $0 }
                ))
                .font(.system(size: 11.5, weight: .medium))

                Text(l.adaptiveBackupDesc)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(l.packetsPerPingLabel)
                    .font(.system(size: 12, weight: .semibold))

                Picker("", selection: Binding(
                    get: { engine.settings.pingPacketCount },
                    set: { engine.settings.pingPacketCount = $0 }
                )) {
                    Text(l.packetsShort(2)).tag(2)
                    Text(l.packetsShort(4)).tag(4)
                    Text(l.packetsShort(6)).tag(6)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(l.pingHostLabel)
                    .font(.system(size: 12, weight: .semibold))

                HStack(spacing: 6) {
                    Button("1.1.1.1") {
                        pingHostInput = "1.1.1.1"
                        engine.settings.pingTargetHost = "1.1.1.1"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    Button("8.8.8.8") {
                        pingHostInput = "8.8.8.8"
                        engine.settings.pingTargetHost = "8.8.8.8"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    TextField("1.1.1.1", text: $pingHostInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))

                    Button(l.okButton) {
                        let trimmed = pingHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        engine.settings.pingTargetHost = trimmed.isEmpty ? "1.1.1.1" : trimmed
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(l.lossThresholdLabel)
                        .font(.system(size: 11.5))
                    Spacer()
                    Text("\(Int(engine.settings.emergencyLossThresholdPct))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                }

                Slider(
                    value: Binding(
                        get: { engine.settings.emergencyLossThresholdPct },
                        set: { engine.settings.emergencyLossThresholdPct = $0 }
                    ),
                    in: 10...50,
                    step: 5
                )
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(l.cooldownLabel)
                    .font(.system(size: 12, weight: .semibold))

                Picker("", selection: Binding(
                    get: { Int(engine.settings.antiFlapCooldownSec) },
                    set: { engine.settings.antiFlapCooldownSec = TimeInterval($0) }
                )) {
                    Text(l.secShort(15)).tag(15)
                    Text(l.secShort(30)).tag(30)
                    Text(l.secShort(45)).tag(45)
                    Text(l.secShort(60)).tag(60)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Button(l.resetDefaultsButton) {
                engine.resetSettingsToDefault()
                pingHostInput = engine.settings.pingTargetHost
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.primary.opacity(0.05))
        .cornerRadius(10)

    }

    private func linkOptions(_ l: L10n) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l.t("Connections", "Подключения")).font(.headline)
            ForEach(engine.channels) { ch in
                let policy = Binding<LinkPolicy>(
                    get: { engine.linkPolicy(for: ch) },
                    set: { engine.settings.links[ch.policyKey] = $0 }
                )
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 7) {
                        Toggle(l.t("Allow automatic selection", "Выбирать автоматически"), isOn: policy.allowAutomatic)
                        Stepper(l.t("Failover priority", "Приоритет резерва") + " · \(policy.wrappedValue.priority)",
                                value: policy.priority, in: 0...10)
                        Toggle(l.t("Scheduled speed tests", "Проверять скорость по расписанию"), isOn: policy.automaticTests)
                        Picker(l.t("Daily test limit", "Трафик тестов за день"), selection: policy.dailyMiB) {
                            Text(l.t("Unlimited", "Без ограничений")).tag(0)
                            ForEach([5, 10, 20, 50, 100, 250], id: \.self) { Text("\($0) MiB").tag($0) }
                        }
                        Text(l.t("Higher priority wins in an outage. Manual tests bypass the limit.",
                                 "При сбое выбирается сеть с наибольшим приоритетом. Для ручных тестов лимит не действует."))
                            .foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.padding(.vertical, 6)
                } label: {
                    HStack {
                        Text(ch.displayName).lineLimit(1)
                        Spacer()
                        Text(String(format: "%.1f MiB", Double(engine.testBytes[ch.policyKey] ?? 0) / 1048576))
                            .foregroundColor(.secondary)
                    }
                }
            }
        }.font(.system(size: 12)).controlSize(.small).padding(10)
            .background(Color.primary.opacity(0.05)).cornerRadius(10)
    }

    private func presetButton(_ preset: SettingsPreset, title: String, subtitle: String) -> some View {
        let isMatch = (engine.settings == engine.settings.applyingPreset(preset))
        return Button(action: { engine.applyPreset(preset) }) {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundColor(isMatch ? .white.opacity(0.85) : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(isMatch ? Color.accentColor : Color.primary.opacity(0.06))
            .foregroundColor(isMatch ? .white : .primary)
            .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }
}

@available(macOS 13, *)
private struct LoginOption: View {
    let l: L10n
    @State private var status = SMAppService.mainApp.status
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(l.t("Open at login", "Запускать при входе"), isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: { enabled in
                    do {
                        if enabled { try SMAppService.mainApp.register() }
                        else { try SMAppService.mainApp.unregister() }
                        message = nil
                    } catch { message = error.localizedDescription }
                    status = SMAppService.mainApp.status
                }
            ))
            if status == .requiresApproval {
                Button(l.t("Review Login Items", "Открыть настройки входа")) {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
            if let message = message { Text(message).foregroundColor(.orange) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
        .font(.system(size: 11.5)).padding(.horizontal, 10)
    }
}
