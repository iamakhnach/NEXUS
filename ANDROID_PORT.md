# NEXUS для Android: архитектурный аудит и план портирования

Версия документа: 1.0 (аудит кода версии приложения 1.0.0). Исходный код при аудите не менялся.

**Как читать пометки.**
- **[Факт]**: подтверждено чтением кода или документации репозитория.
- **[Оценка]**: расчёт по коду, но не измерение.
- **[Не проверено]**: допущение о внешних технологиях (Swift SDK for Android, библиотеки, политики Google). Каждое такое допущение закрывается в Этапе 0 (спайки), прежде чем на него опирается код.

---

## Состояние реализации (16.12.2026)

Первая версия из раздела 1.1 написана и собирается в APK; подробности в `android/README.md`. Отличие от плана: вместо переноса файлов в общий модуль `NEXUSCore` общие файлы подключены символическими ссылками, десктопные исходники не менялись. Swift runtime, Foundation и SwiftTerm под Android arm64 собираются; `libnexuscore.so` около 60 МБ, APK около 28 МБ. На телефоне проверена часть функций (см. «Ограничения» в `android/README.md`).

## 1. Резюме

1. **Ядро уже почти отделено от UI.** [Факт] В `Sources/NEXUSKit/Infrastructure` лежит 12 838 строк, из них 10 696 импортируют только Foundation. 300 из 311 верхнеуровневых типов там объявлены `public`. Транспортные границы уже оформлены протоколами: `SecretStore`, `AgentTransport`, `RemoteExecutor`, `AIChatTransport`, `AISearchHTTP`, `SystemNotifier`, `TerminalHost`. Выделить общее ядро можно без переписывания логики.
2. **Главный блокер один: SSH работает через процесс `/usr/bin/ssh`.** [Факт] `SSHSession`, `ProcessRunner`, `SSHStream`, `SFTPClient`, `HostKeyVerifier` (`ssh-keyscan`, `ssh-keygen`), askpass и PTY терминала построены на `Foundation.Process` и системном OpenSSH. На Android этого нет. Нужен второй транспорт: SSH-библиотека внутри процесса. Всё остальное (метрики, агент, админ-скрипты, AI Studio, SFTP-протокол, парсеры) переносится как есть.
3. **Терминал переносится лучше, чем ожидалось.** [Факт] Эмулятор SwiftTerm 1.99.6 (Terminal, парсер, Kitty, Sixel, iTerm2) состоит из платформенно-независимого ядра. В нём уже есть слой `Portable/` (`TerminalRenderSnapshot`, `TerminalRasterImage`), ветки `canImport(Android)` и запасной декодер PNG. От Apple зависят только `Apple/` и `Mac/` (отрисовка, ввод), примерно 46 файлов.
4. **Рекомендуемая архитектура: общее ядро на Swift + нативный интерфейс на Kotlin/Jetpack Compose.** Ядро собирается Swift SDK for Android в `libnexus_core.so`. Интерфейс на Kotlin, потому что экраны macOS (боковая панель, раскладка окон, `NSViewRepresentable`) на телефон не переносятся. Терминал отрисовывается собственным Android-представлением поверх снимков состояния SwiftTerm.
5. **Десктоп не ломается по построению.** Все изменения идут в три шага: (а) новый таргет `NEXUSCore` получает файлы перемещением, `NEXUSKit` делает `@_exported import NEXUSCore`; (б) за новыми протоколами транспорта десктоп по-прежнему использует OpenSSH; (в) после каждого коммита проходит весь `swift run NEXUSChecks` (8 721 строка проверок) без правки самих проверок.
6. **Серверная часть не меняется.** Go-агент, формат JSON Lines, скрипты метрик, `servers.json` и другие форматы данных остаются прежними. Это и есть обратная совместимость.
7. **Самые большие риски** (раздел 14): зрелость Swift SDK for Android, размер APK (среда выполнения Swift, Foundation), подсветка редактора (JavaScriptCore недоступен), фоновые SSH-соединения при Doze и ограничениях foreground-сервисов.

### 1.1. Объём первой версии (решение владельца)

Обязательно: **терминал, лёгкий дашборд, процессы и службы, файловый менеджер, команды.** Плюс то, без чего они не работают: серверы и профили, SSH, проверка ключа хоста, хранение секретов.

| Функция | Что входит в первую версию | Что откладывается |
|---|---|---|
| Серверы и SSH | профили, пароль и ключи (импорт через SAF), строгая проверка ключа хоста, ProxyJump, переподключение | ssh-agent (на Android его нет), создание аппаратных ключей |
| Терминал | вкладки, Kitty, Sixel, iTerm2, доп. клавиши, выделение, масштаб, tmux-опция, поиск | разделение на панели, локальный терминал |
| Лёгкий дашборд | CPU, память, диск, сеть, нагрузка, uptime, температура и GPU если есть; опрос по `exec` без агента; мини-графики последних минут | история через Go-агент, страница «Метрики», отчёт о сервере |
| Процессы и службы | список, поиск и сортировка, завершить процесс; службы systemd: статус, start/stop/restart, журнал | планировщик, пользователи, сеть, питание |
| Файловый менеджер | обзор каталогов, скачать, загрузить (SAF), создать, переименовать, удалить, права, очередь передач с докачкой, просмотр небольших текстовых файлов | редактор конфигов с подсветкой |
| Команды | библиотека команд с поиском, избранное, свои команды, запуск в терминале или с выводом на экран, подтверждение опасных | сценарии (`ScenarioData`) |

Не входят в первую версию: AI Studio, редактор конфигов с подсветкой, агент и страница «Метрики», уведомления в фоне и foreground-сервис (только режим «на экране» и переподключение при возврате).

Что это упрощает: не нужны QuickJS, oniguruma, SQLite (`CSQLite`), OkHttp, PDF и подсветка. Не нужен Foreground Service. Размер APK и число рисков заметно меньше. Разделы ниже описывают полную картину; для первой версии действует этот объём и план из раздела 13.0.

---

## 2. Текущий технологический стек

### 2.1. Состав репозитория

| Часть | Технологии | Объём |
|---|---|---|
| Приложение | Swift 5.9+ (пакет `swift-tools-version:5.9`, зависимость требует 6.2), SwiftUI, AppKit, Combine, Swift Concurrency | `NEXUSKit` 37 632 строки, `NEXUS` 5 строк |
| Проверки | исполняемый таргет `NEXUSChecks` (XCTest недоступен без Xcode) | 8 721 строка, 33 файла |
| Терминал | `Vendor/SwiftTerm` (1.99.6, MIT, локальная копия с правками NEXUS) | 83 131 строка |
| Агент на сервере | Go 1.27, `modernc.org/sqlite` (без CGO), статические бинарники linux/amd64 и linux/arm64 | 3 556 строк, 15 МБ бинарников |
| Данные | JSON-файлы (`servers.json`, `state.json`, `themes.json`, ...), SQLite (`ai-chat`, база чата) | `Application Support/NEXUS` |
| Секреты | macOS Keychain (`SecItem*`) | `SecretStore.swift`, 74 строки |
| Сеть | системный `ssh`, `ssh-keyscan`, `ssh-keygen`; `URLSession` для HTTP (чат с llama.cpp, веб-поиск) | |
| Редактор | JavaScriptCore + vscode-textmate + vscode-oniguruma (WASM) | `TextMateEngine.swift`, 2,1 МБ ресурсов |
| Графики | Swift Charts | 6 файлов |
| Уведомления | `UserNotifications` | 1 файл |
| Локализация | `ru.lproj/Localizable.strings` (2 787 строк), единственный язык | |
| Сборка | SwiftPM, скрипты `make-app.sh`, `make-dmg.sh`, `build-agent.sh` | |

### 2.2. Слои `NEXUSKit` (строки кода)

| Слой | Строк | Зависимость от платформы |
|---|---|---|
| `Infrastructure` | 12 838 | почти нет: Process (4 файла), Security (1), SQLite3 (1), PDFKit (1), CryptoKit (4), AppKit/звук (3), OSLog (1) |
| `Features` | 22 869 | 45 файлов без UI-импортов (7 588 строк, в основном Store/Service), 55 файлов с SwiftUI/AppKit/Charts/SwiftTerm |
| `DesignSystem` | 612 | SwiftUI/AppKit, тема на HEX-строках из JSON переносима |
| `Navigation` | 619 | SwiftUI, окно macOS |
| `Core` | 344 | Foundation (+ Darwin), модели `ServerProfile`, `AppSection`, форматтеры |
| `App` | 350 | SwiftUI, AppKit |

### 2.3. Внешние зависимости и что с ними делать на Android

| Зависимость | Где | Судьба на Android |
|---|---|---|
| Foundation | везде | доступна в Swift SDK for Android [Не проверено: полнота `FoundationNetworking`, Bundle и локализации] |
| Combine | 24 файла Features, 3 Infrastructure | в ядро не переносить; в ядре события через `AsyncStream`; ObservableObject остаются только в `NEXUSKit` для десктопа |
| SwiftUI / AppKit / Charts | UI | заменяются Compose |
| SwiftTerm | терминал | ядро (`Terminal`, парсеры) переиспользуется; `Apple/`, `Mac/`, Metal заменяются |
| `Process` / `Pipe` | 4 файла SSH/SFTP | за протоколом `SSHTransport`; на Android реализация через libssh2 |
| Security (Keychain) | `SecretStore` | реализация через Android Keystore, протокол уже есть |
| SQLite3 | `AIChatDatabase` | собрать amalgamation как C-таргет `CSQLite` (системный libsqlite для NDK недоступен как стабильный API) |
| CryptoKit | 4 файла | `swift-crypto` (источник-совместимый `import Crypto`) |
| PDFKit | `AIAttachmentReader` | Android: извлечение текста через Kotlin (`PdfRenderer` не даёт текст; нужна библиотека, например PdfBox-Android) или временно без PDF |
| JavaScriptCore | `TextMateEngine` | QuickJS-ng + нативный oniguruma вместо WASM (раздел 9.8) |
| OSLog | `Log.swift` (8 строк) | тонкая обёртка с `#if os(Android)` в logcat |
| UserNotifications | `MacSystemNotifier` | реализация `SystemNotifier` на стороне Kotlin |
| AVFoundation / звук | `AppSound`, `ClickSound` | вне ядра; на Android `SoundPool` или без звуков |
| `/usr/bin/unzip` | `EditorExtensions` | Kotlin `ZipFile` либо minizip |
| `URLSession` + `bytes.lines` (SSE) | `AIChat.swift` | протокол `HTTPTransport` с реализацией на OkHttp (раздел 9.5) |

---

## 3. Классификация модулей

Обозначения: **A** переиспользуется без изменений, **B** переиспользуется после небольшой адаптации (протокол вместо конкретного типа, условный импорт), **C** заменяется платформенной реализацией, **D** не переносится.

### 3.1. Infrastructure

| Модуль | Строк | Класс | Комментарий |
|---|---|---|---|
| `Monitoring/` (`MetricsParser`, `MetricsComputer`, `MetricsModels`, `MetricsScript`) | ~940 | **A** | Скрипт запускается на сервере, разбор на клиенте. Чистая логика |
| `Admin/` (`ProcessData`, `ServicesData`, `UsersData`, `NetworkData`, `SchedulerData`, `SchedulerSpec`, `PowerData`, `UserPermissions`, `AdminCore`) | ~1 700 | **A** | Генерация shell-команд и разбор вывода. Есть `ShellQuote` |
| `Automation/` (`CommandsData`, `ScenarioData`, `NotificationData`, `ConfigEditorCore`) | ~1 300 | **A**, `ConfigEditorCore` **B** (CryptoKit) | |
| `Agent/` (`AgentClient`, `AgentModels`) | ~400 | **A** | Протокол JSON Lines поверх `AgentTransport` |
| `Agent/AgentInstaller` | 278 | **B** | CryptoKit (SHA-256), пути к манифесту и бинарникам (ресурсы) |
| `AI/` (`AIModels`, `AIParsers`, `AIScripts`) | ~1 350 | **A** | Диагностика GPU/процессов на сервере |
| `AIStudio/` (чат, модели, GGUF, лог llama.cpp, поиск, телеметрия) | ~4 600 | **A**/**B** | `AIChat.swift` зависит от `URLSession` (**B**); `AIChatDatabase` от SQLite3 (**B**); `AIAttachmentReader` от PDFKit (**C**); `AIStudioStore`, `AIPerf`, `AIStudioSettings` от Combine (**B**) |
| `SFTP/SFTPProtocol`, `SFTPClient` | 860 | **B** | Протокол SFTP v3 чистый, конвейер запросов по номерам. Привязан к `Process`; нужно заменить транспорт на абстрактный байтовый канал |
| `SSH/SSHModels`, `SSHArguments` (разбор и проверка опций), `SSHClassifier` | ~600 | **A**/**B** | Проверка белого списка опций и классификация ошибок переиспользуются; сборка аргументов `ssh` остаётся только для десктопа |
| `SSH/SSHSession`, `ProcessRunner`, `SSHStream`, `Askpass`, `TerminalLaunch`, `HostKeyVerifier` | ~780 | **C** (десктоп) + новая реализация | Это и есть слой, который надо спрятать за протоколом |
| `Keychain/SecretStore` | 74 | протокол **A**, реализация **C** | |
| `Database/JSONFileStore` | 62 | **A** | Путь данных берётся из `AppPaths` (поддерживает переопределение каталога) |
| `System/` (`AppSound`, `ClickSound`, `NexusResources`) | ~240 | **D** для ядра | Звук и ресурсы пакета |
| `Logging/Log` | 8 | **B** | |

### 3.2. Features (логика без UI)

| Блок | Класс | Комментарий |
|---|---|---|
| `ConnectionManager`, `ServerConnection`, `ServerStore` | **B** | Ключевая точка. Содержат политику переподключения, лимит параллельных попыток (4), проверку здоровья. Нужно отделить от `ObservableObject` и от конкретного `SSHSession` |
| `MonitoringService`, `MetricsService`, `DashboardStore`, `ServerReport` | **B** | Логика опроса, хранение серий. `@Published` заменяется потоком событий |
| `FilesStore`, `TransferQueue` | **B** | Очередь передач, докачка. Нужен путь к файлам через абстракцию (SAF на Android) |
| `ProcessesStore`, `ServicesStore`, `NetworkStore`, `UsersStore`, `SchedulerStore`, `PowerStore`, `AdminWorkspace` | **B** | Тонкие обёртки над `Infrastructure/Admin` |
| `AgentManager`, `NotificationCenterStore`, `AIStudioHub`, `AIChatStore*`, `AIStore`, `AIServerMonitorStore` | **B** | Крупнейшие по объёму. Часть логики внутри `ObservableObject`; выносить по одной |
| `TerminalWorkspace`, `TerminalPane`, `SplitLayout`, `TerminalModels` | **B**/**C** | Модель вкладок и раскладки можно оставить общей, `TerminalPane` завязан на `NSView` |
| `ConfigEditorStore`, `EditorExtensions` | **B** | |

### 3.3. UI

`Features/*View.swift`, `DesignSystem/Components`, `Navigation`, `App` (около 15 000 строк, 55 файлов с UI-импортами плюс 29 файлов с AppKit): **D**. Не переносятся, пишутся на Compose. `Theme`/`ThemeStore` (палитры в JSON) переносятся как данные: ядро отдаёт HEX-палитру, Compose строит из неё `ColorScheme`.

### 3.4. Что можно взять без изменений (итог)

Около **10 700 строк Infrastructure и около 7 600 строк Features-логики** (≈ 18 000 строк, ≈ 48 % `NEXUSKit`) либо не требуют изменений, либо меняются мелко. Плюс весь Go-агент и ядро SwiftTerm (≈ 36 000 строк эмулятора без `Apple/`, `Mac/`; [Оценка]).

---

## 4. Зависимости от десктопной ОС (полный перечень блокеров)

| № | Зависимость | Где | Серьёзность | Решение |
|---|---|---|---|---|
| 1 | Запуск `/usr/bin/ssh` через `Process`, ControlMaster-сокет | `SSHSession`, `SSHArguments`, `ProcessRunner`, `SSHStream`, `SFTPClient` | **Блокер** | `SSHTransport` + libssh2 (раздел 8.1) |
| 2 | `ssh-keyscan`, `ssh-keygen` для проверки ключа хоста | `HostKeyVerifier` | **Блокер** | Отпечаток ключа хоста берётся из рукопожатия libssh2 |
| 3 | `SSH_ASKPASS`: ssh запускает бинарник NEXUS, тот читает Keychain | `Askpass` | Блокер | Не нужен: секрет передаётся в API аутентификации напрямую |
| 4 | Локальный PTY с `ssh` внутри (`LocalProcessTerminalView`) | `TerminalLaunch`, `NexusTerminalView`, `TerminalPane` | Блокер | PTY запрашивается на удалённом канале SSH |
| 5 | Локальный терминал (`$SHELL -il`) | `LocalTerminalHost` | Среднее | На Android не переносится как есть: `/system/bin/sh` без домашнего окружения. Опционально, не в MVP |
| 6 | Keychain | `SecretStore` | Блокер | Android Keystore (раздел 11) |
| 7 | `NSView`, `NSViewRepresentable`, Metal, CoreText | `Features/Terminal`, `SwiftTerm/Apple`, `Mac` | Блокер | Свой `View` на Android, снимки `TerminalRenderSnapshot` |
| 8 | ImageIO, CoreGraphics | `KittyGraphics` (ветка Apple) | Среднее | Ветка `canImport(PNG)` и внешний декодер (раздел 9.2) |
| 9 | JavaScriptCore | `TextMateEngine` | Среднее | QuickJS + нативный oniguruma |
| 10 | SQLite3 | `AIChatDatabase` | Среднее | `CSQLite` (amalgamation) |
| 11 | CryptoKit | 4 файла | Малое | `swift-crypto` |
| 12 | PDFKit | `AIAttachmentReader` | Малое | Kotlin-библиотека |
| 13 | UserNotifications | `NotificationCenterStore` | Малое | `SystemNotifier` реализуется в Kotlin |
| 14 | Combine / `@Published` | 27 файлов | Среднее | События через `AsyncStream`, в ядро Combine не попадает |
| 15 | `homeDirectoryForCurrentUser`, `~/.ssh/known_hosts`, `NSHomeDirectory`, `ProcessInfo.environment["NEXUS_DATA_DIR"]` | `SSHPaths`, `AppPaths` | Малое | Каталог данных передаётся при инициализации ядра |
| 16 | `Bundle.main`/`Bundle.module` (ресурсы, версия, локализация) | `L10n`, `NexusResources`, `AgentInstaller` | Среднее | Провайдер ресурсов внедряется при инициализации |
| 17 | `/usr/bin/unzip` | `EditorExtensions` | Малое | `ZipFile` в Kotlin |
| 18 | `signal(SIGPIPE, SIG_IGN)` | `ProcessRunner` | Малое | Нужен и на Android для сокетов, остаётся |
| 19 | Приложение без App Sandbox | `docs/LIMITATIONS.md` | Концептуальное | Android всегда в песочнице: доступ к файлам только через SAF |

---

## 5. Общее кроссплатформенное ядро

### 5.1. Что будет ядром

Новый таргет **`NEXUSCore`** (чистый Swift, только `Foundation`/`FoundationEssentials`, `swift-crypto`, `CSQLite` на не-Apple платформах):

```
NEXUSCore
├── Models        ServerProfile, AuthMethod, ConnectionState, AppSection, Fmt, NexusError
├── Platform      протоколы платформенных служб (раздел 5.3)
├── SSH           SSHEndpoint, SSHError, SSHClassifier, правила опций, HostKeyPolicy, SSHTransport (протокол)
├── SFTP          SFTPProtocol, SFTPClient (над ByteChannel), TransferQueue
├── Connection    ConnectionManager (политика переподключения, лимиты), ServerStore
├── Monitoring    скрипты, парсеры, вычисления, MonitoringService, MetricsService
├── Agent         AgentClient, AgentModels, AgentInstaller, AgentManager
├── Admin         процессы, службы, пользователи, сеть, планировщик, питание
├── Automation    команды, сценарии, уведомления (правила), ConfigEditorCore
├── AI            диагностика GPU/процессов
├── AIStudio      чат, реестр endpoint, GGUF, лог llama.cpp, поиск, БД, телеметрия
├── Storage       JSONFileStore, AppPaths (каталог передаётся извне)
├── Security      SecretStore (протокол), KnownHostsStore, Redactor
└── Localization  L10n (провайдер строк внедряется)
```

### 5.2. Что остаётся вне ядра

- `NEXUSKit` (десктоп): SwiftUI, AppKit, Charts, звук, `ObservableObject`-обёртки, `OpenSSHTransport`, `KeychainSecretStore`, `MacSystemNotifier`, терминал (`NexusTerminalView`).
- `Android` (Kotlin): Compose UI, Foreground Service, Keystore, SAF, уведомления, терминальное представление, `OkHttpTransport`.
- `SwiftTerm`: остаётся отдельным пакетом, ядро SwiftTerm используется обеими платформами.

### 5.3. Платформенные протоколы (новые и уже существующие)

| Протокол | Статус | Десктоп | Android |
|---|---|---|---|
| `SecretStore` | [Факт] есть | Keychain | Keystore (Kotlin, через мост) |
| `SystemNotifier` | [Факт] есть | `UserNotifications` | `NotificationManager` |
| `AgentTransport` | [Факт] есть | `SSHStream` | канал `exec` libssh2 |
| `RemoteExecutor`, `AIChatTransport`, `AISearchHTTP` | [Факт] есть | `ConnectionManager`, `URLSession` | то же, HTTP через OkHttp |
| `TerminalHost` | [Факт] есть | `LocalTerminalHost`, SSH-хост | SSH-хост |
| **`SSHTransport`** | новый | `OpenSSHTransport` (текущий код как есть) | `LibSSH2Transport` |
| **`ByteChannel`** | новый | пара `Pipe` | канал libssh2 |
| **`HTTPTransport`** | новый | `URLSession` | OkHttp через мост |
| **`ResourceProvider`** | новый | `Bundle.module` | assets APK |
| **`PlatformPaths`** | новый | `Application Support/NEXUS` | `Context.filesDir` |
| **`FileAccess`** | новый | `FileManager`/`NSOpenPanel` | SAF (`ContentResolver`) |
| **`ImageDecoder`** | новый | ImageIO | stb_image или `BitmapFactory` |

Контракт `SSHTransport` (набросок):

```swift
public protocol SSHTransport: Sendable {
    func connect(_ endpoint: SSHEndpoint, auth: SSHAuth, hostKey: HostKeyDecision) async throws -> SSHConnection
}
public protocol SSHConnection: Sendable {
    var state: AsyncStream<SSHConnectionState> { get }
    func exec(_ command: String, input: Data?, timeout: TimeInterval, maxOutput: Int) async throws -> ExecResult
    func openStream(_ command: String) throws -> ByteChannel          // агент, долгоживущие команды
    func openShell(term: String, cols: Int, rows: Int, command: String?) throws -> PTYChannel   // терминал
    func openSFTP() async throws -> ByteChannel                        // subsystem sftp
    func openDirectTCPIP(host: String, port: Int) throws -> ByteChannel // ProxyJump, туннели
    func disconnect() async
}
```

### 5.4. Сохранение обратной совместимости десктопа (правила миграции)

1. Перемещение файлов в `NEXUSCore` делается **git mv** отдельными коммитами «только перенос»; `NEXUSKit` получает `@_exported import NEXUSCore`, поэтому ни один `import` в `Features`/`Navigation` не меняется.
2. Типы, объявленные без `public` (в `Infrastructure` их 10 из 311), получают `public` по мере переноса. Типы в `Features`, которые обращаются к `internal` символам других слоёв, выявит компилятор при переносе. [Оценка: десятки точечных правок, не сотни.]
3. Десктопная реализация SSH остаётся **байт-в-байт тем же кодом**: `SSHSession` становится `OpenSSHTransport`, его аргументы командной строки и проверки (`StrictHostKeyChecking=yes`, `ProxyCommand=false`, белый список опций) не меняются.
4. `SFTPClient` и `SSHStream` переводятся на `ByteChannel` с десктопным адаптером над `Pipe`. Проверки `SFTPChecks`, `FilesIntegration`, `AgentIntegration`, `TerminalIntegration` (с настоящим `sshd` на localhost, `scripts/test-sshd.sh`) доказывают, что поведение не изменилось.
5. Форматы данных (`servers.json`, `state.json`, `themes.json`, `ai-*`, `known_hosts`, протокол агента, `schema` агента) **не меняются**. Любое новое поле добавляется как необязательное (`Codable` с `decodeIfPresent`), как делается в проекте и сейчас.
6. Критерий приёмки каждого коммита: `swift build` и `swift run NEXUSChecks < /dev/null` проходят, `scripts/make-app.sh release` собирается, локализация (`LocalizationScan`) не ругается.
7. Согласно `CLAUDE.md` проекта: один коммит на одну функцию или исправление, в первой строке номер версии в квадратных скобках, `git push origin main` после каждого готового шага.

---

## 6. Выбор стека Android-клиента

### 6.1. Сравнение вариантов

| Критерий | A. Ядро на Swift + интерфейс Compose (рекомендуется) | B. Полный Kotlin/KMP, ядро переписано | C. SwiftUI на Android (Skip и подобные) |
|---|---|---|---|
| Дублирование логики | минимальное: одна кодовая база для SSH-политик, парсеров, SFTP, агента, AI Studio | ~18 000 строк придётся переписать и держать синхронными, плюс проверки | логика общая, UI общий |
| Терминал с Kitty, Sixel, iTerm2 | ядро SwiftTerm переиспользуется (≈ 18 600 строк только Terminal/Kitty/Sixel/Buffer/Parser) | готовые Android-эмуляторы (например, Termux `terminal-emulator`) не умеют Kitty Graphics, Sixel, iTerm2; писать эмулятор заново | то же, что A |
| Нативность интерфейса | полная (Compose, Material 3, жесты, IME) | полная | ограничена слоем трансляции; терминал и графики всё равно нативные |
| Потребление ресурсов | среда выполнения Swift и Foundation увеличивают размер APK, зато нет JVM-прослойки в горячих путях | минимальный размер, но выше расход на JVM-вариант терминала | ещё одна прослойка |
| Риск технологии | зрелость Swift SDK for Android [Не проверено] | низкий | высокий: 55 файлов UI с AppKit/Charts/NSView не транслируются 1:1 |
| Согласованность с десктопом | высокая (то же ядро, те же тесты) | средняя | высокая |
| Обратная совместимость десктопа | сохраняется, десктоп не затрагивается | сохраняется, но два ядра расходятся | сохраняется |

**Рекомендация: вариант A.** Вариант B исключает Kitty/Sixel/iTerm2 без повторной реализации эмулятора (это примерно 18 000 строк уже отлаженного кода). Вариант C не снимает ни одной главной проблемы (SSH, терминал, фон) и добавляет зависимость от стороннего транслятора. Он остаётся запасным вариантом для сравнения в Этапе 0.

### 6.2. Итоговый стек

| Слой | Выбор |
|---|---|
| Язык ядра | Swift 6.x (Swift SDK for Android, NDK), `swift-crypto`, `swift-png` (на не-Apple платформах) |
| Язык приложения | Kotlin, Jetpack Compose, Material 3, `minSdk` 28 [Не проверено, зависит от Swift SDK], `targetSdk` по требованию Google Play на дату выпуска |
| Мост Kotlin ↔ Swift | C ABI (`@_cdecl`) + тонкий JNI-слой; обмен командами и событиями через JSON (модели уже `Codable`); горячий путь терминала через общий `DirectByteBuffer` без JSON. Рассмотреть `swift-java` в Этапе 0 [Не проверено] |
| SSH | libssh2 (BSD) + OpenSSL 3 (Apache-2.0), статически в `libnexus_core.so` |
| HTTP | OkHttp (передаётся в ядро через `HTTPTransport`) |
| Хранилище | JSON-файлы (как на десктопе), SQLite (amalgamation) для чата |
| Секреты | Android Keystore (AES-256-GCM, StrongBox при наличии), биометрия по желанию |
| Фон | Foreground Service + WorkManager |
| Графики | собственные Compose `Canvas`-графики по данным `MetricsComputer` (или лёгкая библиотека типа Vico, решение в Этапе 4) |
| Терминал | собственное `View` на `Canvas`, позже GLES 3.0 с атласом глифов |
| Сборка | Gradle (Android) + `swift build --swift-sdk <android>` из задачи Gradle; Go-агент собирается существующим `scripts/build-agent.sh` |
| Распространение | APK/AAB без сервисов Google (подходит и для F-Droid), без аналитики, без FCM |

### 6.3. Что даёт «минимум дублирования»

Дублируется только: экраны (Compose), терминальное представление, служебный код платформы (Keystore, уведомления, SAF, сервис). Все правила (политика безопасности SSH, разбор метрик, команды администрирования, диагностика AI, протокол агента, SFTP, проверка опций профиля, форматы файлов) живут один раз в `NEXUSCore`.

---

## 7. Структура проекта

Принцип: корневой `Package.swift` и пути десктопа не меняются. Новое добавляется рядом.

```
NEXUS/
├── Package.swift                  # + таргеты NEXUSCore, CSQLite, NEXUSBridge; NEXUSKit зависит от NEXUSCore
├── VERSION                        # единый номер версии, Android берёт его же
├── ANDROID_PORT.md                # этот документ
├── Sources/
│   ├── NEXUSCore/                 # общее ядро (раздел 5.1), переносится из NEXUSKit
│   ├── CSQLite/                   # amalgamation, только не-Apple
│   ├── NEXUSKit/                  # десктоп: UI + OpenSSHTransport + Keychain + Notifier
│   │   └── Resources/ru.lproj/Localizable.strings   # единственный источник строк
│   ├── NEXUSBridge/               # ТОЛЬКО Android: @_cdecl API, шина команд/событий, libnexus_core.so
│   ├── NEXUS/                     # точка входа десктопа
│   └── NEXUSChecks/               # проверки; те же, плюс проверки транспорта libssh2 на localhost sshd
├── Vendor/
│   ├── SwiftTerm/                 # + условная зависимость от swift-png и декодера, правки только в Portable/Kitty/Sixel
│   ├── libssh2/                   # исходники, закреплённая версия, сборка CMake/SwiftPM-плагином
│   ├── openssl/                   # закреплённая версия
│   ├── quickjs/                   # позже, для подсветки редактора
│   ├── oniguruma/                 # позже
│   └── stb/                       # stb_image (декодер для iTerm2)
├── agent/                         # Go-агент, без изменений
├── android/
│   ├── settings.gradle.kts
│   ├── app/                       # Compose UI, навигация, экраны, сервис, уведомления
│   ├── core-bridge/               # JNI-шим + Kotlin API над libnexus_core.so
│   ├── terminal-view/             # TerminalView, рендерер, ввод, IME, панель доп. клавиш
│   ├── platform/                  # KeystoreSecretStore, SafFileAccess, OkHttpTransport, Notifier
│   └── build-logic/               # задачи: сборка Swift, копирование агента, генерация strings.xml
├── scripts/
│   ├── android/
│   │   ├── build-core.sh          # swift build под arm64-v8a (и x86_64 для эмулятора)
│   │   ├── gen-strings.sh         # Localizable.strings → res/values/strings.xml
│   │   └── fake-sshd-android.sh   # локальный sshd для проверок на эмуляторе
│   └── (существующие скрипты без изменений)
└── docs/
    └── ANDROID_*.md               # по мере появления: безопасность, фон, терминал
```

Единые источники правды (никаких копий):
- **Строки:** `Localizable.strings`. `gen-strings.sh` формирует `strings.xml` и заменяет `%@` на `%s`/`%1$s`, `%d` оставляет. Проверка локализации расширяется: у каждого ключа Kotlin обязательно есть значение.
- **Агент:** бинарники и `manifest.json` из `Sources/NEXUSKit/Agent`, Gradle копирует их в assets при сборке. Контрольная сумма сверяется так же, как в `AgentInstaller`.
- **Версия:** файл `VERSION`.
- **Палитры тем:** `BuiltInThemes` отдаётся ядром в JSON.

---

## 8. Перенос функций

### 8.1. SSH

**Что сейчас.** [Факт] Один фоновый `ssh -N -M` на сервер (главное соединение). Команды, терминал и SFTP идут клиентами `ssh -S <сокет>` поверх него без повторной авторизации. Ключ хоста: `StrictHostKeyChecking=yes`, свой `known_hosts`, пароль только через `SSH_ASKPASS`.

**Что на Android.** Один объект libssh2-сессии на сервер (аналог ControlMaster): одно TCP-соединение, много каналов (`exec`, `shell` + PTY, `subsystem sftp`, `direct-tcpip`). Это даёт тот же выигрыш по ресурсам (одна авторизация, одно соединение), только без запуска процессов (на Android форк процесса на каждую команду заметно дороже по батарее).

Конкретно:

| Свойство OpenSSH-реализации | Реализация libssh2 |
|---|---|
| Строгая проверка ключа хоста, диалог с SHA256-отпечатком | Отпечаток берётся из рукопожатия (`libssh2_hostkey_hash`/`libssh2_session_hostkey`); сравнивается с тем же файлом `known_hosts` приложения; неизвестный ключ никогда не принимается без решения пользователя, изменённый — предупреждение. Политика та же, `HostKeyVerifier` переписывается на чистый Swift |
| Пароль, passphrase | Передаются в `libssh2_userauth_password` / загрузку ключа напрямую из `SecretStore`, на диск и в окружение не попадают. `Askpass` не нужен |
| Ключи: ed25519, RSA, ECDSA | Загрузка из памяти (`libssh2_userauth_publickey_frommemory`), расшифровка passphrase |
| Ключ в аппаратном хранилище | Колбэк подписи (`libssh2_userauth_publickey` с sign-callback) вызывает Keystore; закрытый ключ не покидает устройство. Ed25519 в Keystore зависит от версии Android [Не проверено], надёжно доступен ECDSA P-256 |
| ssh-agent (`AuthMethod.agent`) | На Android агента нет. Профили с `agent` на Android помечаются как «недоступно», требуется ключ или пароль. Формат профиля не меняется |
| ProxyJump | libssh2 сам прыжки не делает: открывается `direct-tcpip` через сессию «трамплина», канал оборачивается в `socketpair`, на этот сокет садится вторая libssh2-сессия |
| Keepalive | `libssh2_keepalive_config` + ответные проверки (аналог `ServerAliveInterval`) |
| Белый список опций профиля (`proxyjump`, `compression`, `ciphers`, `macs`, `kexalgorithms`, `hostkeyalgorithms`, `pubkeyacceptedalgorithms`, `serveraliveinterval`, `serveralivecountmax`, `connecttimeout`, `ipqos`, `tcpkeepalive`, `connectionattempts`, `addressfamily`, `bindaddress`) | Проверка `validateExtraOptions` остаётся общей. Отображение: методы шифрования через `libssh2_session_method_pref`, `compression` через флаг сессии, `ipqos`/`tcpkeepalive`/`bindaddress`/`addressfamily` через сокет до рукопожатия, `connecttimeout`/`connectionattempts` в коде подключения |
| Запрет `ProxyCommand`, `LocalCommand`, ослабления проверки ключей | Сохраняется: эти опции в белом списке отсутствуют |
| Лимит параллельных попыток подключения | Тот же `ConnectionLimiter` (4) |
| Классификация ошибок (`SSHClassifier`) | Разбор stderr заменяется кодами libssh2; сопоставление с теми же `SSHError` |

**Потоковая модель.** libssh2 не потокобезопасна в пределах одной сессии. Вводится актор `SSHIOPump` (один поток на сессию, неблокирующий режим, `poll` по сокету): он обслуживает все каналы и общается с остальным кодом через `AsyncStream`/очереди. Это же место, где применяется обратное давление (аналог `maxOutput`, `maxLineBytes` = 16 МиБ).

**Выбор между вариантами SSH (решение в Этапе 0, критерии в разделе 13):**

| Вариант | Плюсы | Минусы |
|---|---|---|
| **SSH-2: libssh2 в процессе (рекомендуется)** | один сокет на сервер, нет процессов, лучший расход батареи и памяти, прямой доступ к хост-ключу и PTY, аппаратный ключ | нужно реализовать ProxyJump и сопоставление опций, больше собственного кода |
| SSH-1: OpenSSH как нативная библиотека `libssh.so` из `nativeLibraryDir` | максимальная совместимость поведения, askpass, ControlMaster, ProxyJump без работы | процесс на каждую команду, исполнение файлов из каталога приложения ограничено политиками Android и может ломаться при смене `targetSdk`, нужен ещё и PTY |
| SSH-3: Kotlin-библиотека (sshj, Apache MINA) | зрелая, ProxyJump и SFTP есть | дублирует SFTP и политику, ядро Swift не использует канал напрямую, выше расход JVM |

### 8.2. SFTP и передача файлов

`SFTPProtocol` и `SFTPClient` (протокол SFTP v3, конвейер по номерам запросов, окно 48 × 32 КБ) переиспользуются: меняется только источник байтов, `ByteChannel` вместо `Pipe`. `TransferQueue` и `FilesStore` остаются общими.

На Android нужно добавить:
- локальные файлы через **SAF** (`ContentResolver`, `DocumentFile`): ядро получает дескрипторы (`ParcelFileDescriptor` → fd), а не пути; интерфейс `FileAccess`;
- передачи в **Foreground Service** (тип `dataSync`, ограничение 6 часов на Android 15 [Не проверено, сверить с актуальными правилами]); продолжение при потере связи с докачкой (в очереди уже есть);
- ограничение числа параллельных каналов по умолчанию ниже десктопного (экономия памяти).

Права доступа и атрибуты (`chmod`, владелец): работают на сервере через SFTP как сейчас.

### 8.3. Мониторинг и агент

- **Режим без агента:** скрипт `MetricsScript` исполняется через `exec`, ответ разбирает `MetricsParser`, вычисления в `MetricsComputer`. Всё это общий код, ядро не меняется.
- **Режим с агентом:** Go-агент на сервере хранит историю в SQLite (до 30 дней по умолчанию). Клиент говорит с ним по JSON Lines через `AgentTransport` над каналом `exec`. На Android история **не копируется на телефон**: запрашивается нужный диапазон, а агрегация идёт на сервере. Это уменьшает память и трафик.
- **Установка агента:** `AgentInstaller` проверяет SHA-256 по `manifest.json`. На Android бинарники лежат в assets (≈ 15 МБ несжатых [Факт], в APK сжимаются, ориентировочно 5–6 МБ [Оценка]). Решение «включать оба в APK или разделить по архитектуре сервера» принимается по итогам измерения размера в Этапе 2. Загрузки «из облака» не будет.
- **Частота опроса:** на Android зависит от состояния: экран активен (2–5 с), экран выключен при включённом фоновом режиме (30–60 с), без режима фона — не опрашивается. Параметры хранятся в настройках, формат `AgentConfig` не меняется.
- **Графики:** данные от `MetricsComputer`, рисование в Compose `Canvas`. Нужны даунсэмплинг до ширины экрана и ограничение числа точек (~600 на график), чтобы не тратить CPU.

### 8.4. API (AI Studio, llama.cpp)

- Два пути уже существуют: `AIDirectTransport` (прямой HTTP) и `AISSHTransport` (HTTP через `curl` на сервере по SSH). `AISSHTransport` переносится без изменений (нужен только `exec`). Для `AIDirectTransport` вводится `HTTPTransport` с реализацией на OkHttp: потоковый разбор SSE (`AIChatWire.events(fromLine:)`) остаётся в ядре, строки подаёт мост.
- Прямой HTTP: на Android по умолчанию запрещён открытый HTTP (`usesCleartextTraffic=false`). Для локальной сети в `network_security_config.xml` разрешается открытый HTTP только к частным адресам (аналог `NSAllowsLocalNetworking` на macOS [Факт, `LIMITATIONS.md`]); внешние адреса только через HTTPS или SSH.
- Ключи API хранятся в `SecretStore` (Keystore), в журналы не попадают (`AIRedactor` общий).
- База чата: SQLite через `CSQLite`, схема и миграции без изменений; WAL-режим, `PRAGMA` те же, ограничение размера кэша страниц для телефона.
- Веб-поиск (`AISearch`): через `HTTPTransport`, как и чат.
- Вложения: текстовые типы без изменений; PDF через Kotlin (раздел 3), остальные как сейчас.
- Тест производительности (`AIPerf`, замер времени до первого токена): остаётся, помечается как приблизительный (так же, как на десктопе).

### 8.5. Остальные функции

| Функция | Перенос |
|---|---|
| Серверы, группы, избранное, цветовые метки | ядро (`ServerStore`, `ServerProfile`), формат неизменный; обмен профилями с десктопом через файл (раздел 11.4) |
| Дашборд | данные ядра, карточки в Compose, одна колонка и адаптивные сетки |
| Процессы, службы, пользователи, сеть, питание, планировщик | команды и разбор в ядре, экраны Compose; опасные действия подтверждаются так же, как на десктопе |
| Файлы | SFTP + SAF |
| Команды, сценарии | ядро (`CommandsData`, `ScenarioData`), экран с поиском; запуск в терминале или через `exec` |
| Уведомления и правила | правила и дедупликация в ядре (`WatchEvaluator`, `EventDeduper`), доставка через Android-уведомления |
| Конфигурационный редактор | ядро `ConfigEditorCore` (разбор, правка, резервные копии). Подсветка: см. 9.8 |
| AI Studio | ядро + Compose-экраны чата (Markdown-рендер на Compose, таблицы и код) |
| Темы | палитры из ядра |
| Горячие клавиши, командная палитра | заменяются поиском и быстрыми действиями; аппаратная клавиатура поддерживается |
| Звуки (`AppSound`, `ClickSound`) | не переносятся в ядро, при желании `SoundPool` |

---

## 9. Терминал: Kitty, Sixel, iTerm2

### 9.1. Что уже есть

[Факт] SwiftTerm 1.99.6 с правками NEXUS обрабатывает: Kitty Graphics (RGB/RGBA/PNG, порционная передача, zlib, размещения по ID, обрезка, z-порядок, альфа, удаление, кадры анимации, запросы возможностей `a=q`), Sixel (DCS, регистры цвета, прозрачность, DECSDM, XTSMGRAPHICS), iTerm2 `OSC 1337` (`File`, `MultipartFile`, `FilePart`, `FileEnd`). Лимиты: 32 МиБ декодированных изображений на экранный буфер для Kitty, 32 МиБ на изображение iTerm2. Парсинг идёт в `Terminal.swift`, `EscapeSequenceParser.swift`, `KittyGraphics.swift`, `SixelDcsHandler.swift`, и от `AppKit` не зависит.

[Факт] В `Vendor/SwiftTerm/Sources/SwiftTerm/Portable/` уже есть:
- `TerminalRenderSnapshot` (снимок строк с признаками «грязных» областей: `dirty`/`full`, диапазоны, курсор, ширина ячеек);
- `TerminalRasterImage`/`TerminalRasterPlacement` (RGBA-пиксели, размещения по ячейкам, обрезка по `sourceY`);
- `TerminalKittyPlaceholders`, `TerminalViewport`;
- ветки `canImport(Android)`, `canImport(Musl)`, `canImport(PNG)` и запасной декодер PNG на `swift-png`.

То есть апстрим уже проектировал вынос отрисовки за пределы Apple-слоя. Это значительно снижает риск.

### 9.2. Что нужно сделать

| Задача | Описание |
|---|---|
| Сборка ядра SwiftTerm под Android | В `Vendor/SwiftTerm/Package.swift` (сейчас `platforms: [.macOS(.v13)]`, зависимостей нет) добавить условные зависимости для не-Apple платформ: `swift-png`, система `zlib` (NDK), исключить `Apple/`, `Mac/`, `Metal` и плагин `SwiftTermBuildInfoPlugin`, если он не работает под Android. Править только `Package.swift`, не логику эмулятора |
| Декодер изображений | Запасная ветка (PNG) на `swift-png` покрывает Kitty PNG. Для iTerm2 нужны PNG/JPEG/GIF: вводится `ImageDecoder` с реализацией на `stb_image` (C, public domain, без зависимостей). Встраивается в `KittyGraphics.swift` и в обработчик iTerm2 через условную компиляцию без изменения поведения Apple-сборки [Не проверено: где именно в SwiftTerm выбирается декодер для iTerm2, подтвердить в Этапе 3] |
| PTY | Удалённый PTY запрашивается на канале SSH (`pty-req` с `TERM=xterm-256color`, `COLORTERM=truecolor`, размеры в символах и пикселях, `window-change` при повороте экрана и показе клавиатуры). Размеры в пикселях нужны для Sixel и Kitty, ячейка должна быть рассчитана точно. SSH-хост уже есть в виде `TerminalHost` |
| Ответы терминала | Ответы на запросы (DA, XTSMGRAPHICS, Kitty `a=q`, `FT1USx` — `featureReport`) уходят в канал так же, как сейчас |
| Рендерер | Свой `View` с отрисовкой по `TerminalRenderSnapshot` (раздел 9.3) |
| Мост | `NEXUSBridge` отдаёт снимки как плоский буфер (`DirectByteBuffer`): ячейки (кодпоинт, атрибуты, цвета), список размещений (id, ячейка, размеры, область источника), RGBA-текстуры по запросу и только после появления |
| Ввод | Клавиатура: `KeyEvent` и IME → `KittyKeyboardEncoder`/`Terminal.send`; панель дополнительных клавиш (Esc, Tab, Ctrl, Alt, стрелки, `|`, `~`, `/`); долгое нажатие для вариантов; Ctrl-режим «залипание» |
| Выделение и буфер обмена | Выделение жестом, лупа, `ClipboardManager`; OSC 52 разрешается только по явному разрешению (в SwiftTerm есть `KittyClipboardGrants`, использовать ту же модель согласия) |
| Мышь | Режимы мыши терминала (1000/1002/1006) через касания: короткое касание = клик, только если включено в настройках; иначе прокрутка и выделение |
| Масштаб | Жест «щипок» меняет размер шрифта, ячейка пересчитывается, посылается `window-change` |
| Поиск | `SearchService`/`SearchEngine` в ядре SwiftTerm, интерфейс Compose |

### 9.3. Отрисовка

Чтобы не тратить ресурсы:

1. **Этап MVP: Canvas.** `onDraw` по «грязным» строкам из `TerminalRenderSnapshot`; кэш `Paint`, растеризованные глифы в `Bitmap`-кэше по ключу (кодпоинт, стиль), рисование прямоугольников фона блоками одного цвета; символы рамок и блоков (`BoxDrawingRenderer`, `BlockElementRenderer`, `PowerlineRenderer`) рисуются векторно, как в Apple-коде, чтобы не было швов между ячейками. Целевая частота 60 кадров при прокрутке, 0 кадров в простое (`invalidate` только при изменении).
2. **Этап оптимизации: OpenGL ES 3.0** с атласом глифов (по образцу Metal-рендерера SwiftTerm: `GlyphAtlas`, шейдер ячеек). Включается, если замеры Canvas не укладываются в бюджет. Растеризация глифов через `android.graphics.Canvas` в атлас, как `CoreTextGlyphRasterizer` на Apple.
3. **Изображения:** `TerminalRasterPlacement` → `Bitmap`/текстура, привязанные к ячейкам, прокручиваются вместе с текстом, обрезка по `sourceY`/`sourceHeight`. Кэш изображений ограничен теми же 32 МиБ на экранный буфер, при нехватке памяти (`onTrimMemory`) освобождается первым (`discardPixels()` уже есть).
4. **Шрифт:** встроенный моноширинный шрифт с кириллицей, Braille и символами рамок (например, JetBrains Mono или Noto Sans Mono, лицензия OFL; добавить в `THIRD_PARTY.md`), запасные шрифты системы для эмодзи.
5. **Широкие символы, Bidi, Hangul, лигатуры:** логика в ядре SwiftTerm (`Bidi.swift`, `HangulInput`), на Android достаточно использовать `RenderSnapshotWidthState`.

### 9.4. Совместимость и проверки

- Автоматические проверки: `NEXUSChecks --terminal-graphics` продолжает гонять ядро на macOS. Новые проверки: тот же набор потоков (Kitty, Sixel, iTerm2 в `TerminalGraphicsChecks`) выполняется на Android-эмуляторе против локального `sshd` (`NEXUS_TEST_SSH_DIR`-аналог для Android), результат сравнивается с эталонными снимками `TerminalRenderSnapshot` (сравнение данных, а не пикселей).
- Ручная проверка: `imgcat` (в том числе MultipartFile), `kitten icat`, `img2sixel`, tmux 3.5a с `allow-passthrough on` (так проверялся десктоп, `TERMINAL_GRAPHICS.md`).
- Известные границы остаются теми же: анимированный GIF и видео в iTerm2, ReGIS, локальная передача файлов и общая память Kitty не поддерживаются.

### 9.5. Локальный терминал

`LocalTerminalHost` (`$SHELL -il`) на Android не переносится в MVP: у приложения нет сопоставимой оболочки без отдельной среды (Termux-подобной). Это решение пользователя на будущее. Всё, что нужно NEXUS, это удалённые сеансы.

### 9.6. Сохранение сеансов

SSH-сеанс нельзя восстановить после потери TCP. Для телефона это критично, поэтому вводится опция профиля «открывать сеанс внутри tmux/screen» (`tmux new-session -A -s nexus`): команда передаётся как `remoteCommand`, механизм уже есть (`terminalLaunch(remoteCommand:)`). При возврате в приложение вкладка переподключается и присоединяется к тому же сеансу. Если tmux на сервере нет, интерфейс честно сообщает, что состояние не сохранится.

### 9.7. Метрики качества терминала (ориентиры, измеряются в Этапе 3)

| Параметр | Цель |
|---|---|
| Время от байта в канале до кадра | не более 1 кадра (16 мс) при обычной нагрузке |
| Вывод 10 МБ текста (`cat` большого файла) | интерфейс не блокируется, чтение с обратным давлением |
| Память одного терминала без картинок | не более ~30 МБ при 10 000 строк истории [Оценка, измерить] |
| Простой | 0 пробуждений CPU без вывода |

### 9.8. Подсветка редактора (отдельно от терминала)

[Факт] Сейчас подсветка работает на JavaScriptCore: vscode-textmate и oniguruma-WASM, грамматики JSON/YAML/Shell/Python/JS/TS, расширения VS Code (распаковка через `/usr/bin/unzip`). На Android JavaScriptCore нет. Решение в два шага:

1. MVP: редактор без подсветки (простой текст, поиск, нумерация строк). Это не блокирует выпуск.
2. Позже: QuickJS-ng (интерпретатор, около 0,6 МБ) + oniguruma, собранный нативно и подключённый как `OnigScanner` вместо WASM-модуля. Скрипты `nexus-textmate.js`, `nexus-tokenizer.js` и `nexus-language-basics.json` переиспользуются. [Не проверено: совместимость этих скриптов с QuickJS и скорость на файлах до 350 000 символов, лимит уже есть в коде.]

---

## 10. Хранение данных

| Данные | Хранение на Android |
|---|---|
| `servers.json`, `state.json`, `themes.json`, настройки уведомлений, правила | `filesDir/NEXUS/`, формат тот же. Каталог передаётся ядру при инициализации (аналог `NEXUS_DATA_DIR`) |
| `known_hosts` приложения | там же, формат OpenSSH-совместимый, как на десктопе |
| База чата | `filesDir/NEXUS/ai-chat.sqlite` |
| Секреты | только Keystore-обёртка (раздел 11) |
| Кэш | `cacheDir`, чистится системой |
| Резервное копирование Android | `android:allowBackup="false"` и `dataExtractionRules`: секреты и ключи не должны попадать в облачные копии Google; это часть требования «без облачных посредников» |

---

## 11. Безопасное хранение ключей и секретов

### 11.1. Модель угроз

Защищаем от: извлечения данных из резервной копии, чтения файлов другим приложением (на не-rooted устройстве песочница защищает, на rooted нет), утерянного разблокированного телефона, утечки в журналы, подмены ключа хоста (MITM).

### 11.2. Решение

| Данные | Хранение |
|---|---|
| Пароль, passphrase (`SecretAccount.password/passphrase`) | Шифруются AES-256-GCM, ключ в **Android Keystore** (`KeyGenParameterSpec`, `setIsStrongBoxBacked(true)` при наличии, иначе TEE; `setUnlockedDeviceRequired(true)`). Шифртекст хранится в приватном файле. Реализует `KeystoreSecretStore: SecretStore`. Стандартную библиотеку `androidx.security:security-crypto` не использовать (устарела) |
| Закрытые SSH-ключи, импортированные из файла | Читаются через SAF в память, сразу шифруются ключом Keystore, исходный файл не копируется. Passphrase ключа хранится отдельно, как выше |
| Закрытые SSH-ключи, созданные на устройстве | Режим 1 (рекомендуется): ключ создаётся **в Keystore как неэкспортируемый** (ECDSA P-256), подпись выполняется через колбэк libssh2, ключ не покидает устройство. Режим 2: Ed25519 в обёрнутом виде, если нужен именно он. Публичный ключ копируется пользователем на сервер |
| Доступ к секретам | Опционально биометрия или экран блокировки: `setUserAuthenticationRequired(true)` с `setUserAuthenticationParameters` (таймаут) для доступа к паролям и ключам; профиль «использовать биометрию перед подключением» |
| Ключ хоста | Файл `known_hosts`, строгая проверка, диалог с отпечатком SHA256, предупреждение при изменении (как на десктопе) |
| Ключи API (AI Studio) | `SecretStore` |
| Оперативная память | Секреты в `Data` обнуляются после использования; не логируются (`AIRedactor`, `Sanitize` общие) |
| Журналы и скриншоты | `FLAG_SECURE` на экранах с секретами и терминале (переключатель в настройках); в logcat секреты не пишутся, уровень отладки только в debug-сборке |
| Сетевая политика | Открытый HTTP только для частных адресов (раздел 8.4); пиннинг не нужен для SSH (ключ хоста решает вопрос) |
| Импорт/экспорт | Экспорт профилей без секретов; опциональный зашифрованный экспорт паролем пользователя (Argon2/scrypt нужны отдельно, в `swift-crypto` их нет [Не проверено], выбрать библиотеку в Этапе 5) |

### 11.3. Чего принципиально не будет

Облачной синхронизации, учётной записи, аналитики, обязательных сервисов Google. Синхронизация профилей с десктопом идёт файлом (раздел 11.4).

### 11.4. Обмен с десктопной версией

`servers.json` без секретов копируется между устройствами файлом (AirDrop-подобная передача через системное меню «Поделиться», USB, локальная сеть), плюс QR-код для одного профиля (без секретов). Совместимость форматов обеспечивается тем, что ядро одно и поле `schema`/версия формата проверяется при чтении.

---

## 12. Фоновые соединения

### 12.1. Ограничения платформы

Android завершает сокеты спящих приложений (Doze, App Standby, ограничения фона). SSH не умеет возобновлять сеансы, поэтому это не «переподключение», а новое подключение. Foreground-сервисы Android 14/15 требуют объявленного типа, а некоторые типы имеют ограничение по времени (например, `dataSync` — 6 часов на Android 15) [Не проверено, сверить с актуальной документацией на дату Этапа 6].

### 12.2. Режимы работы (выбираются пользователем)

| Режим | Поведение | Расход |
|---|---|---|
| **Только на экране** (по умолчанию) | Соединения живут, пока приложение на переднем плане; при уходе в фон держатся 2–5 минут (настраивается), затем корректно закрываются. При возврате переподключаются автоматически | минимальный |
| **Постоянное соединение** (опционально) | Foreground Service (тип `specialUse`, подтип «ssh-session») с постоянным уведомлением «NEXUS: 3 соединения»; удерживает выбранные серверы, `PARTIAL_WAKE_LOCK` только пока есть активная передача/сеанс, Wi-Fi lock по желанию | заметный, пользователь включает осознанно |
| **Периодические проверки** | `WorkManager` (минимум 15 минут): подключиться, выполнить один `exec`, оценить правила, закрыться; уведомление при срабатывании | малый, но не мгновенно |

### 12.3. Сеть и устойчивость

- `ConnectivityManager.NetworkCallback`: при смене сети (Wi-Fi ↔ LTE) соединение считается потерянным сразу, переподключение с экспоненциальной задержкой и джиттером (политика `reconnecting(n)` в `ConnectionState` уже есть);
- TCP keepalive плюс `ServerAliveInterval`-аналог, чтобы полуоткрытые соединения обнаруживались за разумное время;
- привязка сокета к активной сети (`Network.bindSocket`) во избежание «зависания» на неактивном интерфейсе;
- перед подключением учитывается режим экономии трафика и батареи; уведомление о потере связи использует ту же дедупликацию (`EventDeduper`) и «ожидаемую потерю» при перезагрузке сервера (`expectedLoss`);
- терминальные вкладки при потере связи показывают состояние и предлагают присоединиться заново (раздел 9.6).

### 12.4. Уведомления без облачных посредников

Мгновенные уведомления «сервер упал», когда телефон спит, возможны только через постоянное соединение (режим 2) или через собственный сервис пользователя (например, самостоятельно размещённый UnifiedPush/ntfy, агент отправляет событие туда). Второе потребовало бы изменения агента и не входит в план; фиксируется как возможное расширение. FCM и подобные сервисы не используются.

---

## 13. Поэтапный план портирования

Каждый этап заканчивается рабочим состоянием, десктоп проверяется после **каждого** коммита. Версии коммитов: пока 1.0.0 не выпущена, все коммиты идут с номером из `VERSION` (правило `CLAUDE.md`).

### 13.0. План первой версии (сжатый)

| Шаг | Содержание | Этапы ниже |
|---|---|---|
| V0 | Спайки 0.1–0.5 (без 0.6 и 0.7) | Этап 0 |
| V1 | Выделение ядра: модели, `Monitoring`, `Admin` (процессы, службы), `Automation/CommandsData`, SFTP, `ConnectionManager`, транспортные протоколы | Этап 1, без `AIStudio`, `Agent` и `ConfigEditorCore` |
| V2 | SSH на libssh2, серверы, ключи, Keystore, ключ хоста | Этап 2 |
| V3 | Терминал с графикой | Этап 3 |
| V4 | Лёгкий дашборд (без агента), процессы и службы | часть Этапа 4 и 5 |
| V5 | Файловый менеджер (SFTP + SAF + очередь), команды | часть Этапа 5 |
| V6 | Устойчивость: переподключение, смена сети, возврат из фона, tmux; замеры; выпуск | часть Этапа 6 и Этап 9 |

Этапы 7 (AI Studio) и 8 (редактор) в первую версию не входят. После V2 шаги V3, V4 и V5 независимы.

### Этап 0. Спайки и решения (без изменений основного кода)

Цель: убрать неопределённости раздела 14, не трогая `Sources/`.

| № | Спайк | Критерий успеха | Если не удалось |
|---|---|---|---|
| 0.1 | Собрать `Foundation`-код ядра (например, `MetricsParser`, `SFTPProtocol`, `AgentClient`) Swift SDK for Android под arm64-v8a, запустить на устройстве | сборка и запуск, проверки модуля проходят, размер .so измерен | вариант B (Kotlin-ядро для логики, терминал нативный) пересмотреть |
| 0.2 | libssh2 + OpenSSL под Android: подключение к `scripts/test-sshd.sh`, `exec`, SFTP-канал, PTY, ключ ed25519/RSA/ECDSA, `direct-tcpip` | все пять сценариев на устройстве | сравнить с SSH-1 и SSH-3 (раздел 8.1) |
| 0.3 | SwiftTerm без `Apple/`/`Mac/` под Android: подать записанные потоки Kitty/Sixel/iTerm2, получить `TerminalRenderSnapshot` и RGBA | снимки совпадают с macOS | выявить недостающие `#if`-ветки |
| 0.4 | Мост: JSON-команда, поток событий, `DirectByteBuffer` для снимков; сравнить `@_cdecl`+JNI и `swift-java` | задержка вызова < 1 мс, нет утечек | выбрать более простой |
| 0.5 | Размер APK: Swift runtime + Foundation (+ICU) + libssh2/OpenSSL; 16 КБ выравнивание страниц | известны размеры, выравнивание 16 КБ соблюдено | `FoundationEssentials`, раздельные ABI |
| 0.6 | Foreground Service и поведение в Doze на реальном устройстве | известны реальные тайминги | скорректировать режимы раздела 12.2 |
| 0.7 | SwiftUI-on-Android (вариант C) для одного экрана: только как сравнение | решение зафиксировано письменно | остаётся A |

Выход этапа: обновлённый `ANDROID_PORT.md` (решения и измерения), без правок кода приложения.

### Этап 1. Выделение ядра (десктоп не меняется)

1. Добавить таргеты `NEXUSCore` (пустой) и `CSQLite`; `NEXUSKit` зависит от `NEXUSCore`, `@_exported import`.
2. Перенос по слоям, каждый перенос отдельным коммитом, после каждого `swift build` и `NEXUSChecks`: `Core/Models`, `Infrastructure/Database`, `Monitoring`, `Admin`, `Automation`, `AI`, `AIStudio` (кроме сети), `Agent`.
3. Заменить `CryptoKit` на условный импорт (`#if canImport(CryptoKit) import CryptoKit #else import Crypto #endif`), `OSLog` на `Log` с условной компиляцией, `Bundle`-ресурсы на `ResourceProvider`, `AppPaths` на `PlatformPaths`.
4. Ввести `SSHTransport`/`ByteChannel`/`HTTPTransport`; десктоп получает `OpenSSHTransport`, `URLSessionHTTP`; `SFTPClient` и `SSHStream` переходят на `ByteChannel`.
5. Вынести логику из `ObservableObject`-сторов в движки без Combine (`ConnectionManager`, `MonitoringService`, `FilesStore`, `AgentManager`, `NotificationCenterStore`, остальные) по одному, оставляя на десктопе тонкие обёртки `@Published`.
6. Критерий: десктоп ведёт себя как раньше, все проверки зелёные, `make-app.sh`, `make-dmg.sh` собирают, размер и скорость старта десктопа не хуже (замер `PerformanceChecks`).

### Этап 2. SSH и серверы на Android (без UI терминала)

1. `LibSSH2Transport` (SSH-2) с `SSHIOPump`, рукопожатие и политика ключа хоста, пароль, ключи, passphrase, keepalive, `exec`, `direct-tcpip`, ProxyJump через `socketpair`, соответствие белому списку опций.
2. `NEXUSBridge`: инициализация ядра (пути, ресурсы, секреты), шина команд, события состояния соединения.
3. Каркас Android-приложения: список серверов, редактор профиля, диалог ключа хоста, `KeystoreSecretStore`, импорт ключа через SAF.
4. Проверки: набор `SSHUnitChecks`, `SecurityChecks`, интеграционные проверки против локального sshd на эмуляторе.
5. Критерий: подключение к тестовому серверу всеми способами аутентификации, корректная реакция на смену ключа хоста, потерю связи и повторное подключение.

### Этап 3. Терминал

1. Сборка ядра SwiftTerm под Android (`Package.swift` без правок логики).
2. `TerminalView` (Canvas), ввод, IME, дополнительные клавиши, выделение, прокрутка, масштаб.
3. PTY через `openShell`, изменение размера, tmux-опция.
4. Графика: Kitty, Sixel, iTerm2, декодер `stb_image`, лимиты по памяти.
5. Измерения (раздел 9.7), при необходимости GLES-рендерер.
6. Критерий: набор `TerminalGraphicsChecks` на эмуляторе, ручные проверки `imgcat`, `kitten icat`, `img2sixel`, tmux, `htop`, `vim`, `mc`.

### Этап 4. Мониторинг, дашборд, метрики

1. Дашборд, `MonitoringService`, графики Compose, отчёт о сервере.
2. Агент: установка, статус, настройка, чтение истории; решение по размеру APK (раздел 8.3).
3. Критерий: те же значения, что на десктопе при одном и том же сервере (сравнение на записанных фикстурах `MonitoringFixtures`).

### Этап 5. Файлы и администрирование

1. SFTP на `ByteChannel` libssh2, очередь передач, SAF, докачка.
2. Процессы, службы, пользователи, сеть, питание, планировщик, команды и сценарии.
3. Безопасный обмен профилями (экспорт/импорт, QR), опциональный зашифрованный экспорт.
4. Критерий: `SFTPChecks`, `FilesIntegration`, админ-проверки на тех же фикстурах.

### Этап 6. Фон, уведомления, надёжность

1. Режимы раздела 12.2, Foreground Service, `WorkManager`, `NetworkCallback`, политика переподключения.
2. Правила уведомлений и каналы Android, дедупликация.
3. Замеры батареи (за сутки в каждом режиме) и памяти, оптимизация частоты опроса.

### Этап 7. AI Studio

1. `HTTPTransport` на OkHttp, SSE, SQLite через `CSQLite`, чат с ветвлением, поиск, диагностика, экземпляры, телеметрия.
2. Markdown-рендер, вложения, экспорт.
3. Критерий: проверки `AIChatChecks`, `AIStudioChecks`, `AIChatSearchChecks` и др. на ядре; ручной сеанс с `scripts/fake-llama-server.c` и (при доступе) реальным llama.cpp.

### Этап 8. Редактор конфигураций и подсветка

1. Редактор без подсветки, резервные копии, проверка формата.
2. QuickJS + oniguruma (раздел 9.8), расширения VS Code через Kotlin `ZipFile`.

### Этап 9. Выпуск

1. Подпись, `minify`/R8, ABI-раздельные APK или AAB, проверка 16 КБ, тест на нескольких устройствах и версиях Android.
2. Документация (`docs/ANDROID_SECURITY.md`, `docs/ANDROID_BACKGROUND.md`, обновление `LIMITATIONS.md`, `THIRD_PARTY.md` для libssh2, OpenSSL, stb, QuickJS, oniguruma, шрифта, OkHttp), честная пометка непроверенного (как требует `CLAUDE.md`).
3. Публикация только по прямой просьбе владельца проекта, без автоматической публикации.

### Зависимости между этапами

```
Этап 0 → Этап 1 → Этап 2 → Этап 3
                     ├──→ Этап 4
                     ├──→ Этап 5
                     └──→ Этап 6 → Этап 9
Этап 1 ─────────────────→ Этап 7 → Этап 9
Этап 3 ─→ Этап 8 → Этап 9
```

Этапы 4, 5, 7 после Этапа 2 независимы и могут идти параллельно, если над ними работают разные люди.

---

## 14. Риски и непроверенные допущения

| № | Риск | Вероятность / влияние | Снижение |
|---|---|---|---|
| 1 | **Зрелость Swift SDK for Android.** Полнота Foundation, `Dispatch`, `FoundationNetworking`, работа `Bundle`, собираемость Swift Concurrency и `Codable` в объёмах проекта [Не проверено] | средняя / высокое | Спайк 0.1 до любых изменений; запасной вариант: ядро на Kotlin (вариант B для логики) с сохранением SwiftTerm только для эмулятора |
| 2 | **Размер APK** (Swift runtime, Foundation, ICU, OpenSSL) | высокая / среднее | `FoundationEssentials`, `arm64-v8a` в релизе, раздельные APK, `-Osize`, удаление неиспользуемых локалей ICU; замер в Спайке 0.5 |
| 3 | **Потокобезопасность libssh2** | средняя / высокое | Один поток-насос на сессию, все вызовы через него; нагрузочные проверки каналов |
| 4 | **Изменения политик Android и Google Play** (foreground-сервисы, 16 КБ страницы, `targetSdk`) | высокая / среднее | Не привязываться к Google Play; проверка требований на момент Этапа 6 и 9 |
| 5 | **Подсветка редактора**: JavaScriptCore недоступен | высокая / низкое | MVP без подсветки, затем QuickJS + oniguruma (Этап 8) |
| 6 | **Фоновые сеансы**: система убивает соединение | высокая / среднее | Режимы раздела 12.2, tmux, прозрачное сообщение пользователю |
| 7 | **Декодирование iTerm2 (JPEG/GIF) на не-Apple платформе** | средняя / низкое | `stb_image`, проверка в Спайке 0.3 |
| 8 | **Ed25519 в Android Keystore** зависит от версии [Не проверено] | средняя / низкое | По умолчанию ECDSA P-256 для аппаратных ключей, импортированные Ed25519 хранятся зашифрованными |
| 9 | **Рост связности при выносе логики из ObservableObject-сторов** | средняя / среднее | По одному стору за коммит, проверки не меняются, обёртка остаётся на десктопе |
| 10 | **Лицензии** (OpenSSL Apache-2.0, libssh2 BSD, stb public domain, QuickJS MIT, oniguruma BSD, OkHttp Apache-2.0, шрифты OFL) | низкая / среднее | Обновить `docs/THIRD_PARTY.md`; избегать LGPL-библиотек (libssh) без отдельной оценки |
| 11 | **Реальный сервер недоступен из среды разработки** (`docs/LIMITATIONS.md`) | уже факт | Всё, проверенное только на фикстурах и локальном sshd, помечается как непроверенное, как делается сейчас |
| 12 | **Совместимость профилей**: `AuthMethod.agent` и `ProxyJump` на Android | низкая / низкое | Профиль остаётся прежним, на Android показывается причина недоступности |

### Что не проверялось в рамках аудита

- Сборка чего-либо под Android: на этой машине не запускалась (аудит статический, исходный код не менялся).
- Реальные размеры APK, время старта, расход батареи и памяти: приведены только оценки.
- Поведение libssh2, QuickJS, `stb_image` и Swift SDK for Android: допущения, закрываются Этапом 0.
- Объём правок `public`/`package` при переносе в `NEXUSCore`: оценка по подсчёту объявлений, точное число даст компилятор.

---

## 15. Соответствие приоритетам

| Приоритет | Как обеспечивается |
|---|---|
| Минимальное потребление ресурсов | один сокет и один поток-насос на сервер вместо процессов `ssh`; перерисовка терминала только «грязных» строк; история метрик остаётся на сервере; режимы фона по умолчанию выключены; лимиты памяти для изображений; сервисы не работают без необходимости |
| Нативная производительность | ядро и эмулятор терминала нативные (Swift/C), без интерпретируемой прослойки в горячих путях; интерфейс на Compose; сетевой слой без JVM-посредников для SSH |
| Полная функциональность | перенос по этапам каждой функции десктопа; отличия (агент SSH, локальный терминал, подсветка в MVP) перечислены явно |
| Отсутствие облачных посредников | нет FCM/GMS, аналитики, учётных записей и синхронизации; обмен профилями файлом; данные и секреты не покидают устройство и серверы пользователя |
| Обратная совместимость | десктоп собирается и проходит проверки после каждого коммита; форматы данных, протокол агента и серверная часть без изменений; новые поля только необязательные |
| Минимум дублирования | общее ядро (≈ 18 000 строк логики плюс эмулятор), единые источники строк, агента, версии и тем |
