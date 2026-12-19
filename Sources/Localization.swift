import Foundation

public enum AppLanguage: String, Codable, CaseIterable, Identifiable {
    case en = "en"
    case uk = "uk"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .en: return "English"
        case .uk: return "Українська"
        }
    }
}

public struct L10n {
    public let lang: AppLanguage

    public init(lang: AppLanguage) {
        self.lang = lang
    }

    func t(_ en: String, _ uk: String) -> String {
        lang == .uk ? uk : en
    }

    // MARK: - Status & Kinds
    public func statusLabel(_ status: ChannelStatus) -> String {
        switch status {
        case .healthy: return t("Excellent", "Відмінно")
        case .degraded: return t("Weak", "Слабко")
        case .offline: return t("Offline", "Немає мережі")
        case .probing: return t("Probing", "Перевірка")
        }
    }

    public func kindShortLabel(_ kind: ChannelKind) -> String {
        switch kind {
        case .wifi: return "Wi-Fi"
        case .iphoneUSB: return "iPhone"
        case .androidUSB: return "Android"
        case .ethernet: return "Ethernet"
        case .bluetooth: return "Bluetooth"
        case .other: return t("Network", "Мережа")
        }
    }

    public func speedtestIntervalTitle(_ option: SpeedtestIntervalOption) -> String {
        switch option {
        case .fifteenSeconds: return secShort(15)
        case .thirtySeconds: return secShort(30)
        case .oneMinute: return t("1 min", "1 хв")
        case .twoMinutes: return t("2 min", "2 хв")
        case .fiveMinutes: return t("5 min", "5 хв")
        case .manualOnly: return t("Manual", "Вручну")
        }
    }

    public func presetTitle(_ preset: SettingsPreset) -> String {
        switch preset {
        case .eco: return t("Eco", "Економ")
        case .balanced: return t("Balanced", "Баланс")
        case .max: return t("Max", "Максимум")
        }
    }

    // MARK: - Chart Metrics
    public var chartScore: String { t("Score", "Бал") }
    public var chartPing: String { t("Ping", "Пінг") }
    public var chartSpeed: String { t("Speed", "Швидкість") }
    public var unitMbps: String { t("Mbps", "Мбіт/с") }
    public var unitMs: String { t("ms", "мс") }
    public var chartMin: String { t("Min", "Мін") }
    public var chartAvg: String { t("Avg", "Сер") }
    public var chartMax: String { t("Max", "Макс") }
    public var collectingSamples: String { t("Collecting samples...", "Збір даних...") }

    // MARK: - Header & Tooltips
    public var tooltipAuto: String {
        t("Auto — automatically switch to the best channel", "Auto — автоматичне перемикання на найкращий канал")
    }
    public var tooltipLock: String {
        t("Lock — keep current channel fixed (right-click for a timer)", "Lock — зафіксувати поточний канал (правий клік для таймера)")
    }
    public var tooltipPause: String {
        t("Pause — disable auto-switching, monitoring only", "Pause — зупинити автоперемикання, лише моніторинг")
    }
    public var tooltipSpeedtest: String {
        t("Test all connections, including those with limits", "Перевірити всі канали, включно з лімітованими")
    }
    public var tooltipGuide: String {
        t("Setup guide & tips", "Довідка та поради з підключення")
    }
    public var tooltipSettings: String {
        t("Settings", "Налаштування")
    }

    // MARK: - Auth Banner
    public var authTitle: String {
        t("Network switching permission needed", "Потрібен дозвіл на зміну мереж")
    }
    public var authSubtitle: String {
        t("Approve once with password — automatic afterwards", "Підтверди 1 раз паролем — далі все автоматично")
    }
    public var authAllow: String { t("Allow", "Дозволити") }

    // MARK: - Hero & Metrics
    public var activeBadge: String { t("ACTIVE", "АКТИВНИЙ") }
    public var scoreWord: String { t("score", "бал") }
    public var metricSpeed: String { t("Speed", "Швидкість") }
    public var metricPing: String { t("Ping", "Пінг") }
    public var metricLoss: String { t("Loss", "Втрати") }
    public var graphLabel: String { t("Graph", "Графік") }
    public var homeWiFiTooltip: String {
        t("Mark as Home Wi-Fi (priority failback)", "Позначити як домашній Wi-Fi (пріоритетне повернення)")
    }
    public var renameTooltip: String { t("Rename channel", "Перейменувати канал") }

    // MARK: - Backup Channels & Events
    public func backupChannelsHeader(_ count: Int) -> String {
        t("Backup channels (\(count))", "Резервні канали (\(count))")
    }
    public func ecoMultiplierBadge(_ mult: Int) -> String {
        t("×\(mult) eco", "×\(mult) економ")
    }
    public var ecoMultiplierTooltip: String {
        t("Backups are polled less often while primary channel is healthy", "Резерви перевіряються рідше, поки основний канал стабільний")
    }
    public var speedTestRunning: String { t("Speed test...", "Тест швидкості...") }
    public var probingRunning: String { t("Probing...", "Перевірка...") }
    public func lossSummary(_ pct: Int) -> String {
        t("loss \(pct)%", "втрати \(pct)%")
    }
    public var selectButton: String { t("Select", "Обрати") }
    public var renamePlaceholder: String { t("e.g. Phone 1 or Home Router", "Наприклад: Телефон 1 або Роутер") }
    public var okButton: String { t("OK", "ОК") }
    public var noBackupTitle: String { t("No backup channels", "Немає резервних каналів") }
    public var noBackupSubtitle: String {
        t("Plug in a smartphone via USB or open Guide to set up a backup link.", "Підключи смартфон через USB або відкрий Довідку, щоб налаштувати 2-й канал.")
    }
    public var guideButton: String { t("Guide", "Довідка") }
    public var recentSwitches: String { t("Recent switches", "Останні перемикання") }
    public var searchingInterfaces: String { t("Searching for network interfaces...", "Пошук мережевих інтерфейсів...") }
    public var quitAndRestore: String { t("Quit & Restore Network", "Вимкнути і повернути як було") }

    // MARK: - Switch Reasons & Notifications
    public var reasonManual: String { t("Manual", "Вручну") }
    public var reasonLinkLost: String { t("Connection lost", "Обрив зв'язку") }
    public func reasonPacketLoss(_ pct: Int) -> String {
        t("Packet loss \(pct)%", "Втрати \(pct)%")
    }
    public var reasonHomeRecovered: String { t("Home Wi-Fi recovered", "Повернувся домашній Wi-Fi") }
    public func reasonFaster(newScore: Int, oldScore: Int) -> String {
        t("Faster (score \(newScore) vs \(oldScore))", "Швидше (бал \(newScore) проти \(oldScore))")
    }
    public var reasonAutoSwitch: String { t("Auto-switch", "Автоперемикання") }
    public var notifHomeTitle: String { t("Home Wi-Fi is back!", "Домашній Wi-Fi знову працює!") }
    public func notifHomeBody(_ name: String) -> String {
        t("Traffic restored to \(name)", "Трафік повернено на \(name)")
    }
    public func notifSwitchedTitle(_ name: String) -> String {
        t("LinkPulse: switched to \(name)", "LinkPulse: перемкнено на \(name)")
    }
    public var notifAuthGranted: String { t("Auto-switching authorized", "Автоперемикання дозволено") }
    public var errInstallRule: String { t("Failed to install system rule", "Не вдалося встановити системне правило") }
    public var errAuthRequired: String { t("One-time permission required in menu", "Потрібен одноразовий дозвіл у меню") }
    public func errNoGateway(_ iface: String) -> String {
        t("No gateway for \(iface)", "Немає шлюзу для \(iface)")
    }

    // MARK: - Settings
    public var settingsTitle: String { t("Settings", "Налаштування") }
    public var backButton: String { t("Back", "Назад") }
    public var languageLabel: String { t("Language", "Мова") }
    public var presetsHeader: String { t("Presets (1 click)", "Профілі (1 клік)") }
    public var presetEcoSub: String { t("10s / 256KB", "10с / 256КБ") }
    public var presetBalancedSub: String { t("5s / 512KB", "5с / 512КБ") }
    public var presetMaxSub: String { t("3s / 1MB", "3с / 1МБ") }
    public var basicHeader: String { t("Basic", "Основні") }
    public var homeWiFiLabel: String { t("Home Wi-Fi (priority failback)", "Домашній Wi-Fi (пріоритетне повернення)") }
    public var homeWiFiPlaceholder: String { t("e.g. Home_WiFi", "Наприклад: Home_WiFi") }
    public var saveButton: String { t("Save", "Зберегти") }
    public func useCurrentWiFi(_ ssid: String) -> String {
        t("Use current Wi-Fi: \(ssid)", "Взяти поточний Wi-Fi: \(ssid)")
    }
    public var speedtestFreqLabel: String { t("Speed test interval", "Частота заміру швидкості") }
    public var payloadSizeLabel: String { t("Test payload size", "Розмір тестового пакета") }
    public var compactMenuBarLabel: String {
        t("Compact Menu Bar (dot and Mbps only)", "Компактний вигляд у Menu Bar (лише точка і Мбіт)")
    }
    public var advancedHeader: String { t("Advanced", "Розширені") }
    public var primaryCheckIntervalLabel: String {
        t("Primary channel check interval", "Інтервал перевірки основного каналу")
    }
    public var adaptiveBackupLabel: String { t("Adaptive backup probing", "Адаптивне опитування резервів") }
    public var adaptiveBackupDesc: String {
        t("Polls backup channels less frequently while primary is healthy (≥70 score), saving battery and cellular data.", "Рідше перевіряє резервні канали, коли основний стабільний (≥70 балів), заощаджуючи батарею та трафік.")
    }
    public var packetsPerPingLabel: String { t("Ping packets per check", "Пакетів в одному пінгу") }
    public var pingHostLabel: String { t("Ping target host", "Хост для перевірки пінгу") }
    public var lossThresholdLabel: String {
        t("Emergency packet loss threshold:", "Поріг втрат для аварійного переходу:")
    }
    public var cooldownLabel: String { t("Anti-flap cooldown", "Пауза від смикання (Cooldown)") }
    public var resetDefaultsButton: String { t("Reset to defaults", "Скинути налаштування") }
    public var ruleInstalled: String { t("System rule installed", "Системне правило встановлено") }
    public var ruleMissing: String { t("Permission not granted", "Дозвіл не надано") }
    public var ruleExplanation: String {
        t("For USB only. This grants your account passwordless changes to network service order and the default route until the rule is removed.", "Для USB. Ваш обліковий запис зможе без пароля змінювати порядок мереж і основний маршрут до видалення правила.")
    }
    public var removeRuleButton: String { t("Remove system rule", "Видалити системне правило") }
    public var allowRuleButton: String { t("Allow auto-switching (one-time)", "Дозволити автоперемикання (1 раз)") }
    public var wifiLocationHint: String {
        t("macOS 14+ hides Wi-Fi SSID without Location access. You can still star any interface (🏠) on the dashboard without it.", "macOS 14+ приховує ім'я Wi-Fi без доступу до геолокації. Ви все одно можете позначити інтерфейс (🏠) на головному екрані без неї.")
    }
    public var allowWiFiLocationButton: String {
        t("Allow Location for Wi-Fi SSID", "Дозволити геолокацію для імені Wi-Fi")
    }
    public func secShort(_ s: Int) -> String { t("\(s)s", "\(s)с") }
    public func secFull(_ s: Int) -> String { t("\(s) sec", "\(s) сек") }
    public func packetsShort(_ n: Int) -> String { t("\(n) pkts", "\(n) пак.") }
    public func sizeKB(_ kb: Int) -> String {
        if kb >= 1024 {
            return t("\(kb / 1024) MB", "\(kb / 1024) МБ")
        }
        return t("\(kb) KB", "\(kb) КБ")
    }

    // MARK: - Setup Guide (5 Sections)
    public var guideTitle: String { t("Guide & Tips", "Довідка та поради") }
    public var copyButton: String { t("Copy", "Копіювати") }
    public var copiedButton: String { t("Copied", "Скопійовано") }

    public var guideIPhoneTitle: String {
        t("1. iPhone over USB (Intel & Apple Silicon)", "1. Підключення iPhone через USB (Intel і Apple Silicon)")
    }
    public var guideIPhoneSteps: [String] {
        [
            t("Connect iPhone to your Mac via USB cable and tap \"Trust\" on the phone.", "Підключи iPhone кабелем до Mac і натисни «Довіряти» на екрані смартфона."),
            t("Turn off Wi-Fi on the iPhone so it shares cellular data instead of a dead router.", "Вимкни Wi-Fi на iPhone (щоб роздавав мобільний інтернет, а не роутер)."),
            t("On iPhone: Settings → Personal Hotspot → \"Allow Others to Join\" (choose \"USB Only\" if prompted).", "На iPhone: Параметри → Власний хот-спот → «Дозволити доступ» (якщо запитає — вибери «Лише USB»)."),
            t("Important on macOS: System Settings → Network → iPhone USB → uncheck \"Disable unless needed\", otherwise macOS sleeps the USB link while Wi-Fi is active.", "Важливо на macOS: Системні параметри → Мережа → iPhone USB → зніми галочку «Вимкнути, якщо не використовується», інакше Mac гаситиме USB-мережу за активного Wi-Fi.")
        ]
    }

    public var guideAndroidTitle: String {
        t("2. Android over USB", "2. Підключення Android через USB")
    }
    public var guideAndroidStep1: String {
        t("Install BetterTether once (universal binary for Intel & Apple Silicon — no Xcode, Homebrew, or SIP disable needed):", "Один раз встанови BetterTether (готовий бінарник для Intel і Apple Silicon — без Xcode, Homebrew і вимкнення SIP):")
    }
    public var guideAndroidStep2: String {
        t("Connect Android via USB cable and enable: Settings → Hotspot & tethering → \"USB tethering\".", "Підключи Android кабелем до Mac і ввімкни на смартфоні: Налаштування → Точка доступу й модем → «USB-модем».")
    }
    public var guideAndroidStep3: String {
        t("Run whenever you connect (runs in background — you can close Terminal):", "Запускай щоразу при підключенні (у фоні — вікно Термінала можна закривати):")
    }
    public var guideAndroidStep4: String {
        t("When finished, stop the background daemon:", "Коли завершив роботу — зупини процес:")
    }
    public var guideAndroidStep5: String {
        t("GUI alternative: download BetterTether.dmg (lives in menu bar) or share Android internet via Wi-Fi hotspot.", "Альтернатива без термінала: завантаж BetterTether.dmg (живе у треї) або роздавай інтернет з Android через Wi-Fi.")
    }

    public var guideCombosTitle: String {
        t("3. Recommended Setups (2–3 links)", "3. Рекомендовані зв'язки (2–3 канали)")
    }
    public var guideCombosSteps: [String] {
        [
            t("2 channels without extra software: Home Wi-Fi + iPhone USB (or Android Wi-Fi hotspot + iPhone USB — full speed of both links).", "2 канали без додаткових програм: домашній Wi-Fi + iPhone через USB (або Android через Wi-Fi + iPhone через USB — повна швидкість обох каналів)."),
            t("3 channels simultaneously: Home Wi-Fi + iPhone USB + Android USB via BetterTether — all monitored in parallel.", "3 канали одночасно: домашній Wi-Fi + iPhone через USB + Android через USB з BetterTether — усе моніториться паралельно."),
            t("Note on Bluetooth: starting with macOS 12 Monterey, Apple removed Bluetooth PAN tethering, so use USB or Wi-Fi for backups.", "Примітка про Bluetooth: починаючи з macOS 12 Monterey Apple прибрала системну підтримку Bluetooth-модема (Bluetooth PAN), тому для резерву на Mac використовуються USB та Wi-Fi.")
        ]
    }

    public var guideFeaturesTitle: String {
        t("4. LinkPulse Features", "4. Функції LinkPulse")
    }
    public var guideFeaturesSteps: [String] {
        [
            t("Auto (↻) follows the selected policy. An emergency requires two bad checks and a fresh backup. Switching can interrupt active sessions.", "Auto (↻) враховує обрану стратегію. Для аварійного переходу потрібні дві невдалі перевірки та перевірений резерв. Активні сеанси можуть перерватися."),
            t("Lock (🔒) — freezes the active link during important calls (Zoom / Meet) while continuing background monitoring.", "Lock (🔒) — заморожує поточний канал на час важливого дзвінка (Zoom / Meet), при цьому моніторинг інших каналів триває."),
            t("Pause (⏸) — disables auto-switching while keeping live monitoring and manual 1-click switching.", "Pause (⏸) — вимикає автоперемикання, залишаючи лише моніторинг і ручний вибір."),
            t("Home Wi-Fi (🏠) — mark your home network and choose Prefer home Wi-Fi to return after three stable checks.", "Домашній Wi-Fi (🏠) — познач мережу та вибери пріоритет домашнього Wi-Fi для повернення після трьох стабільних перевірок."),
            t("Comfort Score (0–100) — logarithmic download speed base minus penalties for packet loss (−2.5 per %), high ping (>60 ms), and jitter (>20 ms).", "Бал комфорту (0–100) — рахується від швидкості завантаження (логарифмічна шкала) мінус штрафи за втрати пакетів (−2.5 за кожен %), високий пінг (>60 мс) і джиттер (>20 мс)."),
            t("Quit & Restore Network attempts to undo changes made by LinkPulse. Pending restoration is retried at launch.", "Під час виходу LinkPulse скасовує власні зміни. Якщо це не вдасться, програма повторить спробу під час запуску.")
        ]
    }

    public var guideFaqTitle: String {
        t("5. Troubleshooting (FAQ)", "5. Часті проблеми (FAQ)")
    }
    public var guideFaqSteps: [String] {
        [
            t("iPhone USB shows \"Not Connected\": keep the Personal Hotspot screen open on iPhone for 5s, uncheck \"Disable unless needed\" in macOS Network settings, and verify APN is set to \"internet\" under Cellular Data Network → Personal Hotspot.", "iPhone USB у статусі «Не підключено»: відкрий «Власний хот-спот» на екрані iPhone на 5 секунд, перевір що в Системних параметрах знято галочку «Вимкнути, якщо не використовується», а в Параметри → Стільникові дані → Власний хот-спот вказано APN internet."),
            t("Speed shows \"—\": the link was just connected or is still probing. Click the ⚡ button at the top for an immediate test.", "Замість швидкості прочерк «—»: канал щойно підключився або ще триває замір. Натисни кнопку ⚡ зверху для позачергового тесту."),
            t("Mobile data is crawling (~0.2 Mbps) during a blackout: try switching the phone from 4G/LTE to 3G or selecting another carrier in national roaming.", "Під час блекауту мобільний інтернет ледве вантажить (0.2 Мбіт/с): на смартфоні спробуй тимчасово перемкнути мережу з 4G/LTE на 3G або обрати іншого оператора в нацроумінгу.")
        ]
    }

    // MARK: - Route Diagnostics
    public var routeDiagTitle: String { t("Route Diagnostics", "Діагностика маршруту") }
    public var routeDiagToggle: String { t("Route diagnostics (Hop trace)", "Діагностика маршруту (хопи)") }
    public var routeDiagToggleDesc: String {
        t("Adds a manual hop-by-hop check button in the header. Zero background or battery impact.", "Додає кнопку ручної перевірки хопів у шапку. Не впливає на батарею та роботу у фоні.")
    }
    public var routeDiagTraceButton: String { t("Trace", "Перевірити") }
    public var routeDiagStopButton: String { t("Stop", "Зупинити") }
    public var routeDiagIcmpLimit: String { t("ICMP limit", "Ліміт ICMP") }
    public var routeDiagIcmpLimitHelp: String {
        t("This intermediate router rate-limits pings, while downstream hops respond normally.", "Цей проміжний роутер обмежує відповіді на ping, але далі маршрут працює нормально.")
    }
}
