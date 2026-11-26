import SwiftUI
import AppKit

struct SidebarView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var servers: ServerStore

    var body: some View {
        let p = themes.palette
        let collapsed = app.sidebarCollapsed
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: collapsed ? 4 : 14) {
                    ForEach(NavGroup.allCases) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            if !collapsed {
                                Text(group.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(p.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.bottom, 2)
                            }
                            ForEach(group.sections) { SidebarItem(section: $0) }
                        }
                        if collapsed { Rectangle().fill(p.border).frame(height: 1).padding(.horizontal, 8) }
                    }
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 8)
            }

            Rectangle().fill(p.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 2) {
                if !collapsed {
                    SidebarConnectionIndicator()
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)
                }
                SidebarItem(section: .servers)
                SidebarItem(section: .settings)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { app.sidebarCollapsed.toggle() }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: collapsed ? "sidebar.right" : "sidebar.left").frame(width: 20)
                        if !collapsed { Text(L10n.t("sidebar.collapse")); Spacer() }
                    }
                    .foregroundColor(p.textSecondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(.plain)
                .help(collapsed ? L10n.t("sidebar.expand") : L10n.t("sidebar.collapse"))
            }
            .padding(8)
        }
        .frame(width: app.effectiveSidebarWidth)
        .background(p.backgroundSecondary)
    }
}

private struct SidebarItem: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    let section: AppSection

    var body: some View {
        let p = themes.palette
        let selected = app.selectedSection == section
        Button {
            app.selectedSection = section
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.systemImage)
                    .frame(width: 20)
                    .foregroundColor(selected ? p.accent : p.textSecondary)
                if !app.sidebarCollapsed {
                    Text(section.title).foregroundColor(p.text)
                    Spacer()
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? p.selection : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(section.title)
        .contextMenu {
            Button(section.title) { app.selectedSection = section }
            Divider()
            Button(app.sidebarCollapsed ? L10n.t("sidebar.expand") : L10n.t("sidebar.collapse")) {
                app.sidebarCollapsed.toggle()
            }
        }
    }
}

/// Тонкая полоса справа от панели: перетаскивание меняет ширину.
struct SidebarResizeHandle: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @State private var startWidth: Double?

    var body: some View {
        Rectangle()
            .fill(themes.palette.border)
            .frame(width: 1)
            .overlay(
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard !app.sidebarCollapsed else { return }
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                guard !app.sidebarCollapsed else { return }
                                if startWidth == nil { startWidth = app.sidebarWidth }
                                app.sidebarWidth = (startWidth ?? app.sidebarWidth) + value.translation.width
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            )
    }
}

private struct SidebarConnectionIndicator: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var themes: ThemeStore
    @EnvironmentObject private var manager: ConnectionManager

    var body: some View {
        if let conn = manager.connection(for: app.selectedServerID) {
            ConnectionSummary(connection: conn)
                .font(.caption).foregroundColor(themes.palette.textSecondary)
        } else {
            HStack(spacing: 5) {
                StatusDot(color: themes.palette.textSecondary)
                Text(L10n.t("sidebar.connection.none")).font(.caption)
                    .foregroundColor(themes.palette.textSecondary)
            }
        }
    }
}
