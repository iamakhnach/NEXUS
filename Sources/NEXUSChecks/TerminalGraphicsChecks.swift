import AppKit
import NEXUSKit

@MainActor
private enum GraphicsFixture {
    static let esc = "\u{1B}"
    static let st = esc + "\\"
    static let title = "┌─ NEXUS GRAPHICS ─┐ ⣿⠿ ✓"
    static let ready = "NEXUS-PIXELS-READY"

    static func kitty(_ control: String, _ payload: String = "") -> String {
        esc + "_G" + control + ";" + payload + st
    }

    static func rgba(_ pixels: [UInt8]) -> String { Data(pixels).base64EncodedString() }

    // PNG RGB, 80×64, синий тестовый прямоугольник.
    static let bluePNG = "iVBORw0KGgoAAAANSUhEUgAAAFAAAABACAIAAAACpWdhAAAAY0lEQVR4nO3PQQ0AMBDDsONPeoPRRywFQHx3L9b+ABgYGBgYGDjT/gAYGBgYGBg40/4AGBgYGBgYONP+ABgYGBgYGDjT/gAYGBgYGBg40/4AGBgYGBgYONP+ABgYGBgYGDjSB/tM7R567MlaAAAAAElFTkSuQmCC"

    static func panel(multipart: Bool = true) -> String {
        let kittyPayload = rgba([255, 0, 0, 255, 255, 0, 0, 0])
        var output = esc + "[2J" + esc + "[H" + esc + "[?25l"
        output += esc + "[38;2;255;170;40m" + title + esc + "[0m"
        output += esc + "[3;2H Kitty              Sixel             iTerm2"
        output += esc + "[4;3H" + kitty("a=T,t=d,f=32,s=2,v=1,i=76,p=1,c=10,r=4,C=1,q=2,m=1",
                                         String(kittyPayload.prefix(4)))
        output += kitty("a=q,i=104,e=T,U=1,q=2", "ignored")
        output += kitty("m=0", String(kittyPayload.dropFirst(4)))
        output += esc + "[4;22H" + esc + "P0;1q\"1;1;70;48#1;2;0;100;0"
        output += Array(repeating: "!70~-", count: 7).joined() + "!70~" + st
        let dimensions = "inline=1;width=10;height=4;preserveAspectRatio=0"
        output += esc + "[4;40H"
        if multipart {
            let split = bluePNG.index(bluePNG.startIndex, offsetBy: 71)
            output += esc + "]1337;MultipartFile=" + dimensions + st
            output += esc + "]1337;FilePart=" + bluePNG[..<split] + "\u{7}"
            output += esc + "]1337;FilePart=" + bluePNG[split...] + st
            output += esc + "]1337;FileEnd\u{7}"
        } else {
            output += esc + "]1337;File=" + dimensions + ":" + bluePNG + "\u{7}"
        }
        output += esc + "[10;1H" + ready + "\r\n"
        return output
    }

    static func printf(_ output: String) -> String {
        // ASCII-only quoted argument works in the local shell and the SSH fixture.
        "printf '" + output.utf8.map { String(format: "\\%03o", Int($0)) }.joined() + "'; /bin/sleep 15\n"
    }

    static let queryCommand = #"""
    /usr/bin/perl -e '
      system("stty", "raw", "-echo");
      $|=1;
      print "\e_Ga=q,i=97,t=d,f=24,s=1,v=1;AAAA\e\\\e_Ga=q,i=98,e=T,U=1,C=1,f=8,t=f,c=0;bad-payload\e\\\e_Ga=q,i=99,e=f,r=2,X=1,f=32\e\\\e_Ga=q,i=100,e=Z,C=1\e\\\e_Ga=q,i=101,e=T,U=1,q=2\e\\\e[c\e[?1;1;0S\e[?1;3;512S\e[?1;1;0S\e[?1;2;0S\e[?1;4;0S\e[?2;1;0S\e[?2;4;0S\e[?3;1;0S\e]1337;Capabilities\e\\";
      my $reply="";
      my $fd="";
      vec($fd,fileno(STDIN),1)=1;
      while (select(my $readable=$fd,undef,undef,1)>0) {
        last unless sysread(STDIN,my $part,1024);
        $reply.=$part;
        last if $reply =~ /Capabilities=.*?\e\\/s;
      }
      system("stty","sane");
      print "\r\nNEXUS-REPLIES:", ($reply =~ /i=97;OK/ ? "KITTY," : "?,"),
        ($reply =~ /i=98,e=T,C=1,U=1;OK/ && $reply =~ /i=99,e=f,X=1,r=2;OK/
         && $reply =~ /i=100;OK/ && $reply !~ /i=101/ ? "FEATURES," : "?,"),
        ($reply =~ /\e\[\?[0-9;]*;4(?:;|c)/ ? "SIXEL," : "?,"),
        ($reply =~ /Capabilities=FT1USx/ ? "ITERM," : "?,"),
        ($reply =~ /\e\[\?1;0;256S(?:\e\[\?1;0;512S){2}\e\[\?1;0;256S\e\[\?1;0;1024S\e\[\?2;0;[1-9][0-9]*;[1-9][0-9]*S\e\[\?2;0;0;0S\e\[\?3;1S/ ? "XTSMGRAPHICS" : "?"), "\r\n";'
    """# + "\n"
}

@MainActor
private func bitmap(_ pane: TerminalPane) -> NSBitmapImageRep? {
    let view = pane.view
    // Обновляет снимок SwiftTerm синхронно, без зависимости от display link в CLI.
    view.setFrameSize(view.frame.size)
    let width = Int(view.bounds.width)
    let height = Int(view.bounds.height)
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    view.draw(view.bounds)
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

private func colorBounds(_ rep: NSBitmapImageRep, channel: Int) -> CGRect {
    guard let image = rep.cgImage, let rgb = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: image.width * 4, space: rgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let data = context.data else { return .null }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let pixels = data.assumingMemoryBound(to: UInt8.self)
    var bounds = CGRect.null
    for y in stride(from: 0, to: image.height, by: 3) {
        for x in stride(from: 0, to: image.width, by: 3) {
            let at = (y * image.width + x) * 4
            let primary = Int(pixels[at + channel])
            let other = Int(max(pixels[at + (channel + 1) % 3], pixels[at + (channel + 2) % 3]))
            if primary > 180 && primary - other > 95 {
                bounds = bounds.union(CGRect(x: x, y: y, width: 3, height: 3))
            }
        }
    }
    return bounds
}

@MainActor
func checkTerminalGraphics(_ pane: TerminalPane, label: String, outputDirectory: String? = nil) async {
    await test("Графика терминала через \(label): ответы PTY и пиксели AppKit") {
        let rect = NSRect(x: 0, y: 0, width: 640, height: 360)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "NEXUS — " + label
        pane.view.frame = rect
        window.contentView = pane.view
        window.orderFrontRegardless()
        defer { window.close(); pane.close() }

        pane.start()
        await checkA(await waitUntil(12) { pane.state == .running && !pane.allText().isEmpty })
        // Ждём окончания первого приглашения оболочки перед включением raw mode.
        try await Task.sleep(nanoseconds: 300_000_000)
        pane.send(text: GraphicsFixture.queryCommand.replacingOccurrences(of: "\n      ", with: " "))
        await checkA(await waitUntil(10) { pane.allText().contains("NEXUS-REPLIES:KITTY,FEATURES,SIXEL,ITERM,XTSMGRAPHICS") },
                     String(pane.allText().suffix(400)))

        pane.send(text: GraphicsFixture.printf(GraphicsFixture.panel()))
        await checkA(await waitUntil(10) { pane.allText().contains(GraphicsFixture.ready) })
        var renderedFrame: NSBitmapImageRep?
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane), !colorBounds(frame, channel: 2).isNull else { return false }
            renderedFrame = frame
            return true
        }, "нет синего изображения iTerm2 MultipartFile в кадре Core Graphics")
        guard let rendered = renderedFrame ?? bitmap(pane) else { check(false, "нет растрового кадра"); return }
        let red = colorBounds(rendered, channel: 0)
        let green = colorBounds(rendered, channel: 1)
        let blue = colorBounds(rendered, channel: 2)
        check(!red.isNull && !green.isNull && !blue.isNull, "рисуются все три протокола: \(red), \(green), \(blue)")
        check(red.maxX < green.minX && green.maxX < blue.minX, "позиционирование по колонкам")
        check(red.width < blue.width * 0.8, "прозрачная часть Kitty пропускает фон")
        check(pane.allText().contains(GraphicsFixture.title), "Unicode, Braille и псевдографика рядом с изображениями")

        let esc = GraphicsFixture.esc
        // Запускаем анимацию с первого кадра. Таймер должен показать второй кадр сам.
        pane.view.feed(text: GraphicsFixture.kitty("a=f,i=76,f=32,s=2,v=1,z=600,q=2",
                            GraphicsFixture.rgba([255, 255, 0, 255, 255, 255, 0, 0]))
                            + GraphicsFixture.kitty("a=a,i=76,r=1,z=80,c=1,s=3,v=2,q=2"))
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane) else { return false }
            return colorBounds(frame, channel: 0).isNull && !colorBounds(frame, channel: 2).isNull
        }, "новый кадр заменил красное изображение")
        pane.view.feed(text: GraphicsFixture.kitty("a=a,i=76,c=1,s=1,q=2") + esc + "[2;1H" + esc + "[1S")
        window.setContentSize(NSSize(width: 710, height: 430))
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane) else { return false }
            return !colorBounds(frame, channel: 0).isNull && !colorBounds(frame, channel: 2).isNull
        }, "изображения остаются после прокрутки и изменения размеров")
        pane.view.feed(text: GraphicsFixture.kitty("a=d,d=I,i=76,q=2"))
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane) else { return false }
            return colorBounds(frame, channel: 0).isNull && !colorBounds(frame, channel: 2).isNull
        }, "удалено только выбранное Kitty-изображение")
        pane.view.feed(text: esc + "[?1049h" + esc + "[4;3H"
                            + GraphicsFixture.kitty("a=T,f=32,s=1,v=1,i=76,c=4,r=2,C=1,q=2",
                                                    GraphicsFixture.rgba([255, 0, 0, 255])))
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane) else { return false }
            return !colorBounds(frame, channel: 0).isNull && colorBounds(frame, channel: 2).isNull
        }, "графика полноэкранной TUI изолирована от основного экрана")
        pane.view.feed(text: esc + "[?1049l")
        await checkA(await waitUntil(3) {
            guard let frame = bitmap(pane) else { return false }
            return colorBounds(frame, channel: 0).isNull && !colorBounds(frame, channel: 2).isNull
        }, "выход из TUI возвращает графику основного экрана")

        let osc = esc + "]1337;"
        let ready = "NEXUS-INVALID-MULTIPART-CHECKED"
        let part = osc + "FilePart=" + GraphicsFixture.bluePNG + GraphicsFixture.st
        let end = osc + "FileEnd" + GraphicsFixture.st
        pane.view.feed(text: esc + "[?1049h" + esc + "[H" + part + end
                       + osc + "MultipartFile=inline=1;width=10" + GraphicsFixture.st
                       + part
                       + osc + "MultipartFile=inline=0" + GraphicsFixture.st
                       + end + ready)
        await checkA(await waitUntil(3) { pane.allText().contains(ready) })
        if let frame = bitmap(pane) {
            check(colorBounds(frame, channel: 2).isNull,
                  "часть без заголовка и отменённый перенос не рисуют картинку")
        } else {
            check(false, "нет кадра для проверки отменённого переноса")
        }
        pane.view.feed(text: esc + "[?1049l")

        if let outputDirectory {
            let folder = URL(fileURLWithPath: outputDirectory, isDirectory: true)
            let png = folder.appendingPathComponent("terminal-\(label).png")
            try rendered.representation(using: .png, properties: [:])?.write(to: png)
            pane.view.feed(text: "\u{1B}c" + GraphicsFixture.panel(multipart: false))
            pane.enableHardwareAcceleration()
            if pane.view.isUsingMetalRenderer {
                window.center()
                window.orderFrontRegardless()
                pane.view.drawMetalFrameNow()
                try await Task.sleep(nanoseconds: 350_000_000)
                let gpu = folder.appendingPathComponent("terminal-\(label)-metal.png")
                let shot = try await ProcessRunner.run(executable: "/usr/sbin/screencapture",
                    arguments: ["-x", "-o", "-l", String(window.windowNumber), gpu.path], timeout: 5)
                if shot.exitCode == 0, let data = try? Data(contentsOf: gpu), let screenshot = NSBitmapImageRep(data: data) {
                    check((0..<3).allSatisfy { !colorBounds(screenshot, channel: $0).isNull },
                          "реальный кадр Metal содержит цвета всех трёх протоколов")
                } else {
                    print("  (Metal запущен, чтение пикселей окна недоступно)")
                }
            } else {
                print("  (Metal недоступен, использован Core Graphics)")
            }
        }
    }
}

/// Пока выполняется `body`, чтение текста из буфера обмена в этом процессе возвращает тестовую строку.
/// Настоящий буфер пользователя не читается и не меняется.
@MainActor
private func withFakeClipboardText(_ text: String, _ body: @MainActor () async throws -> Void) async throws {
    let selector = NSSelectorFromString("stringForType:")
    guard let method = class_getInstanceMethod(object_getClass(NSPasteboard.general), selector) else {
        check(false, "не удалось подменить чтение буфера обмена")
        return
    }
    let block: @convention(block) (AnyObject, NSString) -> NSString? = { _, _ in text as NSString }
    let original = method_setImplementation(method, imp_implementationWithBlock(block))
    defer { method_setImplementation(method, original) }
    check(NSPasteboard.general.string(forType: .string) == text, "подмена буфера обмена не сработала")
    try await body()
}

/// Программа на сервере не должна получить буфер обмена Mac: ни через OSC 52, ни через Kitty OSC 5522.
/// Скрипт проверки печатает только итог (LEAK или NONE), само содержимое буфера никуда не выводится.
@MainActor
func checkTerminalClipboardPrivacy(_ pane: TerminalPane) async {
    await test("Буфер обмена Mac не читается программой из терминала (OSC 52, OSC 5522)") {
        defer { pane.close() }
        try await withFakeClipboardText("NEXUS-FAKE-CLIPBOARD") {
            pane.start()
            await checkA(await waitUntil(12) { pane.state == .running && !pane.allText().isEmpty })
            try await Task.sleep(nanoseconds: 300_000_000)
            // DA в конце — контроль, что ответы терминала вообще доходят; после него ждём секунду тишины.
            let script = #"""
            /usr/bin/perl -e '
              system("stty", "raw", "-echo");
              $|=1;
              print "\e]52;c;?\a\e]52;p;?\a\e]52;;?\e\\\e]5522;type=read;dGV4dC9wbGFpbg==\e\\\e[c";
              my $reply="";
              my $fd="";
              vec($fd,fileno(STDIN),1)=1;
              while (select(my $readable=$fd,undef,undef,1)>0) {
                last unless sysread(STDIN,my $part,65536);
                $reply.=$part;
              }
              system("stty","sane");
              print "\r\nNEXUS-CLIPBOARD:", ($reply !~ /\e\[\?[0-9;]*c/ ? "NOREPLY" : $reply =~ /\e\]52;|status=DATA/ ? "LEAK" : "NONE"), "\r\n";'
            """# + "\n"
            pane.send(text: script.replacingOccurrences(of: "\n  ", with: " "))
            await checkA(await waitUntil(10) {
                let text = pane.allText()
                return text.contains("NEXUS-CLIPBOARD:NONE") || text.contains("NEXUS-CLIPBOARD:LEAK")
                    || text.contains("NEXUS-CLIPBOARD:NOREPLY")
            })
            check(pane.allText().contains("NEXUS-CLIPBOARD:NONE"), "терминал ответил на запрос чтения буфера обмена")
        }
    }
}

@MainActor
func runLocalTerminalGraphicsChecks() async {
    _ = NSApplication.shared
    let workspace = TerminalWorkspace(store: JSONFileStore(url: tempURL("terminal.json")),
                                      hostProvider: { _ in nil }, palette: { BuiltInThemes.graphite.terminalPalette })
    let tab = workspace.openLocalTab()
    guard let id = workspace.tab(tab)?.focusedPane, let pane = workspace.pane(id, tab: tab) else {
        check(false, "не создана локальная панель")
        return
    }
    await checkTerminalGraphics(pane, label: "local", outputDirectory: ProcessInfo.processInfo.environment["NEXUS_TEST_GRAPHICS_DIR"])
    let clipboardTab = workspace.openLocalTab()
    if let id = workspace.tab(clipboardTab)?.focusedPane, let pane = workspace.pane(id, tab: clipboardTab) {
        await checkTerminalClipboardPrivacy(pane)
    } else {
        check(false, "не создана панель для проверки буфера обмена")
    }
    workspace.shutdown()
}
