import SwiftUI

// Read all four limits as one transaction, so routing never sees a half-edited rule.
private struct LimitDraft: Equatable {
    var down: String
    var up: String
    var recoveryDown: String
    var recoveryUp: String

    init(_ rule: SpeedLimits) {
        func display(_ value: Double) -> String {
            value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
        }
        down = display(rule.down)
        up = display(rule.up)
        recoveryDown = display(rule.recoveryDown)
        recoveryUp = display(rule.recoveryUp)
    }

    func applying(to rule: SpeedLimits) -> SpeedLimits? {
        func value(_ input: String) -> Double? {
            let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: ",", with: ".")
            guard text.allSatisfy({ $0.isNumber || $0 == "." }),
                  let n = Double(text), (0...10_000).contains(n), n.isFinite else { return nil }
            return n
        }
        guard let d = value(down), let u = value(up),
              let rd = value(recoveryDown), let ru = value(recoveryUp),
              rd >= d, ru >= u else { return nil }
        var result = rule
        result.down = d
        result.up = u
        result.recoveryDown = rd
        result.recoveryUp = ru
        return result
    }
}

struct FailoverSettingsView: View {
    @ObservedObject var engine: FailoverEngine
    @ObservedObject var hotspot: InstantHotspot
    let knownNetworks: [String]
    let homeEdited: Bool
    @State private var draft: LimitDraft
    @State private var backupSSID: String
    @State private var confirmTrial = false
    private var l: L10n { engine.l10n }

    init(engine: FailoverEngine, hotspot: InstantHotspot, knownNetworks: [String] = [], homeEdited: Bool = false) {
        self.knownNetworks = knownNetworks
        self.homeEdited = homeEdited
        self.engine = engine
        self.hotspot = hotspot
        self._draft = State(initialValue: LimitDraft(engine.settings.limits))
        let config = engine.settings.wireless
        self._backupSSID = State(initialValue: config.deviceID == HotspotDevice.savedNetworkID ? config.deviceName : "")
    }

    private var busy: Bool { engine.isSwitching || hotspot.isJoining }

    private var backupEdited: Bool {
        engine.settings.backupMode != .device && engine.settings.wireless.usesSavedWiFi &&
            !backupSSID.utf8.elementsEqual(engine.settings.wireless.deviceName.utf8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ConnectionSection {
                backupChoice(l)
                if engine.settings.backupMode != .device { wireless }
                if !homeEdited && !backupEdited {
                    Divider()
                    backupStatus
                    if confirmTrial && engine.canTryWiFi {
                        note(l.t("This briefly disconnects Wi-Fi and may use mobile data.",
                                 "Связь ненадолго прервётся. Возможен расход мобильного трафика."), warning: true)
                        HStack {
                            Spacer()
                            Button(l.t("Cancel", "Отмена")) { confirmTrial = false }
                            Button(l.t("Switch and return", "Перейти и вернуться")) {
                                confirmTrial = false
                                engine.tryWiFiAndReturn()
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    if let message = engine.trialMessage,
                       engine.backupDetail.map({ !message.hasSuffix($0) }) ?? true {
                        note(message)
                    }
                }
            }
            ConnectionSection { limits }
        }
        .onChange(of: engine.settings.limits) { updated in draft = LimitDraft(updated) }
        .onChange(of: engine.settings.wireless.deviceName) { name in
            backupSSID = engine.settings.wireless.usesSavedWiFi ? name : ""
        }
        .onChange(of: engine.canTryWiFi) { ready in if !ready { confirmTrial = false } }
        .onChange(of: backupSSID) { _ in confirmTrial = false }
        .onChange(of: homeEdited) { _ in confirmTrial = false }
        .onChange(of: engine.settings.backupMode) { _ in confirmTrial = false }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var backupStatus: some View {
        let missing = engine.backupUnavailable
        let checking = busy || (engine.wifiCheck == .pending && engine.settings.wirelessReady &&
                                !missing && !engine.canReturnHome && !engine.isAuthorized)
        return HStack(alignment: .center, spacing: 7) {
            Image(systemName: missing ? "exclamationmark.triangle.fill" :
                    checking ? "clock" : "info.circle")
                .foregroundColor(missing ? .orange : .secondary)
                .accessibilityLabel(engine.backupStatusText)
            Text(engine.backupDetail ?? engine.backupStatusText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(missing ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if engine.canTryWiFi && !confirmTrial {
                Button(l.t("Test switch…", "Пробный переход…")) { confirmTrial = true }
                    .accessibilityLabel(l.t("Test Wi-Fi switch…", "Пробное переключение Wi-Fi…"))
                    .fixedSize()
            } else if engine.canReturnHome && engine.mode != .locked {
                Button(l.t("Return home", "К основной сети")) { engine.returnHomeNow() }
                    .fixedSize()
                    .disabled(busy)
            }
        }
    }

    private var limits: some View {
        let rule = engine.settings.limits
        let candidate = draft.applying(to: rule)
        let edited = draft != LimitDraft(rule)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                let title = l.t("Switch on low speed", "При падении скорости")
                ConnectionTitle(title: title, icon: "speedometer")
                Spacer()
                Toggle(title, isOn: $engine.settings.limits.enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(l.t("Switch on low speed", "Переключать при падении скорости"))
            }
            if rule.enabled {
                HStack(spacing: 8) {
                    Text(l.unitMbps).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.t("Switch below", "Если ниже")).frame(width: 92)
                    Text(l.t("Return at", "Возврат от")).frame(width: 92)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
                limitRow(l.t("Download", "Приём"), icon: "arrow.down", lower: $draft.down, recovery: $draft.recoveryDown)
                limitRow(l.t("Upload", "Отдача"), icon: "arrow.up", lower: $draft.up, recovery: $draft.recoveryUp)
                if edited {
                    HStack {
                        if candidate == nil {
                            note(l.t("Use 0–10,000. Return must be at least the lower limit.",
                                     "Числа от 0 до 10 000. Порог возврата не ниже порога переключения."), warning: true)
                        }
                        Spacer(minLength: 0)
                        Button(l.t("Cancel", "Отмена")) { draft = LimitDraft(rule) }
                        Button(l.t("Apply", "Применить")) { applyLimits() }
                            .buttonStyle(.borderedProminent)
                            .disabled(candidate == nil)
                    }
                }
                note(l.t("Switch after two low results in a row. Set a limit to 0 to skip that direction.",
                         "Два замера ниже порога подряд включат резерв. Ноль отключает проверку направления."))
                if !rule.active {
                    note(l.t("Set at least one lower limit above zero.", "Задай хотя бы один порог выше нуля."), warning: true)
                } else if engine.settings.routingPolicy != .preferHome {
                    note(l.t("Select Prefer primary Wi-Fi in Advanced settings.",
                             "Выбери основную сеть Wi-Fi в разделе «Дополнительно → Выбор сети»."), warning: true)
                } else if engine.mode != .auto {
                    note(l.t("Turn on Automatic switching on the dashboard to use these limits.",
                             "Чтобы применить пороги, включи автопереключение на главном экране."), warning: true)
                } else if engine.settings.homeWiFiSSID.isEmpty && engine.settings.manualHomeInterfaces.isEmpty {
                    note(l.t("Choose your home Wi-Fi above to use these limits.",
                             "Укажи основную сеть Wi-Fi выше."), warning: true)
                } else if engine.settings.speedtestIntervalSec == 0 {
                    note(l.t("Select a speed test interval below for automatic measurements.",
                             "Выбери интервал проверки скорости."), warning: true)
                }
            }
            Divider()
            HStack {
                let title = l.t("Speed check", "Проверять скорость")
                Text(title)
                Spacer()
                Picker(title, selection: $engine.settings.speedtestIntervalSec) {
                    ForEach(SpeedtestIntervalOption.allCases) { option in
                        Text(l.speedtestIntervalTitle(option)).tag(option.rawValue)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
            }
        }
        .disabled(busy)
    }

    private func limitRow(_ title: String, icon: String, lower: Binding<String>, recovery: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            TextField("0", text: lower)
                .frame(width: 92)
                .accessibilityLabel(title + " · " + l.t("switch below", "переключить ниже") + " · " + l.unitMbps)
            TextField("0", text: recovery)
                .frame(width: 92)
                .accessibilityLabel(title + " · " + l.t("return at", "вернуться от") + " · " + l.unitMbps)
        }
        .multilineTextAlignment(.center)
        .monospacedDigit()
        .textFieldStyle(.roundedBorder)
        .onSubmit { applyLimits() }
    }

    private func applyLimits() {
        guard let rule = draft.applying(to: engine.settings.limits) else { return }
        engine.settings.limits = rule
        draft = LimitDraft(rule)
    }

    private var useSavedNetwork: Binding<Bool> {
        Binding(get: { engine.settings.wireless.deviceID == HotspotDevice.savedNetworkID }, set: { saved in
            var config = engine.settings.wireless
            guard saved != (config.deviceID == HotspotDevice.savedNetworkID) else { return }
            backupSSID = ""
            config.enabled = true
            config.deviceName = ""
            config.deviceID = saved ? HotspotDevice.savedNetworkID : ""
            engine.settings.wireless = config
        })
    }

    private var canSaveBackup: Bool {
        let config = engine.settings.wireless
        let clearingOptionalWiFi = engine.settings.backupMode == .automatic && backupSSID.isEmpty
        return engine.settings.backupMode != .device && config.usesSavedWiFi &&
            (clearingOptionalWiFi || (HotspotDevice.validSavedName(backupSSID) && backupSSID != engine.settings.homeWiFiSSID)) &&
            (!config.enabled || !backupSSID.utf8.elementsEqual(config.deviceName.utf8)) &&
            !engine.isSwitching && !hotspot.isJoining
    }

    private func saveBackup() {
        guard canSaveBackup else { return }
        // Keep spaces and case exactly as entered. macOS stores the credentials.
        var config = engine.settings.wireless
        config.deviceName = backupSSID
        config.enabled = true
        engine.settings.wireless = config
    }

    private var savedNetwork: some View {
        VStack(alignment: .leading, spacing: 5) {
            WiFiNameField(l: l, label: l.t("Backup Wi-Fi name", "Название запасной сети"),
                          placeholder: engine.settings.backupMode == .automatic
                            ? l.t("Backup Wi-Fi (optional)", "Резервная сеть Wi-Fi (необязательно)")
                            : l.t("Saved Wi-Fi name", "Название сохранённой сети"),
                          choices: knownNetworks.filter { $0 != engine.settings.homeWiFiSSID },
                          saved: engine.settings.wireless.deviceName, name: $backupSSID,
                          canSave: canSaveBackup, save: saveBackup)
                .disabled(busy)
            if !backupSSID.isEmpty && backupSSID == engine.settings.homeWiFiSSID {
                note(l.t("The backup and home Wi-Fi names must differ.",
                         "Основная и запасная сети должны отличаться."), warning: true)
            } else if !backupSSID.isEmpty && !HotspotDevice.validSavedName(backupSSID) {
                note(l.t("Enter a valid Wi-Fi name of up to 32 bytes.",
                         "Проверь название сети. Максимум 32 байта."), warning: true)
            } else if !backupEdited && !homeEdited && engine.settings.wirelessReady {
                let pair = engine.settings.homeWiFiSSID + " ↔ " + backupSSID
                Toggle(l.t("Use Keychain for ", "Пароли из Связки ключей для ") + pair,
                       isOn: $engine.settings.useWiFiKeychain)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .disabled(engine.isSwitching || hotspot.isJoining)
                    .help(l.t("Use the saved Wi-Fi passwords only to join these two networks. macOS may ask for approval.",
                              "Только для подключения к этим двум сетям. macOS может запросить доступ. При смене сети разрешение сбрасывается."))
            }
        }
    }

    private var selectedPhone: Binding<String> {
        Binding(get: { engine.settings.wireless.deviceID }, set: { id in
            var config = engine.settings.wireless
            guard config.deviceID != HotspotDevice.savedNetworkID, id != config.deviceID else { return }
            if id.isEmpty {
                config.deviceName = ""
            } else if let device = hotspot.devices.first(where: { $0.id == id }) {
                config.deviceName = device.name
            } else { return }
            config.enabled = true
            config.deviceID = id
            engine.settings.wireless = config
        })
    }

    private var devices: some View {
        let config = engine.settings.wireless
        return HStack(spacing: 6) {
            Picker(l.t("iPhone", "iPhone"), selection: selectedPhone) {
                Text(l.t("Choose a device", "Выбери iPhone")).tag("")
                if !config.deviceID.isEmpty && !hotspot.devices.contains(where: { $0.id == config.deviceID }) {
                    Text(config.deviceName + l.t(" · Nearby search…", " · Поиск…")).tag(config.deviceID)
                }
                ForEach(hotspot.devices) { device in
                    Text(device.name).tag(device.id)
                }
            }
            .labelsHidden()
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            Button {
                hotspot.stop()
                hotspot.start()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help(l.t("Search again", "Повторить поиск"))
            .accessibilityLabel(l.t("Refresh nearby devices", "Обновить список устройств"))
            .disabled(engine.isSwitching || hotspot.isJoining)
        }
    }

    private var wireless: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(l.t("Backup Wi-Fi", "Резервный Wi-Fi"))
                Spacer(minLength: 0)
                Picker(l.t("Backup method", "Способ подключения"), selection: useSavedNetwork) {
                    Text(l.t("By name", "По имени")).tag(true)
                    Text("Instant Hotspot").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(engine.isSwitching || hotspot.isJoining)
            }
            if engine.settings.wireless.usesSavedWiFi {
                savedNetwork
            } else {
                devices.disabled(engine.isSwitching || hotspot.isJoining)
            }
        }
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
            HStack {
                ConnectionTitle(title: title, icon: "arrow.triangle.swap")
                Spacer()
                Button {
                    engine.checkBackups()
                } label: {
                    Label(l.t("Check", "Проверить"), systemImage: "arrow.clockwise")
                }
                .disabled(busy || homeEdited || backupEdited)
                .buttonStyle(.borderless)
            }
            Picker(title, selection: selectedBackupMode) {
                Text(engine.settings.backupDevice.hasPrefix("usb:") ? "USB" : l.t("Device", "Устройство")).tag(BackupMode.device)
                Text("Wi-Fi").tag(BackupMode.wifi)
                Text("USB → Wi-Fi").tag(BackupMode.automatic)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.regular)
            .disabled(busy)
            .help(l.t("USB → Wi-Fi tries a connected phone first, then the backup Wi-Fi.",
                      "USB → Wi-Fi сначала проверяет телефон по кабелю, затем резервную сеть."))

            if mode == .device { devicePicker(l) }
            if mode != .wifi && !engine.isAuthorized {
                HStack(spacing: 8) {
                    note(l.t("Until revoked, your account can change network order and the default route without a password.",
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
            !ch.isHomeWiFi && ch.kind != .wifi &&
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

}
