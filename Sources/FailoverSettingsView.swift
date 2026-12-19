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
    @State private var draft: LimitDraft
    @State private var backupSSID: String
    @State private var confirmTrial = false
    private var l: L10n { engine.l10n }

    init(engine: FailoverEngine, hotspot: InstantHotspot) {
        self.engine = engine
        self.hotspot = hotspot
        self._draft = State(initialValue: LimitDraft(engine.settings.limits))
        let config = engine.settings.wireless
        self._backupSSID = State(initialValue: config.deviceID == HotspotDevice.savedNetworkID ? config.deviceName : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if engine.settings.backupMode != .device { wireless }
            backupStatus
            if engine.canTryWiFi && backupSSID == engine.settings.wireless.deviceName {
                if confirmTrial {
                    note(l.t("This briefly disconnects Wi-Fi and may use mobile data.", "Связь ненадолго прервётся. Возможен расход мобильного трафика."), warning: true)
                    HStack {
                        Button(l.t("Cancel", "Отмена")) { confirmTrial = false }
                        Button(l.t("Switch and return", "Перейти и вернуться")) {
                            confirmTrial = false
                            engine.tryWiFiAndReturn()
                        }
                    }
                } else {
                    Button(l.t("Test Wi-Fi switch…", "Пробное переключение Wi-Fi…")) { confirmTrial = true }
                }
            }
            if let message = engine.trialMessage,
               engine.backupDetail.map({ !message.hasSuffix($0) }) ?? true {
                note(message)
            }
            Divider()
            limits
            Picker(l.t("Speed check", "Проверять скорость"), selection: $engine.settings.speedtestIntervalSec) {
                ForEach(SpeedtestIntervalOption.allCases) { option in
                    Text(l.speedtestIntervalTitle(option)).tag(option.rawValue)
                }
            }
            .pickerStyle(.menu)
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .onChange(of: engine.settings.limits) { updated in
            draft = LimitDraft(updated)
        }
        .onChange(of: engine.settings.wireless.deviceName) { name in
            backupSSID = engine.settings.wireless.deviceID == HotspotDevice.savedNetworkID ? name : ""
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var backupStatus: some View {
        HStack(alignment: .center, spacing: 6) {
            if engine.backupUnavailable {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundColor(.orange)
                    .accessibilityLabel(l.t("Backup unavailable", "Резерв недоступен"))
            }
            Text(engine.backupDetail ?? engine.backupStatusText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(engine.backupUnavailable ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(l.t("Check", "Проверить")) { engine.checkBackups() }
                .fixedSize()
                .disabled(engine.isSwitching || hotspot.isJoining)
        }
    }

    private var limits: some View {
        let rule = engine.settings.limits
        let candidate = draft.applying(to: rule)
        let edited = draft != LimitDraft(rule)
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(l.t("Switch on low speed", "Переключать при падении скорости"), isOn: $engine.settings.limits.enabled)
                .font(.system(size: 12, weight: .semibold))
            if rule.enabled {
                HStack(spacing: 8) {
                    Text(l.unitMbps).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.t("Below", "Если ниже")).frame(width: 90)
                    Text(l.t("Return at", "Возврат от")).frame(width: 98)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
                limitRow(l.t("Download", "Приём"), lower: $draft.down, recovery: $draft.recoveryDown)
                limitRow(l.t("Upload", "Отдача"), lower: $draft.up, recovery: $draft.recoveryUp)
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
                note(l.t("Switch after two slow tests in either direction. Set a lower limit to 0 to ignore that direction.",
                         "Два замера подряд ниже порога приёма или отдачи включат резерв. Укажи 0, чтобы пропустить направление."))
                if engine.settings.routingPolicy != .preferHome || engine.mode != .auto {
                    note(l.t("Use Auto and Prefer primary Wi-Fi for these limits.",
                             "Выбери «Авто» и «Дополнительно → Выбор сети → Основная сеть Wi-Fi»."), warning: true)
                } else if engine.settings.homeWiFiSSID.isEmpty && engine.settings.manualHomeInterfaces.isEmpty {
                    note(l.t("Choose your home Wi-Fi above to use these limits.",
                             "Укажи основную сеть Wi-Fi выше."), warning: true)
                } else if engine.settings.speedtestIntervalSec == 0 {
                    note(l.t("Select a speed test interval below for automatic measurements.",
                             "Выбери интервал проверки скорости."), warning: true)
                }
            }
        }
    }

    private func limitRow(_ title: String, lower: Binding<String>, recovery: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            TextField("0", text: lower)
                .frame(width: 90)
                .accessibilityLabel(title + " · " + l.t("switch below", "переключить ниже") + " · " + l.unitMbps)
            TextField("0", text: recovery)
                .frame(width: 98)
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
            HStack(spacing: 6) {
                TextField(engine.settings.backupMode == .automatic
                          ? l.t("Wi-Fi name (optional)", "Название сети (необязательно)")
                          : l.t("Saved Wi-Fi name", "Название сохранённой сети"),
                          text: $backupSSID)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(l.t("Backup Wi-Fi name", "Название запасной сети"))
                    .onSubmit { saveBackup() }
                Button(l.saveButton) { saveBackup() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSaveBackup)
            }
            if !backupSSID.isEmpty && backupSSID == engine.settings.homeWiFiSSID {
                note(l.t("The backup and home Wi-Fi names must differ.",
                         "Основная и запасная сети должны отличаться."), warning: true)
            } else if !backupSSID.isEmpty && !HotspotDevice.validSavedName(backupSSID) {
                note(l.t("Enter a valid Wi-Fi name of up to 32 bytes.",
                         "Проверь название сети. Максимум 32 байта."), warning: true)
            } else if !backupSSID.utf8.elementsEqual(engine.settings.wireless.deviceName.utf8) {
                note(l.t("Save to use the new network name.",
                         "Сохрани новое название сети."), warning: true)
            } else if engine.settings.wirelessReady {
                let pair = engine.settings.homeWiFiSSID + " ↔ " + backupSSID
                Toggle(l.t("Use Keychain for ", "Пароли из Связки ключей для ") + pair,
                       isOn: $engine.settings.useWiFiKeychain)
                    .toggleStyle(.checkbox)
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
                Text(l.t("Backup Wi-Fi", "Запасная сеть Wi-Fi"))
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
}
