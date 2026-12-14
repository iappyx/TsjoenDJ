import AppKit
import SwiftUI

/// Help bubbles: a short explanation that shows under a control while the pointer rests on it.
///
/// macOS shows no tooltips in the title bar of a window without one, nor over controls that take
/// the mouse themselves (knobs, faders, pads), so the app draws its own. One layer above the whole
/// window draws them, so a bubble is never cut off by a panel or covered by the next control.
@MainActor @Observable
public final class HintCenter {
    public init() {
        // A click, a scroll or a key puts the bubble away, as tooltips do, so it never covers
        // what you are doing. It comes back when the pointer rests on a control again.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.putAway() }
            return event
        }
    }

    @ObservationIgnored private var monitor: Any?
    fileprivate(set) var text: String?
    /// The control, in the coordinates of the layer.
    fileprivate(set) var anchor: CGRect = .zero
    @ObservationIgnored fileprivate var owner: UUID?

    fileprivate func show(_ text: String, at anchor: CGRect, for owner: UUID) {
        (self.text, self.anchor, self.owner) = (text, anchor, owner)
    }

    /// Shows a bubble at a place, for pictures of the app taken without a pointer.
    public func preview(_ text: String, at anchor: CGRect) { show(text, at: anchor, for: UUID()) }

    private func putAway() {
        if text != nil { (text, owner) = (nil, nil) }
    }

    fileprivate func hide(for owner: UUID) {
        guard self.owner == owner else { return }
        (text, self.owner) = (nil, nil)
    }
}

extension EnvironmentValues {
    @Entry public var hintCenter: HintCenter?
}

/// The coordinate space bubbles are placed in.
private let space = "hints"

private struct HintLayer: View {
    let center: HintCenter
    @State private var size = CGSize.zero

    var body: some View {
        GeometryReader { g in
            if let text = center.text {
                let a = center.anchor
                // Under the control, inside the window; above it when there is no room below.
                let x = min(max(a.midX - size.width / 2, 8), max(g.size.width - size.width - 8, 8))
                let below = a.maxY + 6
                let y = below + size.height > g.size.height - 8 ? a.minY - size.height - 6 : below
                Bubble(text: text)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
                    .offset(x: x, y: y)
                    .transition(.opacity)
                    .id(text)
            }
        }
        .allowsHitTesting(false)
        .animation(Motion.press, value: center.text)
    }
}

private struct Bubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Ink.text)
            // Short ones on one line, long ones wrapped at a readable width.
            .frame(width: min(270, CGFloat(text.count) * 6.4 + 4), alignment: .leading)
            .fixedSize(horizontal: true, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color(white: 0.12), in: .rect(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.15)))
            .shadow(color: .black.opacity(0.4), radius: 8, y: 3)
            .fixedSize()
    }
}

private struct Hint: ViewModifier {
    let text: String?
    @Environment(\.hintCenter) private var center
    @State private var id = UUID()
    @State private var frame = CGRect.zero
    @State private var hovering = false
    @State private var shown = false
    @State private var waiting: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(space)) } action: { frame = $0 }
            .onHover { inside in
                hovering = inside
                waiting?.cancel()
                guard inside, text != nil else { return hide() }
                waiting = Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    if !Task.isCancelled, hovering { show() }
                }
            }
            // A text that changes while shown, such as "on" becoming "off", follows.
            .onChange(of: text) { if shown { if text == nil { hide() } else { show() } } }
            .onDisappear { hide() }
            .modifier(OptionalHint(text: text, native: center == nil))
    }

    private func show() {
        guard let text, let center else { return }
        shown = true
        center.show(text, at: frame, for: id)
    }

    private func hide() {
        shown = false
        center?.hide(for: id)
    }
}

/// For assistive technologies, the same words; where the app draws no bubbles, the system's tooltip.
private struct OptionalHint: ViewModifier {
    let text: String?
    let native: Bool
    func body(content: Content) -> some View {
        if let text {
            if native { content.help(text).accessibilityHint(text) } else { content.accessibilityHint(text) }
        } else {
            content
        }
    }
}

extension View {
    /// An explanation that shows under the control while the pointer rests on it, in plain words.
    /// `nil` shows nothing. Needs `hintLayer()` on the window's root view.
    public func hint(_ text: String?) -> some View { modifier(Hint(text: text)) }

    /// For the inside of a popover or a sheet, windows of their own: the bubbles of the main window
    /// would land in the wrong place, so the system's tooltips explain the controls there.
    public func systemHints() -> some View { environment(\.hintCenter, nil) }

    /// Draws the help bubbles of every control inside, above everything else.
    public func hintLayer(_ center: HintCenter) -> some View {
        self
            .environment(\.hintCenter, center)
            .coordinateSpace(.named(space))
            .overlay(alignment: .topLeading) { HintLayer(center: center) }
    }
}
