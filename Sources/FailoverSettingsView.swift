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
    private enum Editor { case network, phone }

    @ObservedObject var engine: FailoverEngine
    @ObservedObject var hotspot: InstantHotspot
    let knownNetworks: [String]
    let homeEdited: Bool
    @State private var draft: LimitDraft
    @State private var editor: Editor?
    @State private var backupSSID = ""
    @State private var expandedID: String?
    @State private var trialID: String?
    @FocusState private var enteringSSID: Bool
    private var l: L10n { engine.l10n }

    init(engine: FailoverEngine, hotspot: InstantHotspot, knownNetworks: [String] = [], homeEdited: Bool = false) {
        self.knownNetworks = knownNetworks
        self.homeEdited = homeEdited
        self.engine = engine
        self.hotspot = hotspot
        self._draft = State(initialValue: LimitDraft(engine.settings.limits))
    }

    private var busy: Bool { engine.isSwitching || hotspot.isJoining }
    private var backups: [BackupTarget] { engine.settings.backups }
    private var confirming: Bool {
        guard let id = trialID, let config = backups.first(where: { $0.id == id })?.wifiConfig else { return false }
        return !homeEdited && engine.canTryWiFi(config)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ConnectionSection {
                backupHeader
                if homeEdited {
                    note(l.t("Save or undo the primary Wi-Fi edit first.",
                             "Сначала сохрани или отмени изменение основной сети."))
                } else if engine.settings.routingPolicy != .preferHome {
                    note(l.t("Use Prefer primary Wi-Fi in Advanced settings to follow this list.",
                             "Чтобы использовать этот список, выбери «Основная сеть Wi-Fi» в разделе «Дополнительно»."), warning: true)
                } else if backups.isEmpty && editor == nil {
                    note(l.t("Click + to add a Wi-Fi network or device.",
                             "Нажми «+», чтобы добавить сеть Wi-Fi или устройство."))
                } else if backups.count > 1 {
                    note(l.t("LinkPulse tries the backups in order, starting at the top.",
                             "LinkPulse выбирает первый доступный резерв в списке."))
                }
                ForEach(Array(backups.enumerated()), id: \.element.id) { index, target in
                    backupRow(target, index: index)
                    if expandedID == target.id, let config = target.wifiConfig, config.usesSavedWiFi {
                        networkDetails(config, id: target.id)
                    }
                }
                if let editor {
                    Divider()
                    switch editor {
                    case .network: networkEditor
                    case .phone: phoneEditor
                    }
                }
                if engine.settings.hasDeviceBackups && !engine.isAuthorized {
                    permission
                }
                if !homeEdited && !backups.isEmpty {
                    if engine.backupUnavailable || engine.canReturnHome {
                        Divider()
                        backupStatus
                    }
                    if let message = engine.trialMessage,
                       engine.backupDetail.map({ !message.hasSuffix($0) }) ?? true {
                        note(message)
                    }
                }
            }
            ConnectionSection { limits }
            ConnectionSection { timing }
        }
        .onChange(of: engine.settings.limits) { updated in draft = LimitDraft(updated) }
        .onChange(of: confirming) { ready in if !ready { trialID = nil } }
        .onChange(of: engine.settings.backups) { _ in trialID = nil }
        .onChange(of: Data(engine.settings.homeWiFiSSID.utf8)) { _ in trialID = nil }
        .onDisappear { closeEditor() }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var backupHeader: some View {
        HStack(spacing: 10) {
            ConnectionTitle(title: l.t("Backups", "Резервы"), icon: "arrow.triangle.swap")
            Spacer()
            Button { engine.checkBackups() } label: {
                Label(l.t("Check", "Проверить"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(busy || homeEdited || backups.isEmpty || editor != nil)
            Menu {
                Button { openEditor(.network) } label: {
                    Label(l.t("Wi-Fi network…", "Сеть Wi-Fi…"), systemImage: "wifi")
                }
                Button { openEditor(.phone) } label: {
                    Label("Instant Hotspot…", systemImage: "iphone")
                }
                Divider()
                ForEach(["usb:any", "usb:iphone", "usb:android"], id: \.self) { key in
                    let target = BackupTarget.device(key)
                    Button { append(target) } label: {
                        Label(target.label(l), systemImage: "cable.connector")
                    }
                    .disabled(!canAdd(target))
                }
                if !services.isEmpty {
                    Divider()
                    ForEach(services, id: \.policyKey) { channel in
                        let target = BackupTarget.device(channel.policyKey)
                        Button { append(target) } label: {
                            Label(channel.displayName + " · " + channel.interfaceName, systemImage: channel.kind.systemImage)
                        }
                        .disabled(!canAdd(target))
                    }
                }
            } label: {
                Image(systemName: "plus.circle.fill").font(.system(size: 17))
                    .foregroundColor(.accentColor).frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(l.t("Add backup", "Добавить резерв"))
            .accessibilityLabel(l.t("Add backup", "Добавить резерв"))
            .disabled(busy || homeEdited || editor != nil)
        }
    }

    private var services: [NetworkChannel] {
        var seen = Set<String>()
        return engine.channels.filter { ch in
            !ch.isHomeWiFi && ch.kind != .wifi && ch.isSwitchable && seen.insert(ch.policyKey).inserted
        }
    }

    private func canAdd(_ target: BackupTarget) -> Bool {
        guard engine.settings.canAdd(target) else { return false }
        // A named service and a device family can refer to the same USB phone.
        return !services.contains { channel in
            target.matches(channel) && backups.contains(where: { $0.matches(channel) })
        }
    }

    private func append(_ target: BackupTarget) {
        guard !busy, !homeEdited, canAdd(target) else { return }
        engine.settings.backups.append(target)
        closeEditor()
    }

    private func move(_ target: BackupTarget, by delta: Int) {
        guard !busy, !homeEdited, let i = backups.firstIndex(where: { $0.id == target.id }),
              backups.indices.contains(i + delta) else { return }
        // A single write prevents the monitor from seeing an intermediate list.
        engine.settings.backups.swapAt(i, i + delta)
    }

    private func remove(_ target: BackupTarget) {
        guard !busy, !homeEdited else { return }
        if expandedID == target.id { expandedID = nil }
        engine.settings.backups.removeAll { $0.id == target.id }
    }

    private func iconButton(_ symbol: String, _ description: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundColor(.secondary)
        .help(description)
        .accessibilityLabel(description)
    }

    private func backupRow(_ target: BackupTarget, index: Int) -> some View {
        let row = engine.backupRow(target)
        let name = target.label(l)
        let wifi = target.wifiConfig
        let symbol = wifi.map { $0.usesSavedWiFi ? "wifi" : "iphone" } ??
            services.first(where: target.matches)?.kind.systemImage ?? "cable.connector"
        let available = row.state == .active || row.state == .ready
        return HStack(spacing: 5) {
            Text("\(index + 1)").font(.system(size: 11, weight: .medium))
                .monospacedDigit().foregroundColor(.secondary).frame(width: 14)
            Image(systemName: symbol).font(.system(size: 13)).foregroundColor(.accentColor)
                .frame(width: 20).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1).truncationMode(.middle).help(name)
                Text(row.status)
                    .font(.system(size: 11))
                    .foregroundColor(available ? .green : .secondary)
                    .lineLimit(1).truncationMode(.tail).help(row.status)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if wifi?.usesSavedWiFi == true {
                iconButton(expandedID == target.id ? "chevron.down.circle.fill" : "info.circle",
                           l.t("Wi-Fi options · ", "Параметры Wi-Fi · ") + name) {
                    trialID = nil
                    expandedID = expandedID == target.id ? nil : target.id
                }
            }
            if backups.count > 1 {
                iconButton("chevron.up", l.t("Move up · ", "Поднять · ") + name) { move(target, by: -1) }
                    .disabled(index == 0)
                iconButton("chevron.down", l.t("Move down · ", "Опустить · ") + name) { move(target, by: 1) }
                    .disabled(index == backups.count - 1)
            }
            iconButton("minus.circle", l.t("Remove backup · ", "Убрать из резервов · ") + name) { remove(target) }
        }
        .disabled(busy || homeEdited || editor != nil)
    }

    private func openEditor(_ kind: Editor) {
        guard !busy, !homeEdited else { return }
        expandedID = nil
        trialID = nil
        editor = kind
        if kind == .phone { hotspot.start() }
    }

    private func closeEditor() {
        if editor == .phone && !engine.settings.browseHotspots && !hotspot.isJoining { hotspot.stop() }
        editor = nil
        backupSSID = ""
    }

    private func network(_ name: String) -> BackupTarget {
        .wifi(WirelessSettings(enabled: true, deviceName: name))
    }

    private var networkEditor: some View {
        let options = knownNetworks.filter { canAdd(network($0)) }
        let allowed = canAdd(network(backupSSID))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(l.t("Saved Wi-Fi name", "Название сохранённой сети"), text: $backupSSID)
                    .focused($enteringSSID)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.regular)
                    .accessibilityLabel(l.t("Backup Wi-Fi name", "Название резервной сети"))
                    .onSubmit { append(network(backupSSID)) }
                    .onAppear { enteringSSID = true }
                if !options.isEmpty {
                    Menu(l.t("Known networks", "Из списка")) {
                        ForEach(options.indices, id: \.self) { index in
                            let ssid = options[index]
                            Button { backupSSID = ssid } label: { Text(verbatim: ssid) }
                        }
                    }
                    .fixedSize()
                }
            }
            if !backupSSID.isEmpty && !allowed {
                if !HotspotDevice.validSavedName(backupSSID) {
                    note(l.t("Enter a valid Wi-Fi name of up to 32 bytes.",
                             "Проверь название сети. Максимум 32 байта."), warning: true)
                } else {
                    note(l.t("This network is already the primary or a backup.",
                             "Эта сеть уже указана как основная или резервная."), warning: true)
                }
            }
            HStack {
                Spacer()
                Button(l.t("Cancel", "Отмена"), action: closeEditor)
                Button(l.t("Add", "Добавить")) { append(network(backupSSID)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!allowed || homeEdited || busy)
            }
        }
    }

    private var phoneEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Instant Hotspot").fontWeight(.medium)
                Spacer()
                Button(l.t("Cancel", "Отмена"), action: closeEditor)
            }
            if !hotspot.isAvailable {
                note(HotspotFailure.unavailable.message(l), warning: true)
            } else if hotspot.devices.isEmpty {
                note(l.t("Looking for nearby iPhones. Turn on Wi-Fi and Bluetooth on both devices.",
                         "Ищу iPhone поблизости. Включи Wi-Fi и Bluetooth на обоих устройствах."))
            }
            ForEach(hotspot.devices) { device in
                let phone = BackupTarget.wifi(WirelessSettings(enabled: true, deviceID: device.id, deviceName: device.name))
                HStack {
                    Label(device.name, systemImage: "iphone")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button(l.t("Add", "Добавить")) { append(phone) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!canAdd(phone) || homeEdited || busy)
                }
            }
        }
    }

    private func networkDetails(_ config: WirelessSettings, id: String) -> some View {
        let pair = engine.settings.homeWiFiSSID + " ↔ " + config.deviceName
        let keychain = Binding<Bool>(
            get: { engine.settings.allowsKeychain(for: config) },
            set: { engine.settings.setKeychain($0, for: config) }
        )
        return VStack(alignment: .leading, spacing: 7) {
            if engine.settings.routingPolicy == .preferHome, config.configured(home: engine.settings.homeWiFiSSID) {
                Toggle(l.t("Use Keychain for ", "Пароли из Связки ключей для ") + pair, isOn: keychain)
                    .toggleStyle(.checkbox)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(l.t("Only this pair of Wi-Fi networks can use the saved passwords. macOS may ask for permission.",
                              "Только для этих двух сетей. macOS может запросить подтверждение."))
            }
            if trialID == id && confirming {
                note(l.t("This briefly disconnects Wi-Fi and may use mobile data.",
                         "Связь ненадолго прервётся. Возможен расход мобильного трафика."), warning: true)
                HStack {
                    Spacer()
                    Button(l.t("Cancel", "Отмена")) { trialID = nil }
                    Button(l.t("Switch and return", "Перейти и вернуться")) {
                        guard confirming && trialID == id else { return }
                        trialID = nil
                        engine.tryWiFiAndReturn(config)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if engine.canTryWiFi(config) {
                Button(l.t("Test switch…", "Пробный переход…")) { trialID = id }
                    .accessibilityLabel(l.t("Test Wi-Fi switch · ", "Пробный переход · ") + config.deviceName)
            } else if !engine.canReturnHome {
                note(l.t("A test requires an active primary Wi-Fi network and a visible backup.",
                         "Для пробного перехода подключись к основной сети и проверь доступность резерва."))
            }
        }
        .font(.system(size: 11.5))
        .padding(9)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .disabled(busy || homeEdited)
    }

    private var permission: some View {
        HStack(spacing: 8) {
            note(l.t("Switching devices requires permission for your account to change network order and the default route without a password until revoked.",
                     "Для смены устройства нужно разрешить твоей учётной записи менять порядок сетей и основной маршрут без пароля. Разрешение действует до отмены."))
            Button(l.t("Allow…", "Разрешить…")) {
                Task { await engine.authorizeSystemSwitching() }
            }
            .disabled(busy)
            .fixedSize()
        }
    }

    private var backupStatus: some View {
        let missing = engine.backupUnavailable
        return HStack(alignment: .center, spacing: 7) {
            Image(systemName: missing ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundColor(missing ? .orange : .secondary)
                .accessibilityLabel(engine.backupStatusText)
            Text(engine.backupDetail ?? engine.backupStatusText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(missing ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if engine.canReturnHome && engine.mode != .locked {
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
                note(l.t("Set a limit to 0 to skip that direction.",
                         "Ноль отключает проверку этого направления."))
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
        }
        .disabled(busy)
    }

    private var timing: some View {
        VStack(alignment: .leading, spacing: 8) {
            ConnectionTitle(title: l.t("Checks & switching", "Проверки и переключение"), icon: "timer")
            timingPicker(l.t("Check connection", "Проверять связь"), $engine.settings.pingIntervalSec,
                         [3, 5, 10, 15], label: l.secShort)
            timingPicker(l.t("Test speed", "Проверять скорость"), $engine.settings.speedtestIntervalSec,
                         SpeedtestIntervalOption.allCases.map(\.rawValue)) { seconds in
                SpeedtestIntervalOption(rawValue: seconds).map(l.speedtestIntervalTitle) ?? l.secShort(seconds)
            }
            Divider()
            timingPicker(l.t("Switch to backup", "Переход на резерв"), $engine.settings.failoverChecks,
                         Array(1...5)) { count in
                if count == 1 { return l.t("On first failure", "При первом сбое") }
                let failures = count == 5 ? "сбоев" : "сбоя"
                return l.t("\(count) failures in a row", "\(count) \(failures) подряд")
            }
            if engine.settings.failoverChecks > 1 && engine.settings.thresholdPolicy {
                note(l.t("Connection failures and low speeds are counted separately. Low speeds are retested sooner.",
                         "Сбои связи и падения скорости считаются отдельно. При падении скорости замер повторяется раньше."))
            }
            timingPicker(l.t("Pause between switches", "Пауза между переключениями"),
                         $engine.settings.antiFlapCooldownSec, [15, 30, 45, 60, 120, 300, 600]) { seconds in
                if seconds >= 60 && seconds.truncatingRemainder(dividingBy: 60) == 0 {
                    return l.t("\(Int(seconds / 60)) min", "\(Int(seconds / 60)) мин")
                }
                return seconds.formatted() + l.t("s", " с")
            }
            note(l.t("If the connection drops, the pause is at most 15 seconds.",
                     "При потере связи пауза не превышает 15 с."))
            if !engine.settings.wifiBackups.isEmpty {
                Divider()
                let title = l.t("Recheck primary Wi-Fi", "Проверять основную сеть Wi-Fi")
                let minutes = engine.settings.retryMinutes
                let duration = l.t("\(minutes) min", "\(minutes) мин")
                HStack(spacing: 8) {
                    Text(title)
                    Spacer(minLength: 0)
                    Text(duration).monospacedDigit()
                    Stepper(title, value: $engine.settings.retryMinutes, in: 1...60)
                        .labelsHidden()
                        .accessibilityValue(duration)
                }
                note(l.t("Each recheck briefly disconnects backup Wi-Fi.",
                         "При проверке резервный Wi-Fi ненадолго отключается."))
            }
        }
        .disabled(busy)
    }

    private func timingPicker<Value: Hashable>(_ title: String, _ selection: Binding<Value>,
                                               _ choices: [Value], label: @escaping (Value) -> String) -> some View {
        // Keep custom intervals from older settings visible until the user picks a new one.
        let current = selection.wrappedValue
        let options = choices.contains(current) ? choices : choices + [current]
        return HStack(spacing: 8) {
            Text(title)
            Spacer(minLength: 0)
            Picker(title, selection: selection) {
                ForEach(options, id: \.self) { value in Text(label(value)).tag(value) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
        }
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
}
