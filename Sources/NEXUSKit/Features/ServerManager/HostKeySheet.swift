import SwiftUI

/// Диалог подтверждения ключа хоста. Без явного согласия подключение не выполняется.
struct HostKeySheet: View {
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore
    @State private var understood = false

    var body: some View {
        let p = themes.palette
        if let c = connection.challenge {
            let changed = c.kind == .changed
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: changed ? "exclamationmark.octagon.fill" : "key.fill")
                        .font(.title).foregroundColor(changed ? p.error : p.warning)
                    VStack(alignment: .leading) {
                        Text(changed ? L10n.t("hostkey.title.changed") : L10n.t("hostkey.title.unknown"))
                            .font(.title3.weight(.semibold))
                        Text(L10n.t("hostkey.server", "\(c.host):\(c.port)")).foregroundColor(p.textSecondary)
                    }
                }
                Text(changed ? L10n.t("hostkey.changed.message") : L10n.t("hostkey.unknown.message"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)

                keyList(changed ? L10n.t("hostkey.offered") : L10n.t("hostkey.offered"), c.scanned, p)
                if changed { keyList(L10n.t("hostkey.known"), c.known, p) }

                if changed {
                    Toggle(L10n.t("hostkey.understand"), isOn: $understood)
                }
                HStack {
                    Spacer()
                    Button(L10n.t("hostkey.reject")) { connection.rejectChallenge() }
                        .keyboardShortcut(.cancelAction)
                    Button(changed ? L10n.t("hostkey.replace") : L10n.t("hostkey.accept")) {
                        connection.acceptChallenge()
                    }
                    .disabled(changed && !understood)
                    .keyboardShortcut(changed ? nil : .defaultAction)
                }
            }
            .padding(20)
            .frame(width: 520)
            .background(p.background)
            .foregroundColor(p.text)
            .interactiveDismissDisabled()
        }
    }

    private func keyList(_ title: String, _ keys: [HostKeyInfo], _ p: Palette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundColor(p.textSecondary)
            CardView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(keys, id: \.self) { k in
                        HStack(alignment: .firstTextBaseline) {
                            Text(k.shortType).font(.caption.weight(.bold)).frame(width: 60, alignment: .leading)
                            Text(k.fingerprint).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Подробности соединения (по клику на статус).
struct ConnectionDetailsView: View {
    @ObservedObject var connection: ServerConnection
    @EnvironmentObject private var themes: ThemeStore

    var body: some View {
        let p = themes.palette
        let s = connection.profile
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                StatusDot(color: p.color(for: connection.state))
                Text(s.name).font(.headline)
            }
            row(L10n.t("details.state"), connection.state.title)
            row(L10n.t("details.host"), "\(s.host):\(s.port)")
            row(L10n.t("details.user"), s.username)
            row(L10n.t("details.auth"), s.authMethod.title)
            row(L10n.t("details.latency"), connection.latencyMs.map { "\($0) \(L10n.t("unit.ms"))" } ?? L10n.t("status.unavailable"))
            if let since = connection.connectedAt {
                row(L10n.t("details.since"), since.formatted(date: .omitted, time: .standard))
            }
            if let key = connection.trustedKeys.first(where: { $0.type == "ssh-ed25519" }) ?? connection.trustedKeys.first {
                row(L10n.t("details.fingerprint"), "\(key.shortType) \(key.fingerprint)", mono: true)
            }
            if let e = connection.lastError, connection.state != .connected {
                Text(e).font(.caption).foregroundColor(p.error).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            if connection.state == .connected {
                Button(L10n.t("servers.disconnect")) { connection.disconnect() }
            } else if connection.state.isBusy {
                Button(L10n.t("servers.cancel")) { connection.disconnect() }
            } else {
                Button(L10n.t("servers.connect")) { connection.connect() }
            }
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .background(p.card)
        .foregroundColor(p.text)
    }

    private func row(_ k: String, _ v: String, mono: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(k).foregroundColor(themes.palette.textSecondary).frame(width: 90, alignment: .leading)
            Text(v).font(mono ? .system(.caption, design: .monospaced) : .callout).textSelection(.enabled)
        }
    }
}
