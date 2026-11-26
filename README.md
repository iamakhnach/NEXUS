# NEXUS

Нативное приложение для macOS 13+ (Apple Silicon и Intel) для управления Linux-серверами по SSH.
Весь интерфейс на русском. Swift 5.9, SwiftUI + AppKit, единственная внешняя зависимость — SwiftTerm.

## Возможности

Обзор (Dashboard) · Метрики с историей (агент на Go) · Процессы · Сеть · Файлы (SFTP) · Терминал (вкладки, разделение, tmux) ·
Службы systemd · Пользователи · Планировщик (cron и systemd-таймеры) · Сценарии · Библиотека команд · Уведомления ·
Редактор конфигураций · Менеджер серверов · ИИ-сервер (управление локальной LLM на llama.cpp) · 8 тем оформления (в том числе «Матрица» с эффектом «падающий код»).

## Сборка и запуск

Нужны только Command Line Tools (Xcode не нужен).

```bash
scripts/make-app.sh          # build/NEXUS.app, универсальный (arm64 + x86_64), ad-hoc подпись
scripts/make-dmg.sh          # build/NEXUS-<версия>.dmg
open build/NEXUS.app
```

Первый запуск неподписанного приложения: ПКМ → «Открыть» (Gatekeeper). Для распространения — `scripts/release.sh`
(подпись Developer ID и нотаризация, нужны учётные данные Apple; см. `docs/ARCHITECTURE.md`, «Этап 10»).

## Проверки

```bash
swift run NEXUSChecks                         # ~1200 проверок без внешних зависимостей
scripts/test-sshd.sh start /tmp/nx-ssh        # локальный sshd на 127.0.0.1:2222 для интеграционных проверок
NEXUS_TEST_SSH_DIR=/tmp/nx-ssh swift run NEXUSChecks
scripts/test-sshd.sh stop /tmp/nx-ssh
(cd agent && go test ./...)                   # проверки агента
```

XCTest не используется: под Command Line Tools он недоступен, поэтому проверки — исполняемый модуль `NEXUSChecks`.
Демо-«Linux-сервер» для ручной проверки интерфейса: `scripts/fake-linux-sshd.sh`.

## Устройство

`Sources/NEXUSKit` — вся логика и интерфейс, `Sources/NEXUS` — точка входа, `Sources/NEXUSChecks` — проверки, `agent/` — агент мониторинга (Go),
`scripts/` — сборка и тестовые стенды, `assets/` — иконка. Подробно — `docs/ARCHITECTURE.md`; безопасность — `docs/SECURITY.md`.

Данные приложения: `~/Library/Application Support/NEXUS` (каталог 0700, файлы 0600; путь можно задать `NEXUS_DATA_DIR`).
Секреты (пароли, фразы ключей) — только в Keychain.
