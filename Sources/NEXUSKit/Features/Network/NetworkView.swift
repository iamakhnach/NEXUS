import SwiftUI

struct NetworkRoute: View {
    var body: some View {
        AdminRoute(section: .network) { _, bundle in NetworkScreen(store: bundle.network) }
    }
}

struct NetworkScreen: View {
    @ObservedObject var store: NetworkStore
    @EnvironmentObject private var themes: ThemeStore
    private var p: Palette { themes.palette }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Rectangle().fill(p.border).frame(height: 1)
            if store.unsupported {
                EmptyStateView(systemImage: "network", title: L10n.t("net.unsupported.title"), message: store.error ?? "")
            } else if let s = store.snapshot {
                VSplitView {
                    interfaces(s).frame(minHeight: 150, idealHeight: 210)
                    connections(s).frame(minHeight: 200)
                }
            } else {
                VStack { if let e = store.error { Text(e).foregroundColor(p.error) } else { ProgressView(L10n.t("net.loading")) } }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(p.background)
        .onAppear { store.start() }
        .onDisappear { store.stop() }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(L10n.t("section.network")).font(.title3.weight(.bold))
            Spacer()
            Label(L10n.t("net.readonly"), systemImage: "eye").font(.caption).foregroundColor(p.textSecondary).help(L10n.t("net.readonly.help"))
            Picker(L10n.t("proc.interval"), selection: $store.interval) {
                ForEach(NetworkStore.intervals, id: \.self) { Text(verbatim: "\(Int($0)) \(L10n.t("unit.sec"))").tag($0) }
            }.frame(width: 150)
            Toggle(isOn: $store.paused) { Image(systemName: store.paused ? "play.fill" : "pause.fill") }
                .toggleStyle(.button).buttonStyle(.clickingBorderless).textSelection(.disabled)
            Button { Task { await store.refreshOnce() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.clickingBorderless).textSelection(.disabled)
        }
        .padding(.horizontal, 12).padding(.vertical, 8).background(p.backgroundSecondary)
    }

    // MARK: Интерфейсы

    private func interfaces(_ s: NetworkSnapshot) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(s.interfaces) { i in InterfaceCard(iface: i, history: store.rateHistory[i.name] ?? [], p: p) }
            }.padding(14)
        }
    }

    // MARK: Соединения

    private func connections(_ s: NetworkSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $store.proto) { ForEach(ProtoFilter.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 170)
                Picker("", selection: $store.state) { ForEach(ConnectionStateFilter.allCases) { Text($0.title).tag($0) } }
                    .labelsHidden().frame(width: 170)
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundColor(p.textSecondary)
                    TextField(L10n.t("net.search"), text: $store.search).textFieldStyle(.plain).frame(width: 150)
                }
                .padding(.horizontal, 8).padding(.vertical, 4).background(p.card).clipShape(RoundedRectangle(cornerRadius: 6))
                Spacer()
                Text(L10n.t("net.count", store.visibleConnections.count, s.connections.count)).font(.caption).foregroundColor(p.textSecondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 6).background(p.backgroundSecondary)
            HStack(spacing: 0) {
                Text(L10n.t("net.col.proto")).frame(width: 64, alignment: .leading)
                Text(L10n.t("net.col.local")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("net.col.remote")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("net.col.state")).frame(width: 120, alignment: .leading)
                Text(L10n.t("net.col.process")).frame(width: 170, alignment: .leading)
            }
            .font(.caption.weight(.semibold)).foregroundColor(p.textSecondary).padding(.horizontal, 12).padding(.vertical, 4)
            Rectangle().fill(p.border).frame(height: 1)
            List {
                ForEach(store.visibleConnections) { c in
                    HStack(spacing: 0) {
                        Text(verbatim: c.proto.rawValue + (c.ipv6 ? "6" : "")).frame(width: 64, alignment: .leading)
                        Text(verbatim: endpoint(c.localAddress, c.localPort, c.ipv6)).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                        Text(verbatim: c.isListening && c.remotePort == 0 ? "—" : endpoint(c.remoteAddress, c.remotePort, c.ipv6))
                            .frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                        Text(verbatim: c.state).frame(width: 120, alignment: .leading).foregroundColor(stateColor(c.state))
                        Text(verbatim: c.process.map { "\($0) (\(c.pid ?? 0))" } ?? L10n.t("net.process.unknown"))
                            .frame(width: 170, alignment: .leading).foregroundColor(c.process == nil ? p.textSecondary : p.text).lineLimit(1)
                    }
                    .font(.system(size: 12).monospacedDigit())
                }
            }
            .listStyle(.plain)
            if !s.ownersAvailable {
                Text(L10n.t("net.owners.hint")).font(.caption).foregroundColor(p.textSecondary).padding(8)
            }
        }
    }

    private func endpoint(_ a: String, _ port: Int, _ v6: Bool) -> String { v6 ? "[\(a)]:\(port)" : "\(a):\(port)" }

    private func stateColor(_ s: String) -> Color {
        switch s {
        case "ESTABLISHED": return p.success
        case "LISTEN", "UNCONN": return p.accent
        case "TIME_WAIT", "CLOSE_WAIT", "FIN_WAIT1", "FIN_WAIT2", "LAST_ACK", "CLOSING": return p.warning
        default: return p.text
        }
    }
}

struct InterfaceCard: View {
    let iface: NetInterface
    let history: [Double]
    let p: Palette

    var body: some View {
        CardView {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Circle().fill(iface.isUp ? p.success : p.textSecondary).frame(width: 8, height: 8)
                    Text(verbatim: iface.name).font(.headline)
                    Text(verbatim: iface.state.uppercased()).font(.caption2).foregroundColor(p.textSecondary)
                    Spacer()
                    if let s = iface.speedMbps { Text(verbatim: s >= 1000 ? "\(s / 1000) Гбит/с" : "\(s) Мбит/с").font(.caption).foregroundColor(p.textSecondary) }
                }
                ForEach(iface.ipv4, id: \.self) { line(L10n.t("net.ipv4"), $0) }
                ForEach(iface.ipv6, id: \.self) { line(L10n.t("net.ipv6"), $0) }
                if let m = iface.mac { line(L10n.t("net.mac"), m) }
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 1) {
                        Label(Fmt.rate(iface.rxRate), systemImage: "arrow.down").font(.callout.monospacedDigit()).foregroundColor(p.success)
                        Text(verbatim: L10n.t("net.total", Fmt.bytes(iface.rxBytes))).font(.caption2).foregroundColor(p.textSecondary)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Label(Fmt.rate(iface.txRate), systemImage: "arrow.up").font(.callout.monospacedDigit()).foregroundColor(p.accent)
                        Text(verbatim: L10n.t("net.total", Fmt.bytes(iface.txBytes))).font(.caption2).foregroundColor(p.textSecondary)
                    }
                }
                if iface.rxErrors + iface.txErrors > 0 {
                    Text(L10n.t("net.errors", Int(iface.rxErrors), Int(iface.txErrors))).font(.caption2).foregroundColor(p.warning)
                }
                Sparkline(values: history, color: p.accent).frame(height: 28)
            }
        }
    }

    private func line(_ k: String, _ v: String) -> some View {
        HStack(spacing: 6) {
            Text(k).font(.caption).foregroundColor(p.textSecondary).frame(width: 36, alignment: .leading)
            Text(verbatim: v).font(.system(size: 12).monospaced()).textSelection(.enabled).lineLimit(1)
        }
    }
}

/// Простая линия по последним значениям (суммарная скорость интерфейса).
struct Sparkline: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let mx = max(values.max() ?? 0, 1)
            Path { path in
                guard values.count > 1 else { return }
                for (i, v) in values.enumerated() {
                    let x = geo.size.width * CGFloat(i) / CGFloat(max(values.count - 1, 1))
                    let y = geo.size.height * (1 - CGFloat(v / mx))
                    if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
        }
    }
}
