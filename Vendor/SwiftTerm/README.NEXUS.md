# SwiftTerm в NEXUS

Локальный исходный пакет на основе [SwiftTerm v1.99.6](https://github.com/migueldeicaza/SwiftTerm/tree/v1.99.6), коммит `2ac12e98beadedc67cd56e622285a38f369075b8`. Лицензия MIT находится в `LICENSE`. Включены исходники терминала, генератор таблицы XTGETTCAP и исходная запись terminfo.

Пакет собирается для macOS существующими SwiftPM и Apple SDK. Изменения NEXUS в терминальном ядре находятся в `Terminal.swift`, `EscapeSequenceParser.swift` и `SixelDcsHandler.swift`. `MacLocalTerminalView.swift` сбрасывает незавершённый MultipartFile при запуске следующего процесса. Они добавляют обработку iTerm2 MultipartFile и Sixel XTSMGRAPHICS в тот же поток разбора, что обслуживает локальные и SSH-сеансы. В `KittyGraphics.swift` реализованы запросы возможностей `a=q,e=…` с сохранением состояния порционной передачи. При обновлении основы нужно перенести эти изменения и прогнать `swift run NEXUSChecks --terminal-graphics`.

Безопасность: `LocalProcessTerminalView.clipboardRead` в `MacLocalTerminalView.swift` всегда возвращает `nil`, чтобы программа в терминале не могла прочитать буфер обмена Mac через OSC 52. При обновлении основы это изменение нужно перенести обязательно.

[Лицензия upstream](LICENSE)

Android: `Sources/SwiftTerm/Portable/TerminalViewportScroll.swift` добавляет публичные `scrollViewport(by:)`, `viewportOffsetFromBottom` и `scrollViewportToBottom()` для прокрутки истории без Apple-вида. Файл только добавляет API.

- `Portable/TerminalPortableZlib.swift` и ветка в `KittyGraphics.decompressZlib`: без Compression и LZ77 (Android) сжатые изображения Kitty распаковывает приложение.

- `Portable/TerminalTextSearch.swift`: добавлен. Открывает `SearchService` хостам без Apple-представления (поиск по истории на Android).

`LocalProcessTerminalView.clipboardCopy` объявлен `open`: NEXUS показывает сообщение о записи в буфер.
При обновлении SwiftTerm это нужно сохранить.
