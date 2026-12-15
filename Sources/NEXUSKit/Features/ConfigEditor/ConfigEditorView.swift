import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Окно встроенного редактора удалённого файла.
struct ConfigEditorSheet: View {
    @StateObject private var store: ConfigEditorStore
    @EnvironmentObject private var themes: ThemeStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClose = false
    @State private var confirmReload = false
    @State private var line = 1
    @State private var column = 1
    @State private var findRequest = 0
    @State private var showExtensions = false
    @State private var extensionID = ""
    @State private var installingExtension = false
    let executor: PrivilegedExecutor

    init(connection: ServerConnection, bundle: AdminBundle, path: String) {
        _store = StateObject(wrappedValue: ConfigEditorStore(connection: connection, bundle: bundle, path: path))
        executor = bundle.executor
    }

    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(p.border).frame(height: 1)
            content
            Rectangle().fill(p.border).frame(height: 1)
            footer
        }
        .frame(minWidth: 880, minHeight: 600)
        .background(p.background)
        .onAppear { store.load() }
        .onDisappear { store.close() }
        .privilegePrompt(executor)
        .overlay(alignment: .bottom) { NoticeBanner(text: $store.notice, palette: p) }
        .alert(L10n.t("config.conflict.title"), isPresented: $store.conflict) {
            Button(L10n.t("config.conflict.overwrite"), role: .destructive) { store.save(force: true) }
            Button(L10n.t("config.conflict.reload")) { store.reload() }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("config.conflict.message")) }
        .confirmationDialog(L10n.t("config.close.title"), isPresented: $confirmClose, titleVisibility: .visible) {
            Button(L10n.t("config.close.discard"), role: .destructive) { dismiss() }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("config.close.message")) }
        .confirmationDialog(L10n.t("config.reload.title"), isPresented: $confirmReload, titleVisibility: .visible) {
            Button(L10n.t("config.reload.confirm"), role: .destructive) { store.reload() }
            Button(L10n.t("common.cancel"), role: .cancel) {}
        } message: { Text(L10n.t("config.reload.message")) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").foregroundColor(p.accent)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: store.fileName).font(.headline)
                    if store.isDirty { Circle().fill(p.warning).frame(width: 8, height: 8).help(L10n.t("config.unsaved")); Text(L10n.t("config.unsaved")).font(.caption).foregroundColor(p.warning) }
                    if store.isElevated { Label(L10n.t("config.elevated"), systemImage: "lock.shield").font(.caption).foregroundColor(p.warning) }
                }
                Text(verbatim: store.path).font(.caption).foregroundColor(p.textSecondary).textSelection(.enabled).lineLimit(1)
            }
            Spacer()
            Picker("", selection: $store.format) { ForEach(ConfigFormat.allCases) { Text($0.title).tag($0) } }.labelsHidden().frame(width: 170)
            Button { findRequest += 1 } label: { Image(systemName: "magnifyingglass") }
                .help(L10n.t("config.find")).keyboardShortcut("f", modifiers: .command).disabled(store.state != .ready)
            Menu {
                Button(L10n.t("config.vscode.open")) { openInVSCode() }.disabled(store.state != .ready)
                Button(L10n.t("config.vscode.extension")) { extensionID = ""; showExtensions = true }
                    .disabled(installingExtension)
                Button(L10n.t("config.vscode.vsix")) { chooseVSIX() }.disabled(installingExtension)
            } label: {
                Label("VS Code", systemImage: "chevron.left.forwardslash.chevron.right")
            }
            .fixedSize()
            .alert(L10n.t("config.vscode.extension"), isPresented: $showExtensions) {
                TextField("publisher.extension", text: $extensionID)
                Button(L10n.t("config.vscode.install")) { installExtension(extensionID.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .disabled(!VSCodeBridge.validExtensionID(extensionID.trimmingCharacters(in: .whitespacesAndNewlines)))
                Button(L10n.t("common.cancel"), role: .cancel) {}
            }
            Button { if store.isDirty { confirmReload = true } else { store.reload() } } label: { Image(systemName: "arrow.clockwise") }.help(L10n.t("config.reload"))
            Button { store.revert() } label: { Image(systemName: "arrow.uturn.backward") }.help(L10n.t("config.revert")).disabled(!store.isDirty)
            Button(L10n.t("config.save")) { store.save() }.keyboardShortcut("s", modifiers: .command).disabled(!store.isDirty || store.saving || store.state != .ready)
            Button(L10n.t("common.close")) { if store.isDirty { confirmClose = true } else { dismiss() } }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    @ViewBuilder private var content: some View {
        switch store.state {
        case .loading:
            VStack { ProgressView(L10n.t("config.loading")) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let m):
            VStack(spacing: 12) {
                EmptyStateView(systemImage: "exclamationmark.triangle", title: L10n.t("config.failed"), message: m, expand: false)
                Button(L10n.t("files.retry")) { store.load() }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .needsElevation:
            VStack(spacing: 12) {
                EmptyStateView(systemImage: "lock.shield", title: L10n.t("config.elevation.title"), message: L10n.t("config.elevation.message"), expand: false)
                Button(L10n.t("config.elevation.open")) { store.loadElevated() }.buttonStyle(.clickingProminent)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            CodeTextView(text: $store.text, format: store.format, palette: p, line: $line, column: $column, findRequest: findRequest)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text(L10n.t("config.position", line, column)).font(.caption.monospacedDigit())
            Text(store.format.title).font(.caption)
            if let e = store.syntaxError { Label(e, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundColor(p.warning).lineLimit(1) }
            Spacer()
            if let s = store.snapshot {
                if let m = s.mode { Text(verbatim: String(m, radix: 8)).font(.system(size: 11, design: .monospaced)).foregroundColor(p.textSecondary) }
                Text(verbatim: Fmt.bytes(UInt64(store.text.utf8.count))).font(.caption).foregroundColor(p.textSecondary)
            }
            if store.saving { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 12).padding(.vertical, 5).background(p.backgroundSecondary).foregroundColor(p.textSecondary)
    }

    private func installExtension(_ argument: String) {
        guard let app = VSCodeBridge.application else { store.notice = L10n.t("config.vscode.missing"); return }
        installingExtension = true
        Task {
            defer { installingExtension = false }
            do {
                try await VSCodeBridge.install(argument, in: app)
                store.notice = L10n.t("config.vscode.installed")
            } catch {
                store.notice = error.localizedDescription
            }
        }
    }

    private func chooseVSIX() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = false
        picker.allowedContentTypes = [.init(filenameExtension: "vsix") ?? .archive]
        picker.begin { response in
            if response == .OK, let url = picker.url, url.pathExtension.lowercased() == "vsix" {
                installExtension(url.path)
            }
        }
    }

    private func openInVSCode() {
        guard let app = VSCodeBridge.application else { store.notice = L10n.t("config.vscode.missing"); return }
        let picker = NSSavePanel()
        picker.title = L10n.t("config.vscode.open")
        picker.message = L10n.t("config.vscode.copyHint")
        picker.nameFieldStringValue = store.fileName
        let contents = Data(store.text.utf8)
        picker.begin { response in
            guard response == .OK, let url = picker.url else { return }
            do {
                try contents.write(to: url, options: .atomic)
                NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { _, error in
                    guard let error else { return }
                    Task { @MainActor in store.notice = error.localizedDescription }
                }
            } catch {
                store.notice = error.localizedDescription
            }
        }
    }
}

private extension NSMenuItem {
    /// Пункт с тегом действия поиска: так NSTextView открывает панель «Найти и заменить».
    static func findPanelItem(_ action: NSTextFinder.Action) -> NSMenuItem {
        let i = NSMenuItem()
        i.tag = action.rawValue
        return i
    }
}

// MARK: - Текстовое поле с нумерацией строк и подсветкой

struct CodeTextView: NSViewRepresentable {
    @Binding var text: String
    let format: ConfigFormat
    let palette: Palette
    @Binding var line: Int
    @Binding var column: Int
    let findRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .noBorder
        let tv = NSTextView()
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.delegate = context.coordinator
        scroll.documentView = tv
        let ruler = LineNumberRuler(textView: tv)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        context.coordinator.textView = tv
        context.coordinator.ruler = ruler
        tv.string = text
        context.coordinator.applyAppearance(palette)
        context.coordinator.highlight(format: format)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.textView else { return }
        if tv.string != text {
            let sel = tv.selectedRange()
            c.updatingFromModel = true
            tv.string = text
            c.updatingFromModel = false
            tv.setSelectedRange(NSRange(location: min(sel.location, (text as NSString).length), length: 0))
            c.ruler?.recount()
            c.highlight(format: format)
        } else if c.lastFormat != format || c.lastPaletteKey != c.paletteKey(palette) {
            c.applyAppearance(palette)
            c.highlight(format: format)
        }
        if c.lastFindRequest != findRequest {
            c.lastFindRequest = findRequest
            DispatchQueue.main.async { [weak tv] in
                guard let tv, let window = tv.window else { return }
                window.makeFirstResponder(tv)
                tv.performTextFinderAction(NSMenuItem.findPanelItem(.showFindInterface))
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeTextView
        weak var textView: NSTextView?
        var ruler: LineNumberRuler?
        var updatingFromModel = false
        var lastFormat: ConfigFormat?
        var lastFindRequest: Int
        var lastPaletteKey = ""
        private var pending: DispatchWorkItem?

        init(_ p: CodeTextView) { parent = p; lastFindRequest = p.findRequest }

        func paletteKey(_ p: Palette) -> String { "\(p.background)\(p.accent)" }

        func applyAppearance(_ p: Palette) {
            guard let tv = textView else { return }
            lastPaletteKey = paletteKey(p)
            tv.backgroundColor = NSColor(p.background)
            tv.insertionPointColor = NSColor(p.accent)
            tv.textColor = NSColor(p.text)
            tv.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
            tv.selectedTextAttributes = [.backgroundColor: NSColor(p.selection)]
            tv.typingAttributes = [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular), .foregroundColor: NSColor(p.text)]
            ruler?.apply(background: NSColor(p.backgroundSecondary), foreground: NSColor(p.textSecondary))
        }

        private func color(_ k: TokenKind) -> NSColor {
            let p = parent.palette
            switch k {
            case .comment: return NSColor(p.textSecondary)
            case .string: return NSColor(p.success)
            case .number: return NSColor(p.warning)
            case .keyword: return NSColor(p.accent)
            case .key: return NSColor(p.chart.first ?? p.accent)
            case .section: return NSColor(p.chart.count > 3 ? p.chart[3] : p.accent)
            case .variable: return NSColor(p.chart.count > 2 ? p.chart[2] : p.accent)
            }
        }

        func highlight(format: ConfigFormat) {
            guard let tv = textView, let storage = tv.textStorage else { return }
            lastFormat = format
            let full = NSRange(location: 0, length: storage.length)
            let tokens = SyntaxHighlighter.tokens(in: tv.string, format: format)
            storage.beginEditing()
            storage.removeAttribute(.foregroundColor, range: full)
            storage.addAttribute(.foregroundColor, value: NSColor(parent.palette.text), range: full)
            for t in tokens where NSMaxRange(t.range) <= storage.length {
                storage.addAttribute(.foregroundColor, value: color(t.kind), range: t.range)
            }
            storage.endEditing()
        }

        func textDidChange(_ notification: Notification) {
            guard !updatingFromModel, let tv = textView else { return }
            parent.text = tv.string
            ruler?.recount()
            pending?.cancel()
            let w = DispatchWorkItem { [weak self] in if let self { self.highlight(format: self.parent.format) } }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: w)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = textView else { return }
            let loc = tv.selectedRange().location
            let (l, c) = ruler?.position(of: loc) ?? (1, 1)
            DispatchQueue.main.async { [parent] in parent.line = l; parent.column = c }
        }
    }
}

/// Линейка с номерами строк. Начала строк пересчитываются при изменении текста.
final class LineNumberRuler: NSRulerView {
    private weak var tv: NSTextView?
    private var starts: [Int] = [0]
    private var bg = NSColor.windowBackgroundColor
    private var fg = NSColor.secondaryLabelColor

    init(textView: NSTextView) {
        tv = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 46
        recount()
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: textView.enclosingScrollView?.contentView)
    }

    required init(coder: NSCoder) { fatalError() }

    func apply(background: NSColor, foreground: NSColor) { bg = background; fg = foreground; needsDisplay = true }

    @objc private func redraw() { needsDisplay = true }

    func recount() {
        guard let s = tv?.string else { return }
        var out = [0]
        let ns = s as NSString
        var i = 0
        while i < ns.length {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: i, length: ns.length - i))
            if r.location == NSNotFound { break }
            out.append(r.location + 1)
            i = r.location + 1
        }
        starts = out
        let digits = max(3, String(out.count).count)
        ruleThickness = CGFloat(digits) * 8 + 24
        needsDisplay = true
    }

    func position(of location: Int) -> (Int, Int) {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= location { lo = mid } else { hi = mid - 1 }
        }
        return (lo + 1, location - starts[lo] + 1)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        bg.setFill()
        bounds.fill()
        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: fg]
        let origin = tv.textContainerOrigin.y
        var lineNo = position(of: chars.location).0
        var idx = starts[lineNo - 1]
        let ns = tv.string as NSString
        while idx <= NSMaxRange(chars), idx <= ns.length {
            let gi = lm.glyphIndexForCharacter(at: min(idx, max(ns.length - 1, 0)))
            var r = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: nil)
            if ns.length == 0 { r = NSRect(x: 0, y: 0, width: 0, height: 15) }
            let y = r.minY + origin - visible.minY
            let label = String(lineNo) as NSString
            let size = label.size(withAttributes: attrs)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y + (r.height - size.height) / 2), withAttributes: attrs)
            lineNo += 1
            if lineNo > starts.count { break }
            idx = starts[lineNo - 1]
        }
    }
}
