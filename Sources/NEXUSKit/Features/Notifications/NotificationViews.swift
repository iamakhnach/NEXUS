import SwiftUI

/// Содержимое выпадающего окна колокольчика: журнал уведомлений.
struct NotificationsPopover: View {
    @ObservedObject var store: NotificationCenterStore
    let palette: Palette
    @EnvironmentObject private var app: AppState

    var body: some View {
        let p = palette
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.t("topbar.notifications")).font(.headline)
                Spacer()
                if store.settings.quiet.isActive(at: Date()) { Label(L10n.t("notif.quiet.on"), systemImage: "moon.fill").font(.caption).foregroundColor(p.warning) }
            }
            if store.log.isEmpty {
                Text(L10n.t("topbar.notifications.empty")).foregroundColor(p.textSecondary).padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(store.log.reversed()) { n in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: n.kind.systemImage).foregroundColor(color(n.kind, p)).frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(verbatim: n.title).font(.callout.weight(n.read ? .regular : .semibold)).lineLimit(2)
                                        if !n.read { Circle().fill(p.accent).frame(width: 6, height: 6) }
                                    }
                                    Text(verbatim: n.body).font(.caption).foregroundColor(p.textSecondary).lineLimit(3)
                                    Text(verbatim: Fmt.dateTime(n.date) + (n.silent ? " · " + L10n.t("notif.silent") : "")).font(.caption2).foregroundColor(p.textSecondary)
                                }
                            }.padding(.vertical, 6)
                            Divider()
                        }
                    }
                }.frame(maxHeight: 340)
            }
            HStack {
                Button(L10n.t("notif.markRead")) { store.markAllRead() }.disabled(store.unreadCount == 0)
                Button(L10n.t("notif.clear")) { store.clear() }.disabled(store.log.isEmpty)
                Spacer()
                Button(L10n.t("notif.settings")) { app.selectedSection = .settings }
            }.buttonStyle(.clickingBorderless).textSelection(.disabled).font(.caption)
        }
        .padding(14).frame(width: 380).background(p.card)
        .onDisappear { store.markAllRead() }
    }

    private func color(_ k: NotificationKind, _ p: Palette) -> Color {
        switch k {
        case .serverDisconnected, .scenarioError, .serviceFailed: return p.error
        case .cpuHigh, .ramHigh, .diskLow, .cpuTemp, .gpuTemp: return p.warning
        default: return p.accent
        }
    }
}

/// Вкладка настроек уведомлений.
struct NotificationSettingsView: View {
    @EnvironmentObject private var store: NotificationCenterStore
    @EnvironmentObject private var servers: ServerStore
    @EnvironmentObject private var themes: ThemeStore
    @State private var expanded: Set<NotificationKind> = []

    var body: some View {
        let p = themes.palette
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L10n.t("notif.system"), isOn: $store.settings.systemNotifications).onChange(of: store.settings.systemNotifications) { if $0 { store.requestAuthorization() } }
                HStack(spacing: 10) {
                    Toggle(L10n.t("notif.sound"), isOn: $store.settings.sound)
                    Menu(L10n.t("notif.sound.preview")) {
                        ForEach(AppSound.allCases, id: \.self) { s in
                            Button(L10n.t("notif.sound.\(s.rawValue)")) { SoundPlayer.play(s) }
                        }
                    }.fixedSize()
                }
                Toggle(L10n.t("notif.sound.clicks"), isOn: Binding(get: { store.settings.clicks != false }, set: { store.settings.clicks = $0 }))
                    .disabled(!store.settings.sound)
                Text(L10n.t("notif.quiet.title")).font(.headline).padding(.top, 6)
                Toggle(L10n.t("notif.quiet.manual"), isOn: $store.settings.quiet.manual)
                Toggle(L10n.t("notif.quiet.scheduled"), isOn: $store.settings.quiet.scheduled)
                if store.settings.quiet.scheduled {
                    HStack {
                        Text(L10n.t("notif.quiet.from"))
                        timePicker($store.settings.quiet.fromMinutes)
                        Text(L10n.t("notif.quiet.to"))
                        timePicker($store.settings.quiet.toMinutes)
                    }
                }
                Text(L10n.t("notif.quiet.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("notif.servers.title")).font(.headline)
                Toggle(L10n.t("notif.servers.all"), isOn: Binding(get: { store.settings.serverIDs == nil }, set: { store.settings.serverIDs = $0 ? nil : servers.servers.map(\.id) }))
                if let ids = store.settings.serverIDs {
                    ForEach(servers.servers) { s in
                        Toggle(isOn: Binding(get: { ids.contains(s.id) }, set: { on in
                            var cur = store.settings.serverIDs ?? []
                            if on { cur.append(s.id) } else { cur.removeAll { $0 == s.id } }
                            store.settings.serverIDs = cur
                        })) { Text(verbatim: s.name) }.padding(.leading, 18)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.t("notif.types.title")).font(.headline)
                ForEach(NotificationKind.allCases) { k in ruleRow(k, p) }
                Text(L10n.t("notif.dedupe.hint")).font(.caption).foregroundColor(p.textSecondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func timePicker(_ minutes: Binding<Int>) -> some View {
        HStack(spacing: 2) {
            Picker("", selection: Binding(get: { minutes.wrappedValue / 60 }, set: { minutes.wrappedValue = $0 * 60 + minutes.wrappedValue % 60 })) {
                ForEach(0..<24, id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) }
            }.labelsHidden().frame(width: 64)
            Text(verbatim: ":")
            Picker("", selection: Binding(get: { minutes.wrappedValue % 60 }, set: { minutes.wrappedValue = minutes.wrappedValue / 60 * 60 + $0 })) {
                ForEach([0, 15, 30, 45], id: \.self) { Text(verbatim: String(format: "%02d", $0)).tag($0) }
            }.labelsHidden().frame(width: 64)
        }
    }

    private func ruleRow(_ k: NotificationKind, _ p: Palette) -> some View {
        let rule = store.settings.rule(k)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle(isOn: Binding(get: { rule.enabled }, set: { var r = rule; r.enabled = $0; store.settings.setRule(k, r) })) {
                    Label(k.title, systemImage: k.systemImage)
                }
                // Пороги спрятаны: в строке виден только сам порог, остальное открывается по нажатию.
                if k.hasThreshold && rule.enabled {
                    Button { if expanded.contains(k) { expanded.remove(k) } else { expanded.insert(k) } } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: L10n.t("notif.threshold", Int(rule.threshold), k.thresholdUnit)).font(.caption)
                            Image(systemName: expanded.contains(k) ? "chevron.down" : "chevron.right").font(.caption2)
                        }.foregroundColor(p.textSecondary).contentShape(Rectangle())
                    }.buttonStyle(.clickingPlain).textSelection(.disabled)
                }
            }
            if k.hasThreshold && rule.enabled && expanded.contains(k) {
                HStack(spacing: 12) {
                    Stepper(value: Binding(get: { rule.threshold }, set: { var r = rule; r.threshold = $0; store.settings.setRule(k, r) }), in: 1...(k == .cpuTemp || k == .gpuTemp ? 120 : 99), step: 1) {
                        Text(verbatim: L10n.t("notif.threshold", Int(rule.threshold), k.thresholdUnit)).font(.caption)
                    }
                    if k.isSustained && k != .diskLow {
                        Stepper(value: Binding(get: { rule.durationSeconds }, set: { var r = rule; r.durationSeconds = $0; store.settings.setRule(k, r) }), in: 0...3600, step: 30) {
                            Text(L10n.t("notif.duration", Int(rule.durationSeconds))).font(.caption)
                        }
                    }
                    Stepper(value: Binding(get: { rule.renotifyMinutes }, set: { var r = rule; r.renotifyMinutes = $0; store.settings.setRule(k, r) }), in: 0...1440, step: 10) {
                        Text(rule.renotifyMinutes == 0 ? L10n.t("notif.renotify.never") : L10n.t("notif.renotify", Int(rule.renotifyMinutes))).font(.caption)
                    }
                }.padding(.leading, 22)
            }
        }
    }
}
