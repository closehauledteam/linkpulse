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
    private var l: L10n { engine.l10n }

    init(engine: FailoverEngine, hotspot: InstantHotspot) {
        self.engine = engine
        self.hotspot = hotspot
        self._draft = State(initialValue: LimitDraft(engine.settings.limits))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            limits
            Divider()
            wireless
        }
        .font(.system(size: 12))
        .controlSize(.small)
        .onChange(of: engine.settings.limits) { updated in
            draft = LimitDraft(updated)
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? .orange : .secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var limits: some View {
        let rule = engine.settings.limits
        let candidate = draft.applying(to: rule)
        let edited = draft != LimitDraft(rule)
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(l.t("Switch on low speed", "Перемикати за низької швидкості"), isOn: $engine.settings.limits.enabled)
                .font(.system(size: 12, weight: .semibold))
            if rule.enabled {
                HStack(spacing: 8) {
                    Text(l.unitMbps).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.t("Below", "Нижче")).frame(width: 80)
                    Text(l.t("Return at", "Повернення")).frame(width: 90)
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
                limitRow(l.t("Download", "Завантаження"), lower: $draft.down, recovery: $draft.recoveryDown)
                limitRow(l.t("Upload", "Віддача"), lower: $draft.up, recovery: $draft.recoveryUp)
                if edited {
                    HStack {
                        if candidate == nil {
                            note(l.t("Use 0–10,000. Return must be at least the lower limit.",
                                     "Введіть 0–10 000. Поріг повернення не може бути нижчим."), warning: true)
                        }
                        Spacer(minLength: 0)
                        Button(l.t("Cancel", "Скасувати")) { draft = LimitDraft(rule) }
                        Button(l.t("Apply", "Застосувати")) { applyLimits() }
                            .buttonStyle(.borderedProminent)
                            .disabled(candidate == nil)
                    }
                }
                note(l.t("Switch after two slow tests in either direction. Set a lower limit to 0 to ignore that direction.",
                         "Перемикання після двох повільних тестів у будь-якому напрямку. Нижня межа 0 вимикає перевірку напрямку."))
                if engine.settings.routingPolicy != .preferHome || engine.mode != .auto {
                    note(l.t("Use Auto and Prefer home Wi-Fi to activate these limits.",
                             "Для цих порогів увімкніть Auto та «Домашній Wi-Fi»."), warning: true)
                } else if engine.settings.homeWiFiSSID.isEmpty && engine.settings.manualHomeInterfaces.isEmpty {
                    note(l.t("Choose your home Wi-Fi above to use these limits.",
                             "Виберіть домашній Wi-Fi вище, щоб задіяти пороги."), warning: true)
                } else if engine.settings.speedtestIntervalSec == 0 {
                    note(l.t("Select a speed test interval below for automatic measurements.",
                             "Виберіть нижче інтервал для автоматичних тестів."), warning: true)
                }
            }
        }
    }

    private func limitRow(_ title: String, lower: Binding<String>, recovery: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            TextField("0", text: lower)
                .frame(width: 80)
                .accessibilityLabel(title + " · " + l.t("switch below", "перемикати нижче") + " · " + l.unitMbps)
            TextField("0", text: recovery)
                .frame(width: 90)
                .accessibilityLabel(title + " · " + l.t("return at", "повернення") + " · " + l.unitMbps)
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

    private var selectedPhone: Binding<String> {
        Binding(get: { engine.settings.wireless.deviceID }, set: { id in
            var config = engine.settings.wireless
            guard id != config.deviceID else { return }
            if id.isEmpty {
                config.deviceName = ""
            } else if let device = hotspot.devices.first(where: { $0.id == id }) {
                config.deviceName = device.name
            } else { return }
            config.deviceID = id
            engine.settings.wireless = config
        })
    }

    private var devices: some View {
        let config = engine.settings.wireless
        return HStack(spacing: 6) {
            Picker(l.t("iPhone", "iPhone"), selection: selectedPhone) {
                Text(l.t("Choose a device", "Виберіть пристрій")).tag("")
                if !config.deviceID.isEmpty && !hotspot.devices.contains(where: { $0.id == config.deviceID }) {
                    Text(config.deviceName + l.t(" · Nearby search…", " · Пошук…")).tag(config.deviceID)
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
            .help(l.t("Search again", "Пошук знову"))
            .accessibilityLabel(l.t("Refresh nearby devices", "Оновити список пристроїв поруч"))
            .disabled(engine.isSwitching || hotspot.isJoining)
        }
    }

    @ViewBuilder private var wirelessHelp: some View {
        let config = engine.settings.wireless
        if !hotspot.isAvailable {
            note(l.t("Instant Hotspot is unavailable. You can still use iPhone USB.",
                     "Instant Hotspot недоступний. Можна скористатися iPhone через USB."), warning: true)
        } else if engine.settings.routingPolicy != .preferHome || engine.mode != .auto {
            note(l.t("Enable Auto and Prefer home Wi-Fi for Instant Hotspot.",
                     "Для Instant Hotspot увімкніть Auto та «Домашній Wi-Fi»."), warning: true)
        } else if engine.settings.homeWiFiSSID.isEmpty || !engine.isWiFiLocationAuthorized {
            note(l.t("Allow Location access and save the exact home Wi-Fi name above.",
                     "Дозвольте геолокацію та збережіть точну назву домашнього Wi-Fi вище."), warning: true)
        } else if config.deviceName == engine.settings.homeWiFiSSID {
            note(l.t("Choose a home network different from the iPhone.",
                     "Виберіть домашню мережу, відмінну від iPhone."), warning: true)
        } else if config.deviceID.isEmpty || !hotspot.devices.contains(where: { $0.id == config.deviceID }) {
            note(l.t("Keep your iPhone nearby with Wi-Fi and Bluetooth on. Use the same Apple Account and turn off Maximize Compatibility.",
                     "Увімкніть Wi-Fi і Bluetooth на iPhone поруч. Використовуйте той самий обліковий запис Apple і вимкніть «Максимальну сумісність»."))
        }
    }

    private var wireless: some View {
        let config = engine.settings.wireless
        return VStack(alignment: .leading, spacing: 7) {
            Toggle(l.t("iPhone via Instant Hotspot", "iPhone через Instant Hotspot"),
                   isOn: $engine.settings.wireless.enabled)
                .font(.system(size: 12, weight: .semibold))
            if config.enabled {
                devices
                wirelessHelp
                Stepper(l.t("Recheck home Wi-Fi · \(config.retryMinutes) min",
                            "Перевіряти домашній Wi-Fi · \(config.retryMinutes) хв"),
                        value: $engine.settings.wireless.retryMinutes, in: 1...60)
                note(l.t("Each recheck briefly leaves the hotspot. Active calls may reconnect. Mobile data charges can apply.",
                         "Кожна перевірка тимчасово від’єднує iPhone. Виклики можуть перерватися. Можлива плата за мобільний трафік."))
                if !engine.wirelessStatus.isEmpty { note(engine.wirelessStatus) }
            }
        }
    }
}
