import Foundation

public enum CommandCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case system, monitoring, network, disks, gpu, docker, services, users, maintenance, custom
    public var id: String { rawValue }
    public var title: String { L10n.t("cmd.category.\(rawValue)") }
    public var systemImage: String {
        switch self {
        case .system: return "cpu"
        case .monitoring: return "chart.xyaxis.line"
        case .network: return "network"
        case .disks: return "internaldrive"
        case .gpu: return "memorychip"
        case .docker: return "shippingbox"
        case .services: return "gearshape.2"
        case .users: return "person.2"
        case .maintenance: return "wrench.and.screwdriver"
        case .custom: return "star"
        }
    }
}

/// Где выполняется команда.
public enum RunTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    /// В активной вкладке терминала выбранного сервера.
    case currentTab
    /// В новой терминальной вкладке.
    case newTab
    /// В фоне: вывод сохраняется в историю запусков.
    case background
    public var id: String { rawValue }
    public var title: String { L10n.t("cmd.target.\(rawValue)") }
}

public struct CommandParam: Codable, Identifiable, Equatable, Sendable {
    /// Имя в тексте команды: `{{имя}}`; латиница, цифры, «_».
    public var name: String
    public var label: String
    public var defaultValue: String
    public var id: String { name }

    public init(name: String, label: String = "", defaultValue: String = "") {
        self.name = name; self.label = label; self.defaultValue = defaultValue
    }

    public static func isValidName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 32 && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains(Character($0)) || $0 == "_") }
    }
}

public struct SavedCommand: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var description: String
    public var category: CommandCategory
    public var text: String
    public var params: [CommandParam]
    public var target: RunTarget
    /// Всегда спрашивать подтверждение. Опасные команды спрашивают независимо от этого флага.
    public var confirm: Bool
    /// Выполнять с правами администратора (sudo; пароль нигде не сохраняется).
    public var sudo: Bool
    public var favorite: Bool
    /// Одна клавиша: сочетание ⌃⌥ + клавиша запускает команду на выбранном сервере.
    public var hotkey: String?
    public var created: Date

    public init(id: UUID = UUID(), name: String, description: String = "", category: CommandCategory = .custom, text: String,
                params: [CommandParam] = [], target: RunTarget = .background, confirm: Bool = false, sudo: Bool = false,
                favorite: Bool = false, hotkey: String? = nil, created: Date = Date()) {
        self.id = id; self.name = name; self.description = description; self.category = category; self.text = text
        self.params = params; self.target = target; self.confirm = confirm; self.sudo = sudo; self.favorite = favorite
        self.hotkey = hotkey; self.created = created
    }

    public var needsConfirmation: Bool { confirm || sudo || CommandSafety.usesSudo(text) || CommandSafety.isDangerous(text) }

    /// Нужны ли права администратора при этом способе запуска. В фоне терминала нет, и `sudo` из текста команды
    /// не смог бы спросить пароль, поэтому такая команда целиком выполняется с правами администратора.
    public func runsAsAdmin(_ target: RunTarget) -> Bool { sudo || (target == .background && CommandSafety.usesSudo(text)) }

    /// Ошибка заполнения карточки команды (nil — всё верно).
    public var validationError: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return L10n.t("cmd.error.name") }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return L10n.t("cmd.error.text") }
        if !params.allSatisfy({ CommandParam.isValidName($0.name) }) || Set(params.map(\.name)).count != params.count { return L10n.t("cmd.error.params") }
        let used = Set(CommandRender.placeholders(in: text))
        if let missing = used.subtracting(params.map(\.name)).sorted().first { return L10n.t("cmd.error.undeclared", missing) }
        if let h = hotkey, h.count != 1 { return L10n.t("cmd.error.hotkey") }
        return nil
    }
}

public struct CommandRun: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var commandID: UUID
    public var commandName: String
    public var serverID: UUID
    public var serverName: String
    public var target: RunTarget
    public var command: String
    public var start: Date
    public var end: Date?
    public var exitCode: Int?
    public var output: String
    public var error: String?
    public var ok: Bool { exitCode == 0 && error == nil }

    public init(id: UUID = UUID(), commandID: UUID, commandName: String, serverID: UUID, serverName: String, target: RunTarget,
                command: String, start: Date = Date(), end: Date? = nil, exitCode: Int? = nil, output: String = "", error: String? = nil) {
        self.id = id; self.commandID = commandID; self.commandName = commandName; self.serverID = serverID
        self.serverName = serverName; self.target = target; self.command = command; self.start = start
        self.end = end; self.exitCode = exitCode; self.output = output; self.error = error
    }
}

/// Подстановка параметров. Каждое значение экранируется как одно слово shell,
/// поэтому введённое пользователем не может превратиться в отдельную команду.
public enum CommandRender {
    public static func placeholders(in text: String) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else { break }
            let name = String(after[..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
            if CommandParam.isValidName(name) { out.append(name) }
            rest = after[close.upperBound...]
        }
        return out
    }

    public static func render(_ text: String, values: [String: String]) throws -> String {
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else { out += rest[open.lowerBound...]; rest = ""; break }
            let name = String(after[..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard CommandParam.isValidName(name) else { out += "{{" + after[..<close.upperBound]; rest = after[close.upperBound...]; continue }
            guard let v = values[name] else { throw AdminError.failed(L10n.t("cmd.error.noValue", name)) }
            guard !v.contains("\0") else { throw AdminError.failed(L10n.t("cmd.error.badValue", name)) }
            out += ShellQuote.quote(v)
            rest = after[close.upperBound...]
        }
        return out + rest
    }

    /// Значения по умолчанию, дополненные введёнными пользователем.
    public static func values(for cmd: SavedCommand, overrides: [String: String]) -> [String: String] {
        var v: [String: String] = [:]
        for p in cmd.params { v[p.name] = overrides[p.name] ?? p.defaultValue }
        return v
    }
}

/// Признаки команд, последствия которых трудно отменить. Для них подтверждение обязательно.
public enum CommandSafety {
    /// Начало команды: начало строки, после «;», «&», «|», «(», либо после sudo.
    static let at = #"(?:^|[;&|(]\s*|\bsudo\s+(?:-\S+\s+)*)"#

    static let patterns: [String] = [
        #"\brm\s+(-[a-zA-Z]*[rRfF][a-zA-Z]*\s+)+"#, #"\bmkfs(\.\w+)?\b"#, #"\bdd\s+[^|;]*\bof="#,
        at + #"(shutdown|reboot|halt|poweroff)(?![-\w])"#, at + #"init\s+[06]\b"#, #"\bsystemctl\s+(poweroff|reboot|halt|kill)\b"#,
        at + #"(userdel|deluser|passwd|chpasswd)(?![-\w/])"#,
        #">\s*/dev/(sd|nvme|vd|hd)\w+"#, #"\bchmod\s+(-R\s+)?[0-7]*777\b"#, #"\bchown\s+-R\b"#, #":\(\)\s*\{"#,
        #"\b(curl|wget)\b[^|;]*\|\s*(sudo\s+)?(ba|z)?sh\b"#, #"\bkill(all)?\s+-9\b"#, #"\biptables\s+(-F|--flush)"#, #"\bdrop\s+(table|database)\b"#,
    ]

    /// Вызывает ли текст `sudo` как команду (а не просто упоминает слово, как `getent group sudo`).
    public static func usesSudo(_ text: String) -> Bool {
        text.range(of: #"(?m)(?:^|[;&|(]|\b(?:then|do|else)\s)[ \t]*sudo(?![-\w])"#, options: .regularExpression) != nil
    }

    public static func isDangerous(_ text: String) -> Bool {
        patterns.contains { text.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil }
    }
}

public enum CommandsTransfer {
    public struct Bundle: Codable {
        public var format: String
        public var version: Int
        public var commands: [SavedCommand]
    }

    public static let format = "nexus-commands"

    public static func export(_ commands: [SavedCommand]) throws -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Клавиши не переносим: они принадлежат конкретной установке.
        let clean = commands.map { c -> SavedCommand in var x = c; x.hotkey = nil; return x }
        return try enc.encode(Bundle(format: format, version: 1, commands: clean))
    }

    /// Разбор файла импорта. Команды получают новые идентификаторы и никогда не запускаются автоматически.
    public static func importCommands(_ data: Data, existingNames: Set<String>) throws -> [SavedCommand] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let b = try? dec.decode(Bundle.self, from: data), b.format == format else { throw AdminError.failed(L10n.t("cmd.import.badFile")) }
        guard b.version == 1 else { throw AdminError.failed(L10n.t("cmd.import.badVersion")) }
        var names = existingNames
        var out: [SavedCommand] = []
        for var c in b.commands.prefix(500) {
            c.id = UUID()
            c.hotkey = nil
            c.favorite = false
            c.created = Date()
            guard c.validationError == nil else { continue }
            var n = c.name
            var i = 2
            while names.contains(n) { n = "\(c.name) (\(i))"; i += 1 }
            c.name = n
            names.insert(n)
            out.append(c)
        }
        return out
    }
}

public enum DefaultCommands {
    /// Стандартные команды первой версии библиотеки: их повторно предлагать при обновлении не нужно.
    public static let legacyNames: [String] = [
        "Время работы и нагрузка", "Версия ядра и системы", "Память", "Топ процессов по CPU", "Топ процессов по памяти", "Интерактивный top",
        "Открытые порты", "Сетевые адреса", "Проверка связи", "Свободное место", "Крупнейшие каталоги", "Состояние GPU NVIDIA",
        "Контейнеры Docker", "Ошибочные службы", "Журнал службы", "Кто вошёл", "Последние входы", "Обновить список пакетов (apt)",
        "Очистка журнала старше 7 дней",
    ]

    public static func make() -> [SavedCommand] {
        func c(_ name: String, _ d: String, _ cat: CommandCategory, _ text: String, target: RunTarget = .background, sudo: Bool = false,
               confirm: Bool = false, params: [CommandParam] = [], favorite: Bool = false) -> SavedCommand {
            SavedCommand(name: name, description: d, category: cat, text: text, params: params, target: target, confirm: confirm, sudo: sudo, favorite: favorite)
        }
        func p(_ n: String, _ label: String, _ def: String = "") -> CommandParam { CommandParam(name: n, label: label, defaultValue: def) }
        return [
            // Система
            c("Время работы и нагрузка", "uptime и средняя загрузка", .system, "uptime", favorite: true),
            c("Версия ядра и системы", "uname и описание дистрибутива", .system, "uname -a; cat /etc/os-release 2>/dev/null | head -5"),
            c("Сведения о системе", "Имя хоста, ОС, ядро, виртуализация", .system, "hostnamectl 2>/dev/null || (hostname; uname -a)"),
            c("Процессор", "Модель, ядра, частоты", .system, "lscpu 2>/dev/null || grep -m1 'model name' /proc/cpuinfo"),
            c("Память", "Использование ОЗУ и подкачки", .system, "free -h", favorite: true),
            c("Нужна ли перезагрузка", "Проверка файла reboot-required после обновлений", .system, "if [ -f /var/run/reboot-required ]; then echo 'Требуется перезагрузка'; cat /var/run/reboot-required.pkgs 2>/dev/null; else echo 'Перезагрузка не требуется'; fi"),
            c("Дата, время и часовой пояс", "timedatectl: синхронизация времени", .system, "timedatectl 2>/dev/null || date"),
            c("Переменные окружения", "Окружение текущего сеанса (без значений, похожих на секреты)", .system, "env | grep -v -i -E 'pass|secret|token|key' | sort"),
            c("Сведения об оборудовании", "Устройства PCI и USB", .system, "lspci 2>/dev/null; lsusb 2>/dev/null"),

            // Мониторинг
            c("Топ процессов по CPU", "Десять самых нагруженных процессов", .monitoring, "ps -eo pid,user,pcpu,pmem,comm --sort=-pcpu | head -11"),
            c("Топ процессов по памяти", "Десять процессов с наибольшим RSS", .monitoring, "ps -eo pid,user,pmem,rss,comm --sort=-rss | head -11"),
            c("Интерактивный top", "Монитор процессов в терминале", .monitoring, "top", target: .newTab),
            c("htop или top", "htop, если установлен", .monitoring, "htop 2>/dev/null || top", target: .newTab),
            c("Снимок top", "Один кадр top без интерактива", .monitoring, "top -b -n 1 | head -25"),
            c("vmstat: пять замеров", "Процессы, память, ввод-вывод, CPU", .monitoring, "vmstat 1 5"),
            c("Давление ресурсов (PSI)", "Показатели /proc/pressure: CPU, память, диск", .monitoring, "for f in cpu memory io; do echo \"== $f\"; cat /proc/pressure/$f 2>/dev/null || echo 'PSI недоступен'; done"),
            c("Процессы-зомби", "Завершившиеся, но не принятые родителем", .monitoring, "ps -eo pid,ppid,stat,comm | awk '$3 ~ /Z/ || NR==1'"),
            c("Найти процесс по имени", "pgrep с командной строкой", .monitoring, "pgrep -a {{name}}", params: [p("name", "Имя или шаблон", "nginx")]),
            c("События нехватки памяти (OOM)", "Какие процессы убивал OOM-killer", .monitoring, "dmesg -T 2>/dev/null | grep -i -E 'out of memory|oom-kill|killed process' | tail -20 || journalctl -k --no-pager | grep -i oom | tail -20", sudo: true),
            c("Нагрузка по ядрам", "mpstat, если установлен", .monitoring, "mpstat -P ALL 1 3 2>/dev/null || echo 'mpstat не установлен (пакет sysstat)'"),

            // Сеть
            c("Открытые порты", "Слушающие TCP/UDP-сокеты", .network, "ss -tulpn 2>/dev/null || netstat -tulpn", sudo: false),
            c("Сетевые адреса", "Интерфейсы и их IP", .network, "ip -br addr 2>/dev/null || ip addr"),
            c("Маршруты", "Таблица маршрутизации", .network, "ip route; echo; ip -6 route 2>/dev/null"),
            c("DNS-настройки", "Серверы имён и домены поиска", .network, "resolvectl status 2>/dev/null | head -30 || cat /etc/resolv.conf"),
            c("Разрешить имя (DNS)", "Какие адреса у имени", .network, "getent hosts {{host}} || echo 'Имя не разрешается'", params: [p("host", "Имя узла", "example.com")]),
            c("Проверка связи", "ping заданного узла (4 пакета)", .network, "ping -c 4 {{host}}", params: [p("host", "Узел", "1.1.1.1")]),
            c("Проверка порта", "Открыт ли порт на узле", .network, "nc -zv -w 5 {{host}} {{port}} 2>&1 || echo 'Порт недоступен или nc не установлен'", params: [p("host", "Узел", "127.0.0.1"), p("port", "Порт", "22")]),
            c("Трассировка маршрута", "traceroute или tracepath", .network, "traceroute -m 20 {{host}} 2>/dev/null || tracepath {{host}}", params: [p("host", "Узел", "1.1.1.1")]),
            c("Внешний IP-адрес", "Адрес сервера, каким его видит интернет", .network, "curl -fsS --max-time 8 https://api.ipify.org; echo"),
            c("Статистика соединений", "Сводка ss: TCP по состояниям", .network, "ss -s"),
            c("Трафик интерфейсов", "Счётчики пакетов и ошибок", .network, "ip -s link"),
            c("Правила файрвола (ufw)", "Состояние и правила ufw", .network, "ufw status verbose", sudo: true),
            c("Правила iptables", "Все цепочки со счётчиками", .network, "iptables -L -n -v --line-numbers", sudo: true),
            c("Правила nftables", "Полный набор правил", .network, "nft list ruleset", sudo: true),

            // Диски
            c("Свободное место", "Файловые системы", .disks, "df -hT -x tmpfs -x devtmpfs", favorite: true),
            c("Свободные inode", "Когда место есть, а файлы не создаются", .disks, "df -i -x tmpfs -x devtmpfs"),
            c("Блочные устройства", "Диски, разделы, файловые системы", .disks, "lsblk -f"),
            c("Точки монтирования", "Что и куда смонтировано", .disks, "findmnt --real 2>/dev/null || mount | grep -v -E 'tmpfs|cgroup|proc|sysfs'"),
            c("Крупнейшие каталоги", "Размер подкаталогов, по убыванию", .disks, "du -xh --max-depth=1 {{path}} 2>/dev/null | sort -rh | head -15", params: [p("path", "Каталог", "/var")]),
            c("Крупнейшие файлы", "Файлы больше 100 МБ в каталоге", .disks, "find {{path}} -xdev -type f -size +100M -exec ls -lh {} + 2>/dev/null | sort -k5 -rh | head -20", params: [p("path", "Каталог", "/")]),
            c("Размер каталога", "Общий размер", .disks, "du -sh {{path}} 2>/dev/null", params: [p("path", "Каталог", "/var/log")]),
            c("Состояние диска (SMART)", "Общая оценка здоровья диска", .disks, "smartctl -H -A {{device}}", sudo: true, params: [p("device", "Устройство", "/dev/sda")]),
            c("Нагрузка на диски", "iostat, если установлен", .disks, "iostat -xz 1 3 2>/dev/null || echo 'iostat не установлен (пакет sysstat)'"),

            // GPU
            c("Состояние GPU NVIDIA", "nvidia-smi", .gpu, "nvidia-smi"),
            c("Температура и питание GPU", "Краткая сводка по каждой видеокарте", .gpu, "nvidia-smi --query-gpu=index,name,utilization.gpu,temperature.gpu,power.draw,clocks.sm,memory.used,memory.total --format=csv"),
            c("Процессы на GPU", "Какие программы используют видеокарту", .gpu, "nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv"),
            c("Наблюдение за GPU", "Обновляемый вывод nvidia-smi в терминале", .gpu, "watch -n 1 nvidia-smi", target: .newTab),
            c("Состояние GPU AMD", "rocm-smi", .gpu, "rocm-smi 2>/dev/null || echo 'rocm-smi не установлен'"),

            // Docker
            c("Контейнеры Docker", "Запущенные контейнеры", .docker, "docker ps --format 'table {{.Names}}\\t{{.Image}}\\t{{.Status}}'"),
            c("Все контейнеры Docker", "Включая остановленные", .docker, "docker ps -a --format 'table {{.Names}}\\t{{.Image}}\\t{{.Status}}'"),
            c("Образы Docker", "Локальные образы и их размер", .docker, "docker images"),
            c("Ресурсы контейнеров", "CPU и память каждого контейнера", .docker, "docker stats --no-stream"),
            c("Место, занятое Docker", "Образы, контейнеры, тома, кэш", .docker, "docker system df"),
            c("Логи контейнера", "Последние 100 строк", .docker, "docker logs --tail 100 {{container}} 2>&1", params: [p("container", "Контейнер")]),
            c("Перезапустить контейнер", "docker restart", .docker, "docker restart {{container}}", confirm: true, params: [p("container", "Контейнер")]),
            c("Docker Compose: состояние", "Службы проекта в текущем каталоге", .docker, "docker compose ps 2>/dev/null || docker-compose ps"),
            c("Очистка Docker", "Удаляет остановленные контейнеры и неиспользуемые образы без тегов", .docker, "docker system prune -f", confirm: true),

            // Службы
            c("Ошибочные службы", "systemctl --failed", .services, "systemctl --failed --no-pager"),
            c("Состояние службы", "Подробный статус одной службы", .services, "systemctl status {{unit}} --no-pager", params: [p("unit", "Служба", "ssh.service")]),
            c("Журнал службы", "Последние 100 строк журнала", .services, "journalctl -u {{unit}} -n 100 --no-pager", params: [p("unit", "Служба", "ssh.service")]),
            c("Перезапустить службу", "systemctl restart, нужны права администратора", .services, "systemctl restart {{unit}}", sudo: true, params: [p("unit", "Служба", "nginx.service")]),
            c("Таймеры systemd", "Расписание срабатываний", .services, "systemctl list-timers --all --no-pager"),
            c("Службы с автозапуском", "Включённые при загрузке", .services, "systemctl list-unit-files --state=enabled --no-pager"),
            c("Что тормозит загрузку", "Самые долгие службы при старте", .services, "systemd-analyze blame 2>/dev/null | head -20"),
            c("Ошибки в журнале за час", "journalctl -p err", .services, "journalctl -p err --since '1 hour ago' --no-pager | tail -50"),
            c("Размер журнала", "Сколько места занимает journald", .services, "journalctl --disk-usage"),

            // Пользователи
            c("Кто вошёл", "Текущие сеансы пользователей", .users, "w"),
            c("Последние входы", "Последние 20 входов", .users, "last -n 20"),
            c("Неудачные попытки входа", "Последние 20 по журналу btmp", .users, "lastb -n 20", sudo: true),
            c("Пользователи с оболочкой", "Имена, UID и shell учётных записей, которым можно входить", .users, "awk -F: '$7 !~ /(nologin|false)$/ {print $1, $3, $7}' /etc/passwd"),
            c("Администраторы (sudo)", "Участники групп sudo и wheel", .users, "getent group sudo wheel admin"),
            c("Мои права", "id и группы текущего пользователя", .users, "id"),
            c("SSH-ключи пользователя", "Файлы в ~/.ssh и авторизованные ключи (только отпечатки)", .users, "ls -la ~/.ssh 2>/dev/null; ssh-keygen -lf ~/.ssh/authorized_keys 2>/dev/null"),

            // Обслуживание
            c("Обновить список пакетов (apt)", "apt update, нужны права администратора", .maintenance, "apt-get update", sudo: true),
            c("Доступные обновления (apt)", "Какие пакеты можно обновить", .maintenance, "apt list --upgradable 2>/dev/null"),
            c("Обновить пакеты (apt)", "apt upgrade без вопросов", .maintenance, "apt-get upgrade -y", sudo: true, confirm: true),
            c("Доступные обновления (dnf)", "Для Fedora, RHEL, Rocky, Alma", .maintenance, "dnf check-update 2>/dev/null || yum check-update"),
            c("Очистка пакетов (apt)", "autoremove и очистка кэша", .maintenance, "apt-get autoremove -y && apt-get clean", sudo: true, confirm: true),
            c("Очистка журнала старше 7 дней", "journalctl --vacuum-time", .maintenance, "journalctl --vacuum-time=7d", sudo: true),
            c("Проверка конфигурации nginx", "nginx -t", .maintenance, "nginx -t", sudo: true),
            c("Перечитать конфигурацию nginx", "reload без разрыва соединений", .maintenance, "nginx -t && systemctl reload nginx", sudo: true, confirm: true),
            c("Сертификаты Let's Encrypt", "certbot certificates", .maintenance, "certbot certificates", sudo: true),
            c("Срок действия сертификата сайта", "Даты выдачи и окончания TLS-сертификата", .maintenance, "echo | openssl s_client -servername {{host}} -connect {{host}}:443 2>/dev/null | openssl x509 -noout -subject -dates", params: [p("host", "Домен", "example.com")]),
            c("Архив каталога в домашнюю папку", "tar.gz с датой в имени", .maintenance, "tar czf \"$HOME/backup-$(date +%Y%m%d-%H%M%S).tar.gz\" {{path}} && ls -lh \"$HOME\"/backup-*.tar.gz | tail -1", confirm: true, params: [p("path", "Каталог", "/etc")]),
            c("Планировщик cron: мои задачи", "crontab -l", .maintenance, "crontab -l 2>/dev/null || echo 'crontab пуст'"),
        ]
    }
}
