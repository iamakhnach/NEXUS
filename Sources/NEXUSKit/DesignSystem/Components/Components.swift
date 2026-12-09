import SwiftUI
import AppKit

/// Карточка с цветами текущей темы.
public struct CardView<Content: View>: View {
    @EnvironmentObject private var themes: ThemeStore
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        let p = themes.palette
        content
            .padding(14)
            .background(p.card)
            // Карточку отделяет от фона цвет; контур только слегка намечает край.
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.border.opacity(0.7), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

public struct StatusDot: View {
    public let color: Color
    public init(color: Color) { self.color = color }
    public var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
}

/// Пункт меню по правому щелчку, кладущий строку в буфер обмена.
/// Нужен там, где текст не выделяется: в строках списков с выбором и на кликабельных карточках.
struct CopyMenuItem: View {
    let title: String
    let value: String

    var body: some View {
        Button(title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
        .disabled(value.isEmpty)
    }
}

/// Пустое состояние раздела.
public struct EmptyStateView: View {
    @EnvironmentObject private var themes: ThemeStore
    let systemImage: String
    let title: String
    let message: String
    let expand: Bool

    public init(systemImage: String, title: String, message: String, expand: Bool = true) {
        self.systemImage = systemImage; self.title = title; self.message = message; self.expand = expand
    }

    public var body: some View {
        let p = themes.palette
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 38, weight: .light))
                .foregroundColor(p.textSecondary)
            Text(title).font(.title3.weight(.semibold)).foregroundColor(p.text)
            Text(message)
                .font(.callout)
                .foregroundColor(p.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: expand ? .infinity : nil)
    }
}

/// Нужен, чтобы настроить окно: прозрачный заголовок, перетаскивание за фон,
/// автосохранение размера и положения.
struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.setFrameAutosaveName("NEXUSMainWindow")
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
