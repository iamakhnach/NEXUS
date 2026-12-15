import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Экран «Терминал»: нужен выбранный сервер; пока он не подключён — предложение подключиться.
struct TerminalRoute: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let id = app.selectedServerID, let conn = manager.connection(for: id) {
            Content(connection: conn)
        } else {
            EmptyStateView(systemImage: AppSection.terminal.systemImage,
                           title: L10n.t("placeholder.noServer"), message: L10n.t("placeholder.noServer.hint"))
        }
    }

    private struct Content: View {
        @ObservedObject var connection: ServerConnection
        @EnvironmentObject private var workspace: TerminalWorkspace

        var body: some View {
            // Если соединение пропало, а вкладки уже открыты, показываем их (панели сами переподключатся).
            if connection.state == .connected || !workspace.tabs(for: connection.id).isEmpty {
                TerminalScreen(serverID: connection.id, connection: connection)
                    .onChange(of: connection.state) { state in
                        if state == .connected, let tab = workspace.selectedTab(for: connection.id) {
                            workspace.ensureStarted(tab: tab.id)
                        }
                    }
            } else {
                DisconnectedStateView(connection: connection, section: .terminal)
            }
        }
    }
}

struct TerminalScreen: View {
    let serverID: UUID
    var connection: ServerConnection?
    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore

    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var showSettings = false
    @State private var notice: String?

    private var tabs: [TerminalTabState] { workspace.tabs(for: serverID) }
    private var current: TerminalTabState? { workspace.selectedTab(for: serverID) }
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Rectangle().fill(p.border).frame(height: 1)
            ZStack(alignment: .bottom) {
                if let tab = current {
                    SplitTreeView(tabID: tab.id, node: tab.layout, path: [])
                        .id(tab.id)
                } else {
                    VStack(spacing: 0) {
                        EmptyStateView(systemImage: "terminal", title: L10n.t("terminal.empty.title"),
                                       message: L10n.t("terminal.empty.hint"), expand: false)
                        Button { workspace.openTab(server: serverID) } label: {
                            Label(L10n.t("terminal.new"), systemImage: "plus")
                        }
                        .buttonStyle(.clickingProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let n = notice {
                    Text(n).font(.callout).padding(.horizontal, 12).padding(.vertical, 6)
                        .background(p.warning).foregroundColor(p.background).clipShape(Capsule()).padding(12)
                }
            }
            .background(Color(hex: themes.current.terminalPalette.background))
        }
        .onAppear {
            if let t = current { workspace.ensureStarted(tab: t.id) }
        }
    }

    // MARK: Панель вкладок

    private var tabBar: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(tabs) { tab in chip(tab) }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
            Spacer(minLength: 0)
            toolbar
        }
        .background(p.backgroundSecondary)
    }

    @ViewBuilder private func chip(_ tab: TerminalTabState) -> some View {
        let selected = current?.id == tab.id
        HStack(spacing: 2) {
            // Нажатия и перетаскивание — только на названии: если вешать их на всю вкладку, они перехватывают крестик.
            HStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5).fill(p.color(for: tab.colorTag)).frame(width: 3, height: 16)
                TabStateDot(tab: tab)
                if renaming == tab.id {
                    TextField("", text: $renameText, onCommit: { workspace.rename(tab.id, to: renameText); renaming = nil })
                        .textFieldStyle(.plain).frame(width: 130)
                        .onExitCommand { renaming = nil }
                } else {
                    Text(verbatim: tab.title).lineLimit(1).frame(maxWidth: 170)
                    if tab.persistent { Image(systemName: "pin.fill").font(.caption2).foregroundColor(p.textSecondary).help(L10n.t("terminal.tmux.badge")) }
                }
            }
            .padding(.leading, 10).padding(.vertical, 5)
            .contentShape(Rectangle())
            .onTapGesture { workspace.selectTab(tab.id) }
            // Двойное нажатие распознаётся параллельно, чтобы выбор вкладки не ждал его.
            .simultaneousGesture(TapGesture(count: 2).onEnded { renameText = tab.title; renaming = tab.id })
            .onDrag { NSItemProvider(object: tab.id.uuidString as NSString) }

            Button { workspace.closeTab(tab.id) } label: {
                // Сам значок крошечный: нажимается вся область вокруг него.
                Image(systemName: "xmark").font(.caption2).frame(width: 24, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(.clickingPlain).foregroundColor(p.textSecondary).help(L10n.t("terminal.tab.close"))
            .padding(.trailing, 2)
        }
        .background(selected ? p.selection : p.card.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(selected ? p.accent.opacity(0.6) : Color.clear, lineWidth: 1))
        .textSelection(.disabled)
        .onDrop(of: [.plainText], delegate: TabDropDelegate(target: tab.id, workspace: workspace))
        .contextMenu { tabMenu(tab) }
    }

    @ViewBuilder private func tabMenu(_ tab: TerminalTabState) -> some View {
        Button(L10n.t("terminal.tab.rename")) { renameText = tab.title; renaming = tab.id }
        Button(L10n.t("terminal.tab.duplicate")) { workspace.duplicateTab(tab.id) }
        Menu(L10n.t("terminal.tab.color")) {
            ForEach(ColorTag.allCases, id: \.self) { tag in
                Button(tag.title) { workspace.setColor(tab.id, tag) }
            }
        }
        if connection != nil {
            Toggle(L10n.t("terminal.tab.persistent"), isOn: Binding(get: { tab.persistent }, set: { setPersistent(tab, $0) }))
        }
        Divider()
        Button(L10n.t("terminal.tab.close"), role: .destructive) { workspace.closeTab(tab.id) }
    }

    /// Включение tmux: сначала проверяем, что он есть на сервере.
    private func setPersistent(_ tab: TerminalTabState, _ on: Bool) {
        guard let connection else { return }
        guard on else { workspace.setPersistent(tab.id, false); return }
        Task {
            let r = try? await connection.exec("command -v tmux", timeout: 15)
            if r?.succeeded == true {
                workspace.setPersistent(tab.id, true)
                show(L10n.t("terminal.tmux.enabled"))
            } else {
                show(L10n.t("terminal.tmux.missing"))
            }
        }
    }

    private func show(_ text: String) {
        withAnimation { notice = text }
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            withAnimation { if notice == text { notice = nil } }
        }
    }

    // MARK: Кнопки

    private var toolbar: some View {
        HStack(spacing: 4) {
            Menu {
                Button(L10n.t("terminal.new")) { workspace.openTab(server: serverID) }
                if connection != nil {
                    Button(L10n.t("terminal.new.persistent")) { newPersistent() }
                }
            } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton).frame(width: 30)
                .help(L10n.t("terminal.new.help"))
            Menu {
                Button(L10n.t("terminal.split.h")) { if let t = current { workspace.split(tab: t.id, axis: .horizontal) } }
                Button(L10n.t("terminal.split.v")) { if let t = current { workspace.split(tab: t.id, axis: .vertical) } }
                Divider()
                Button(L10n.t("terminal.pane.close")) { if let t = current { workspace.closePane(tab: t.id, pane: t.focusedPane) } }
            } label: { Image(systemName: "rectangle.split.2x1") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30)
                .help(L10n.t("terminal.split.h"))
            bar("magnifyingglass", L10n.t("terminal.find")) { toggleFind() }
            Menu {
                Button(L10n.t("terminal.font.larger")) { workspace.adjustFont(by: 1) }
                Button(L10n.t("terminal.font.smaller")) { workspace.adjustFont(by: -1) }
                Button(L10n.t("terminal.fullscreen")) { NSApp.keyWindow?.toggleFullScreen(nil) }
                Divider()
                Button(L10n.t("terminal.settings")) { showSettings = true }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 30)
                .popover(isPresented: $showSettings) { TerminalSettings().environmentObject(workspace).environmentObject(themes) }
        }
        .padding(.horizontal, 8)
    }

    private func bar(_ image: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: image).frame(width: 24, height: 22) }
            .buttonStyle(.clickingPlain).textSelection(.disabled).foregroundColor(p.textSecondary).help(help)
    }

    private func newPersistent() {
        let id = workspace.openTab(server: serverID, persistent: false)
        if let t = workspace.tab(id) { setPersistent(t, true) }
    }

    private func toggleFind() {
        guard let t = current, let pane = workspace.pane(t.focusedPane, tab: t.id) else { return }
        pane.findVisible.toggle()
        if !pane.findVisible { pane.clearFind() }
    }
}

private struct TabStateDot: View {
    let tab: TerminalTabState
    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let _ = workspace.revision
        let states = tab.layout.panes.compactMap { workspace.pane($0, tab: tab.id)?.state }
        let p = themes.palette
        let color: Color = states.contains(.running) ? p.success
            : states.contains { if case .reconnecting = $0 { return true }; return $0 == .waiting || $0 == .starting } ? p.warning
            : p.textSecondary
        StatusDot(color: color)
    }
}

private struct TabDropDelegate: DropDelegate {
    let target: UUID
    let workspace: TerminalWorkspace

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String, let id = UUID(uuidString: raw) else { return }
            Task { @MainActor in workspace.moveTab(id, before: target) }
        }
        return true
    }
}

// MARK: - Дерево панелей

struct SplitTreeView: View {
    let tabID: UUID
    let node: SplitNode
    let path: [Bool]

    var body: some View {
        switch node {
        case .pane(let id):
            PaneView(tabID: tabID, paneID: id)
        case .split(let axis, let ratio, let a, let b):
            SplitContainer(tabID: tabID, axis: axis, ratio: ratio, first: a, second: b, path: path)
        }
    }
}

private struct SplitContainer: View {
    let tabID: UUID
    let axis: SplitAxis
    let ratio: Double
    let first: SplitNode
    let second: SplitNode
    let path: [Bool]

    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore
    @State private var dragStartRatio: Double?
    private let thickness: CGFloat = 6

    var body: some View {
        GeometryReader { geo in
            let total = axis == .horizontal ? geo.size.width : geo.size.height
            let firstSize = Swift.max(0, total * ratio - thickness / 2)
            let secondSize = Swift.max(0, total - firstSize - thickness)
            let layout = axis == .horizontal ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                SplitTreeView(tabID: tabID, node: first, path: path + [false])
                    .frame(width: axis == .horizontal ? firstSize : nil, height: axis == .vertical ? firstSize : nil)
                    .clipped()
                handle(total: total)
                SplitTreeView(tabID: tabID, node: second, path: path + [true])
                    .frame(width: axis == .horizontal ? secondSize : nil, height: axis == .vertical ? secondSize : nil)
                    .clipped()
            }
        }
    }

    private func handle(total: CGFloat) -> some View {
        let p = themes.palette
        return Rectangle().fill(p.border)
            .frame(width: axis == .horizontal ? thickness : nil, height: axis == .vertical ? thickness : nil)
            .overlay(Rectangle().fill(Color.clear).contentShape(Rectangle()).frame(width: axis == .horizontal ? 12 : nil, height: axis == .vertical ? 12 : nil))
            .onHover { inside in
                if inside { (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { v in
                        let start = dragStartRatio ?? ratio
                        dragStartRatio = start
                        let delta = axis == .horizontal ? v.translation.width : v.translation.height
                        guard total > 0 else { return }
                        workspace.setRatio(tab: tabID, path: path, ratio: start + Double(delta / total), persist: false)
                    }
                    .onEnded { _ in
                        dragStartRatio = nil
                        workspace.setRatio(tab: tabID, path: path, ratio: ratio, persist: true)
                    }
            )
    }
}

// MARK: - Панель

private struct PaneView: View {
    let tabID: UUID
    let paneID: UUID

    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        if let pane = workspace.pane(paneID, tab: tabID), let tab = workspace.tab(tabID) {
            PaneContent(pane: pane, tab: tab, multi: tab.layout.count > 1)
        } else {
            EmptyStateView(systemImage: "terminal", title: L10n.t("terminal.pane.unavailable"), message: "")
        }
    }
}

private struct PaneContent: View {
    @ObservedObject var pane: TerminalPane
    let tab: TerminalTabState
    let multi: Bool

    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        let focused = tab.focusedPane == pane.id
        ZStack(alignment: .top) {
            TerminalHostView(pane: pane, focused: focused)
            if pane.findVisible { findBar.padding(8) }
        }
        .overlay(alignment: .bottom) { statusBanner }
        .overlay(alignment: .topTrailing) { badge }
        .overlay(Rectangle().stroke(multi && focused ? p.accent : Color.clear, lineWidth: 2).allowsHitTesting(false))
    }

    @ViewBuilder private var badge: some View {
        switch pane.state {
        case .waiting, .starting, .reconnecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(badgeText).font(.caption)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(p.card.opacity(0.92)).clipShape(Capsule()).padding(8)
            .foregroundColor(p.text)
        default:
            EmptyView()
        }
    }

    private var badgeText: String {
        switch pane.state {
        case .reconnecting(let n): return L10n.t("terminal.badge.reconnecting", n, ReconnectPolicy.maxAttempts)
        case .waiting: return L10n.t("terminal.badge.waiting")
        default: return L10n.t("terminal.badge.starting")
        }
    }

    @ViewBuilder private var statusBanner: some View {
        if case .ended(let reason) = pane.state {
            HStack(spacing: 10) {
                Image(systemName: "bolt.horizontal.circle").foregroundColor(p.warning)
                Text(reason).font(.callout).lineLimit(2)
                Spacer()
                Button(L10n.t("terminal.reconnect")) { pane.reconnect() }.buttonStyle(.clickingProminent)
                Button(L10n.t("terminal.pane.close")) { workspace.closePane(tab: tab.id, pane: pane.id) }
            }
            .padding(10)
            .background(p.card)
            .overlay(Rectangle().fill(p.border).frame(height: 1), alignment: .top)
            .foregroundColor(p.text)
        }
    }

    private var findBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
            TextField(L10n.t("terminal.find.placeholder"), text: $pane.findText, onCommit: { pane.find(next: true) })
                .textFieldStyle(.plain).frame(width: 190)
                .onChange(of: pane.findText) { _ in pane.find(next: true) }
            if let m = pane.matches { Text(verbatim: "\(m.index)/\(m.total)").font(.caption.monospacedDigit()).foregroundColor(p.textSecondary) }
            Button { pane.find(next: false) } label: { Image(systemName: "chevron.up") }.buttonStyle(.clickingPlain).textSelection(.disabled)
            Button { pane.find(next: true) } label: { Image(systemName: "chevron.down") }.buttonStyle(.clickingPlain).textSelection(.disabled)
            Button { pane.findVisible = false; pane.clearFind() } label: { Image(systemName: "xmark") }.buttonStyle(.clickingPlain).textSelection(.disabled)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(p.card)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(p.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .foregroundColor(p.text)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// MARK: - Настройки

private struct TerminalSettings: View {
    @EnvironmentObject private var workspace: TerminalWorkspace
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.t("terminal.settings")).font(.headline)
            HStack {
                Text(L10n.t("terminal.settings.font")).frame(width: 130, alignment: .leading)
                Picker("", selection: Binding(get: { workspace.prefs.fontName }, set: { workspace.prefs.fontName = $0 })) {
                    Text(L10n.t("terminal.settings.font.system")).tag(TerminalPrefs.systemFont)
                    ForEach(TerminalFonts.available, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().frame(width: 190)
            }
            HStack {
                Text(L10n.t("terminal.settings.size")).frame(width: 130, alignment: .leading)
                Stepper(value: Binding(get: { workspace.prefs.fontSize }, set: { workspace.prefs.fontSize = $0 }),
                        in: TerminalPrefs.fontSizes, step: 1) {
                    Text(verbatim: "\(Int(workspace.prefs.fontSize))")
                }
            }
            HStack {
                Text(L10n.t("terminal.settings.scrollback")).frame(width: 130, alignment: .leading)
                Picker("", selection: Binding(get: { workspace.prefs.scrollback }, set: { workspace.prefs.scrollback = $0 })) {
                    ForEach(TerminalPrefs.scrollbackChoices, id: \.self) { Text(verbatim: "\($0)").tag($0) }
                }
                .labelsHidden().frame(width: 120)
            }
            Toggle(L10n.t("terminal.settings.meta"), isOn: Binding(get: { workspace.prefs.optionAsMeta }, set: { workspace.prefs.optionAsMeta = $0 }))
            Toggle(L10n.t("terminal.settings.reconnect"), isOn: Binding(get: { workspace.prefs.autoReconnect }, set: { workspace.prefs.autoReconnect = $0 }))
            Text(L10n.t("terminal.settings.hint")).font(.caption).foregroundColor(p.textSecondary)
        }
        .padding(16).frame(width: 380).background(p.card).foregroundColor(p.text)
    }
}
