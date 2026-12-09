import AppKit
import SwiftUI

/// Стандартный вид кнопки, но с щелчком при срабатывании (мышью или клавишей).
public struct ClickingButtonStyle<Base: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    let base: Base

    public func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) {
            SoundPlayer.click()
            configuration.trigger()
        } label: { configuration.label }
        .buttonStyle(base)
    }
}

public extension PrimitiveButtonStyle where Self == ClickingButtonStyle<DefaultButtonStyle> {
    static var clicking: Self { .init(base: .automatic) }
}
public extension PrimitiveButtonStyle where Self == ClickingButtonStyle<PlainButtonStyle> {
    static var clickingPlain: Self { .init(base: .plain) }
}
public extension PrimitiveButtonStyle where Self == ClickingButtonStyle<BorderlessButtonStyle> {
    static var clickingBorderless: Self { .init(base: .borderless) }
}
public extension PrimitiveButtonStyle where Self == ClickingButtonStyle<BorderedButtonStyle> {
    static var clickingBordered: Self { .init(base: .bordered) }
}
public extension PrimitiveButtonStyle where Self == ClickingButtonStyle<BorderedProminentButtonStyle> {
    static var clickingProminent: Self { .init(base: .borderedProminent) }
}

public extension SoundPlayer {
    /// Переключатели-сегменты и рубильники — не кнопки SwiftUI: щелчок по ним ловится по событию мыши.
    static func watchSwitches() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            if let content = event.window?.contentView {
                let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
                var view = content.hitTest(point)
                while let v = view {
                    if let control = v as? NSControl, control is NSSegmentedControl || control is NSSwitch {
                        if control.isEnabled { click() }
                        break
                    }
                    view = v.superview
                }
            }
            return event
        }
    }
}
