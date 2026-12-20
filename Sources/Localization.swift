import Foundation

public enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case en = "en"
    case ru = "ru"

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let code = try container.decode(String.self)
        // Migrate old preferences without resetting the user's saved network rules.
        guard let language = AppLanguage(rawValue: code == "uk" ? "ru" : code) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported language code")
        }
        self = language
    }

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .en: return "English"
        case .ru: return "Русский"
        }
    }
}

public struct L10n {
    public let lang: AppLanguage

    public init(lang: AppLanguage) {
        self.lang = lang
    }

    func t(_ en: String, _ ru: String) -> String {
        lang == .ru ? ru : en
    }

    // MARK: - Status & Kinds
    public func statusLabel(_ status: ChannelStatus) -> String {
        switch status {
        case .healthy: return t("Excellent", "Отлично")
        case .degraded: return t("Weak", "Нестабильно")
        case .offline: return t("Offline", "Нет связи")
        case .probing: return t("Probing", "Проверка")
        }
    }

    public func kindShortLabel(_ kind: ChannelKind) -> String {
        switch kind {
        case .wifi: return "Wi-Fi"
        case .iphoneUSB: return "iPhone"
        case .androidUSB: return "Android"
        case .ethernet: return "Ethernet"
        case .bluetooth: return "Bluetooth"
        case .other: return t("Network", "Сеть")
        }
    }

    public func speedtestIntervalTitle(_ option: SpeedtestIntervalOption) -> String {
        switch option {
        case .fifteenSeconds: return secShort(15)
        case .thirtySeconds: return secShort(30)
        case .oneMinute: return t("1 min", "1 мин")
        case .twoMinutes: return t("2 min", "2 мин")
        case .fiveMinutes: return t("5 min", "5 мин")
        case .manualOnly: return t("Manual", "Вручную")
        }
    }

    public func presetTitle(_ preset: SettingsPreset) -> String {
        switch preset {
        case .eco: return t("Eco", "Эко")
        case .balanced: return t("Balanced", "Баланс")
        case .max: return t("Max", "Макс.")
        }
    }

    // MARK: - Chart Metrics
    public var chartScore: String { t("Score", "Оценка") }
    public var chartPing: String { t("Ping", "Пинг") }
    public var chartSpeed: String { t("Speed", "Скорость") }
    public var unitMbps: String { t("Mbps", "Мбит/с") }
    public var unitMs: String { t("ms", "мс") }
    public var chartMin: String { t("Min", "Мин.") }
    public var chartAvg: String { t("Avg", "Сред.") }
    public var chartMax: String { t("Max", "Макс.") }
    public var collectingSamples: String { t("Collecting samples...", "Собираем данные…") }

    // MARK: - Header & Tooltips
    public var tooltipAuto: String {
        t("Auto — automatically switch to the best channel", "Авто — переключать сеть по заданным правилам")
    }
    public var tooltipLock: String {
        t("Lock — keep current channel fixed (right-click for a timer)", "Закрепить подключение. Правый клик откроет таймер")
    }
    public var tooltipPause: String {
        t("Pause — disable auto-switching, monitoring only", "Пауза — только отслеживать качество связи")
    }
    public var tooltipSpeedtest: String {
        t("Test all connections, including those with limits", "Проверить все подключения, включая сети с лимитом трафика")
    }
    public var tooltipGuide: String {
        t("Setup guide & tips", "Как настроить резерв")
    }
    public var tooltipSettings: String {
        t("Settings", "Настройки")
    }

    // MARK: - Auth Banner
    public var authTitle: String {
        t("Network switching permission needed", "Нужно разрешение на смену сети")
    }
    public var authSubtitle: String {
        t("Approve once with password — automatic afterwards", "Подтвердите пароль один раз, чтобы включить автоматическое переключение")
    }
    public var authAllow: String { t("Allow", "Разрешить") }

    // MARK: - Hero & Metrics
    public var activeBadge: String { t("ACTIVE", "АКТИВНО") }
    public var scoreWord: String { t("score", "балл") }
    public var metricSpeed: String { t("Speed", "Скорость") }
    public var metricPing: String { t("Ping", "Пинг") }
    public var metricLoss: String { t("Loss", "Потери") }
    public var graphLabel: String { t("Graph", "График") }
    public var homeWiFiTooltip: String {
        t("Mark as Home Wi-Fi (priority failback)", "Сделать основной сетью и возвращаться к ней после восстановления связи")
    }
    public var renameTooltip: String { t("Rename channel", "Переименовать подключение") }

    // MARK: - Backup Channels & Events
    public func backupChannelsHeader(_ count: Int) -> String {
        t("Backup channels (\(count))", "Резервные подключения (\(count))")
    }
    public func ecoMultiplierBadge(_ mult: Int) -> String {
        t("×\(mult) eco", "×\(mult) эко")
    }
    public var ecoMultiplierTooltip: String {
        t("Backups are polled less often while primary channel is healthy", "Пока основная сеть работает стабильно, резерв проверяется реже")
    }
    public var speedTestRunning: String { t("Speed test...", "Замер скорости…") }
    public var probingRunning: String { t("Probing...", "Проверка…") }
    public func lossSummary(_ pct: Int) -> String {
        t("loss \(pct)%", "потери \(pct)%")
    }
    public var selectButton: String { t("Select", "Выбрать") }
    public var renamePlaceholder: String { t("e.g. Phone 1 or Home Router", "Например, телефон или роутер") }
    public var okButton: String { t("OK", "ОК") }
    public var noBackupTitle: String { t("No backup channels", "Резерв не подключён") }
    public var noBackupSubtitle: String {
        t("Plug in a smartphone via USB or open Guide to set up a backup link.", "Подключите телефон по USB или настройте резервную сеть Wi-Fi.")
    }
    public var guideButton: String { t("Guide", "Справка") }
    public var recentSwitches: String { t("Recent switches", "Последние переключения") }
    public var searchingInterfaces: String { t("Searching for network interfaces...", "Поиск подключений…") }
    public var quitAndRestore: String { t("Quit & Restore Network", "Выйти и восстановить сеть") }

    // MARK: - Switch Reasons & Notifications
    public var reasonManual: String { t("Manual", "Вручную") }
    public var reasonLinkLost: String { t("Connection lost", "Связь потеряна") }
    public func reasonPacketLoss(_ pct: Int) -> String {
        t("Packet loss \(pct)%", "Потери пакетов \(pct)%")
    }
    public var reasonHomeRecovered: String { t("Home Wi-Fi recovered", "Основная сеть Wi-Fi восстановлена") }
    public func reasonFaster(newScore: Int, oldScore: Int) -> String {
        t("Faster (score \(newScore) vs \(oldScore))", "Качество выше (\(newScore) против \(oldScore))")
    }
    public var reasonAutoSwitch: String { t("Auto-switch", "Автопереключение") }
    public var notifHomeTitle: String { t("Home Wi-Fi is back!", "Основная сеть Wi-Fi снова работает") }
    public func notifHomeBody(_ name: String) -> String {
        t("Traffic restored to \(name)", "Подключение к \(name) восстановлено")
    }
    public func notifSwitchedTitle(_ name: String) -> String {
        t("LinkPulse: switched to \(name)", "Переход на \(name)")
    }
    public var notifAuthGranted: String { t("Auto-switching authorized", "Автопереключение разрешено") }
    public var errInstallRule: String { t("Failed to install system rule", "Не удалось установить системное правило") }
    public var errAuthRequired: String { t("One-time permission required in menu", "Разрешите переключение в настройках") }
    var errDeviceRoute: String {
        t("The device has internet, but macOS did not switch traffic to it.",
          "На устройстве есть интернет, но macOS не переключила на него трафик.")
    }
    public func errNoGateway(_ iface: String) -> String {
        t("No gateway for \(iface)", "Нет шлюза для \(iface)")
    }

    // MARK: - Settings
    public var settingsTitle: String { t("Settings", "Настройки") }
    public var backButton: String { t("Back", "Назад") }
    public var languageLabel: String { t("Language", "Язык") }
    public var presetsHeader: String { t("Presets (1 click)", "Готовые настройки") }
    public var presetEcoSub: String { t("10s / 256KB", "10 с / 256 КБ") }
    public var presetBalancedSub: String { t("5s / 512KB", "5 с / 512 КБ") }
    public var presetMaxSub: String { t("3s / 1MB", "3 с / 1 МБ") }
    public var basicHeader: String { t("Basic", "Основные") }
    public var homeWiFiLabel: String { t("Home Wi-Fi (priority failback)", "Основная сеть Wi-Fi") }
    public var homeWiFiPlaceholder: String { t("Network name", "Название сети") }
    public var saveButton: String { t("Save", "Сохранить") }
    public func useCurrentWiFi(_ ssid: String) -> String {
        t("Use current Wi-Fi: \(ssid)", "Использовать \(ssid)")
    }
    public var speedtestFreqLabel: String { t("Speed test interval", "Частота замеров скорости") }
    public var payloadSizeLabel: String { t("Test payload size", "Объём данных для замера") }
    public var compactMenuBarLabel: String {
        t("Compact Menu Bar (dot and Mbps only)", "В строке меню только индикатор и скорость")
    }
    public var advancedHeader: String { t("Advanced", "Дополнительно") }
    public var primaryCheckIntervalLabel: String {
        t("Primary channel check interval", "Как часто проверять основную сеть")
    }
    public var adaptiveBackupLabel: String { t("Adaptive backup probing", "Реже проверять резерв") }
    public var adaptiveBackupDesc: String {
        t("Polls backup channels less frequently while primary is healthy (≥70 score), saving battery and cellular data.", "При оценке основной сети от 70 баллов приложение реже проверяет резерв, чтобы экономить заряд и трафик.")
    }
    public var packetsPerPingLabel: String { t("Ping packets per check", "Пакетов за проверку") }
    public var pingHostLabel: String { t("Ping target host", "Адрес для проверки пинга") }
    public var lossThresholdLabel: String {
        t("Emergency packet loss threshold:", "Порог потерь пакетов")
    }
    public var cooldownLabel: String { t("Anti-flap cooldown", "Пауза между переключениями") }
    public var resetDefaultsButton: String { t("Reset to defaults", "Сбросить настройки") }
    public var ruleInstalled: String { t("System rule installed", "Системное правило установлено") }
    public var ruleMissing: String { t("Permission not granted", "Нет разрешения") }
    public var ruleExplanation: String {
        t("For USB only. This grants your account passwordless changes to network service order and the default route until the rule is removed.", "Для перехода на USB. Пока правило действует, ваша учётная запись может без пароля менять приоритет сетей и основной маршрут.")
    }
    public var removeRuleButton: String { t("Remove system rule", "Удалить системное правило") }
    public var allowRuleButton: String { t("Allow auto-switching (one-time)", "Разрешить автопереключение") }
    public var wifiLocationHint: String {
        t("macOS 14+ hides Wi-Fi SSID without Location access. You can still star any interface (🏠) on the dashboard without it.", "В macOS 14 и новее доступ к геолокации нужен для чтения имени сети Wi-Fi. Для USB можно отметить основное подключение значком домика.")
    }
    public var allowWiFiLocationButton: String {
        t("Allow Location for Wi-Fi SSID", "Разрешить доступ к геолокации")
    }
    public func secShort(_ s: Int) -> String { t("\(s)s", "\(s) с") }
    public func secFull(_ s: Int) -> String { t("\(s) sec", "\(s) с") }
    public func packetsShort(_ n: Int) -> String { t("\(n) pkts", "\(n) пак.") }
    public func sizeKB(_ kb: Int) -> String {
        if kb >= 1024 {
            return t("\(kb / 1024) MB", "\(kb / 1024) МБ")
        }
        return t("\(kb) KB", "\(kb) КБ")
    }

    // MARK: - Setup Guide (5 Sections)
    public var guideTitle: String { t("Guide & Tips", "Как настроить резерв") }
    public var copyButton: String { t("Copy", "Копировать") }
    public var copiedButton: String { t("Copied", "Скопировано") }

    public var guideIPhoneTitle: String {
        t("1. iPhone over USB (Intel & Apple Silicon)", "1. iPhone по USB")
    }
    public var guideIPhoneSteps: [String] {
        [
            t("Connect iPhone to your Mac via USB cable and tap \"Trust\" on the phone.", "Подключите iPhone кабелем к Mac и нажмите «Доверять» на телефоне."),
            t("Turn off Wi-Fi on the iPhone so it shares cellular data instead of a dead router.", "Проверьте, что на iPhone работают сотовые данные."),
            t("On iPhone: Settings → Personal Hotspot → \"Allow Others to Join\" (choose \"USB Only\" if prompted).", "На iPhone откройте «Настройки» → «Режим модема» и включите «Разрешать другим». Если появится выбор, нажмите «Только USB»."),
            t("Important on macOS: System Settings → Network → iPhone USB → uncheck \"Disable unless needed\", otherwise macOS sleeps the USB link while Wi-Fi is active.", "На Mac откройте «Системные настройки» → «Сеть» → «iPhone USB». Снимите флажок «Отключать, если не требуется», чтобы USB оставался доступным при работающем Wi-Fi.")
        ]
    }

    public var guideAndroidTitle: String {
        t("2. Android over USB", "2. Android по USB")
    }
    public var guideAndroidStep1: String {
        t("Install BetterTether once (universal binary for Intel & Apple Silicon — no Xcode, Homebrew, or SIP disable needed):", "Установите BetterTether для Mac с процессором Intel или Apple Silicon.")
    }
    public var guideAndroidStep2: String {
        t("Connect Android via USB cable and enable: Settings → Hotspot & tethering → \"USB tethering\".", "Подключите телефон по USB и включите USB-модем в настройках точки доступа на Android.")
    }
    public var guideAndroidStep3: String {
        t("Run whenever you connect (runs in background — you can close Terminal):", "При каждом подключении запустите команду. После запуска Терминал можно закрыть.")
    }
    public var guideAndroidStep4: String {
        t("When finished, stop the background daemon:", "Когда закончите, остановите фоновый процесс.")
    }
    public var guideAndroidStep5: String {
        t("GUI alternative: download BetterTether.dmg (lives in menu bar) or share Android internet via Wi-Fi hotspot.", "Можно также скачать BetterTether.dmg с управлением из строки меню или включить точку доступа Wi-Fi на Android.")
    }

    public var guideCombosTitle: String {
        t("3. Recommended Setups (2–3 links)", "3. Варианты подключения")
    }
    public var guideCombosSteps: [String] {
        [
            t("2 channels without extra software: Home Wi-Fi + iPhone USB (or Android Wi-Fi hotspot + iPhone USB — full speed of both links).", "Основная сеть Wi-Fi и резервный iPhone по USB работают одновременно без дополнительных программ."),
            t("3 channels simultaneously: Home Wi-Fi + iPhone USB + Android USB via BetterTether — all monitored in parallel.", "Можно одновременно проверять Wi-Fi, iPhone по USB и Android по USB с BetterTether."),
            t("Note on Bluetooth: starting with macOS 12 Monterey, Apple removed Bluetooth PAN tethering, so use USB or Wi-Fi for backups.", "Для резерва используйте USB или Wi-Fi.")
        ]
    }

    public var guideFeaturesTitle: String {
        t("4. LinkPulse Features", "4. Как работает LinkPulse")
    }
    public var guideFeaturesSteps: [String] {
        [
            t("Set your primary network and add backup networks or devices in order. LinkPulse tries the first available backup and moves on if the connection fails.", "Выбери основную сеть и добавь резервы в нужном порядке. Если первый канал недоступен или не работает, LinkPulse попробует следующий."),
            t("In Checks & switching, choose how often to test and how many consecutive failures trigger a switch. Turn on Automatic switching on the dashboard. Switching can interrupt a call.", "В разделе «Проверки и переключение» задай частоту проверок и число неудачных замеров подряд. Включи «Автопереключение» на главном экране. Смена сети может прервать звонок."),
            t("An orange warning beside the current network means no backup is available. Open LinkPulse to see why. A nearby Wi-Fi network still needs an internet check on connection.", "Оранжевый треугольник рядом с именем сети означает, что резерв недоступен. Открой LinkPulse, чтобы узнать причину. Интернет в другой сети Wi-Fi можно проверить только при подключении."),
            t("Turn off Automatic switching for monitoring only. To block manual switches as well, choose More → Lock connection. Open Charts and history for details.", "Для наблюдения выключи автопереключение. Чтобы исключить и ручную смену сети, выбери «… → Закрепить подключение». Подробности есть в разделе «Графики и история»."),
            t("Comfort Score (0–100) — logarithmic download speed base minus penalties for packet loss (−2.5 per %), high ping (>60 ms), and jitter (>20 ms).", "Оценка от 0 до 100 учитывает скорость приёма данных, потери пакетов, задержку и её колебания."),
            t("Quit & Restore Network attempts to undo changes made by LinkPulse. Pending restoration is retried at launch.", "При выходе LinkPulse пытается вернуть исходные настройки сети. Если это не удалось, приложение повторит попытку при следующем запуске.")
        ]
    }

    public var guideFaqTitle: String {
        t("5. Troubleshooting (FAQ)", "5. Если что-то не работает")
    }
    public var guideFaqSteps: [String] {
        [
            t("iPhone USB shows \"Not Connected\": keep the Personal Hotspot screen open on iPhone for 5s, uncheck \"Disable unless needed\" in macOS Network settings, and verify APN is set to \"internet\" under Cellular Data Network → Personal Hotspot.", "Если Mac не видит iPhone по USB, оставьте на телефоне открытым экран «Режим модема» на несколько секунд. Проверьте подключение iPhone USB в настройках сети Mac."),
            t("Speed shows \"—\": the link was just connected or is still probing. Click the ⚡ button at the top for an immediate test.", "Прочерк вместо скорости означает, что измерений пока нет. Нажмите ⚡ вверху, чтобы измерить скорость вручную."),
            t("Mobile data is crawling (~0.2 Mbps) during a blackout: try switching the phone from 4G/LTE to 3G or selecting another carrier in national roaming.", "Если мобильный интернет работает медленно, проверьте уровень сигнала и доступность сотовых данных у оператора.")
        ]
    }

    // MARK: - Route Diagnostics
    public var routeDiagTitle: String { t("Route Diagnostics", "Диагностика маршрута") }
    public var routeDiagToggle: String { t("Route diagnostics (Hop trace)", "Проверка маршрута") }
    public var routeDiagToggleDesc: String {
        t("Adds a manual hop-by-hop check button in the header. Zero background or battery impact.", "Добавляет в верхнюю панель кнопку проверки маршрута. Проверка запускается вручную.")
    }
    public var routeDiagTraceButton: String { t("Trace", "Проверить") }
    public var routeDiagStopButton: String { t("Stop", "Стоп") }
    public var routeDiagIcmpLimit: String { t("ICMP limit", "Лимит ICMP") }
    public var routeDiagIcmpLimitHelp: String {
        t("This intermediate router rate-limits pings, while downstream hops respond normally.", "Этот узел ограничивает ответы на пинг. Следующие узлы отвечают нормально.")
    }
}
