import SwiftUI
import ServiceManagement

public struct SettingsView: View {
    @ObservedObject public var engine: FailoverEngine
    public let onBack: () -> Void
    @State private var homeSSIDInput: String = ""
    @State private var pingHostInput: String = ""

    public init(engine: FailoverEngine, onBack: @escaping () -> Void) {
        self.engine = engine
        self.onBack = onBack
        self._homeSSIDInput = State(initialValue: engine.settings.homeWiFiSSID)
        self._pingHostInput = State(initialValue: engine.settings.pingTargetHost)
    }

    public var body: some View {
        let l = engine.l10n
        VStack(alignment: .leading, spacing: 12) {
            ZStack {
                Text(l.settingsTitle)
                    .font(.system(size: 13, weight: .semibold))

                HStack {
                    Button(action: onBack) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text(l.backButton)
                        }
                        .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Picker(l.languageLabel, selection: $engine.settings.language) {
                        ForEach(AppLanguage.allCases) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)

                    VStack(alignment: .leading, spacing: 8) {
                        homeNetwork(l)
                        Divider()
                        backupChoice(l)
                        FailoverSettingsView(engine: engine, hotspot: engine.hotspot)
                    }
                    .font(.system(size: 12))
                    .controlSize(.small)
                    .padding(10)
                    .background(Color.primary.opacity(0.05))
                    .cornerRadius(10)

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
                    .padding(.horizontal, 4)
                }
                .padding(.bottom, 8)
            }
        }
        .padding(14)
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
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(l.t("Primary Wi-Fi", "Основная сеть Wi-Fi"))
                    .fontWeight(.semibold)
                Spacer(minLength: 0)
                if !engine.canReturnHome {
                    Button(l.t("Use current Wi-Fi", "Использовать текущую")) {
                        if let ssid = engine.hotspot.currentSSID() ?? engine.channels.first(where: { $0.kind == .wifi })?.ssid,
                           !ssid.isEmpty {
                            homeSSIDInput = ssid
                            saveHomeSSID()
                        } else if !engine.isWiFiLocationAuthorized {
                            engine.requestWiFiLocationAccess()
                        } else {
                            engine.checkBackups()
                        }
                    }
                    .disabled(engine.isSwitching)
                }
            }

            HStack(spacing: 6) {
                TextField(l.t("Network name", "Название сети"), text: $homeSSIDInput)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(l.t("Primary Wi-Fi name", "Название основной сети"))
                    .onSubmit { saveHomeSSID() }

                Button(l.saveButton) { saveHomeSSID() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed || !validHomeInput || engine.isSwitching)
            }
            .onChange(of: home) { homeSSIDInput = $0 }

            if !validHomeInput {
                hint(l.t("Use a Wi-Fi name of up to 32 bytes, different from the backup.",
                         "Укажи название до 32 байт, которое отличается от запасной сети."), warning: true)
            }
            if #available(macOS 14, *), !engine.isWiFiLocationAuthorized {
                hint(l.t("macOS requires Location access to identify Wi-Fi networks.",
                         "Чтобы узнать название Wi-Fi, macOS требует доступ к геолокации."))
                Button(l.t("Allow Location access", "Разрешить геолокацию")) {
                    engine.requestWiFiLocationAccess()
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
        engine.settings.homeWiFiSSID = homeSSIDInput
    }

    private var selectedBackupMode: Binding<BackupMode> {
        Binding(get: { engine.settings.backupMode }, set: { mode in
            var next = engine.settings
            next.backupMode = mode
            next.wireless.enabled = mode != .device
            engine.settings = next
        })
    }

    private func backupChoice(_ l: L10n) -> some View {
        let mode = engine.settings.backupMode
        let title = l.t("Backup connection", "Резервный канал")
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).fontWeight(.semibold)
            Picker(title, selection: selectedBackupMode) {
                Text("Wi-Fi").tag(BackupMode.wifi)
                Text(l.t("Device", "Устройство")).tag(BackupMode.device)
                Text("USB → Wi-Fi").tag(BackupMode.automatic)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(engine.isSwitching)

            if mode == .device { devicePicker(l) }
            if mode != .wifi && !engine.isAuthorized {
                HStack(spacing: 8) {
                    hint(l.t("Until revoked, your account can change network order and the default route without a password.",
                             "До отмены разрешения твоя учётная запись сможет без пароля менять порядок сетей и основной маршрут."))
                    Button(mode == .automatic
                           ? l.t("Allow USB…", "Разрешить USB…")
                           : l.t("Allow switching…", "Разрешить…")) {
                        Task { await engine.authorizeSystemSwitching() }
                    }
                    .disabled(engine.isSwitching)
                    .fixedSize()
                }
            }
        }
    }

    private func devicePicker(_ l: L10n) -> some View {
        let selected = engine.settings.backupDevice
        var seen: Set<String> = ["usb:iphone", "usb:android"]
        let choices = engine.channels.filter { ch in
            !ch.isHomeWiFi && !(ch.kind == .wifi && ch.ssid == engine.settings.homeWiFiSSID) &&
                seen.insert(ch.policyKey).inserted
        }
        let missing = !seen.contains(selected)
        let display = selected.split(separator: ":", maxSplits: 1).last.map(String.init) ?? selected
        return Picker(l.t("Backup device", "Резервное устройство"),
                      selection: $engine.settings.backupDevice) {
            Text("iPhone USB").tag("usb:iphone")
            Text("Android USB").tag("usb:android")
            if missing {
                Text(display + l.t(" · Disconnected", " · Отключено")).tag(selected)
            }
            ForEach(choices, id: \.policyKey) { channel in
                Text(channel.displayName + " · " + channel.interfaceName).tag(channel.policyKey)
            }
        }
        .labelsHidden()
        .lineLimit(1)
        .frame(maxWidth: .infinity)
        .disabled(engine.isSwitching)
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
                Text(l.t("Dot only", "Только точка")).tag(MenuMetric.minimal)
            }.controlSize(.small)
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
