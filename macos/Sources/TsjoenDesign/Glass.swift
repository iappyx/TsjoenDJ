import SwiftUI

extension EnvironmentValues {
    /// Replaces glass with solid panels. On with Reduce Transparency, and in screenshots, where
    /// the blur of the window server is missing.
    @Entry public var solidPanels = false
}

private struct Panel<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    @Environment(\.solidPanels) private var solid
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if solid || reduceTransparency {
            content
                .background {
                    shape.fill(Color(white: 0.15))
                    if let tint { shape.fill(tint) }
                }
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.30), .white.opacity(0.10)], startPoint: .top, endPoint: .bottom)))
        } else {
            content.glassEffect(.regular.tint(tint).interactive(interactive), in: shape)
        }
    }
}

extension View {
    /// Liquid Glass for things that float above the content.
    public func panel(_ shape: some InsettableShape = .capsule, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(Panel(shape: shape, tint: tint, interactive: interactive))
    }
}

/// A capsule button on glass.
public struct PanelButtonStyle: ButtonStyle {
    let tint: Color?
    @Environment(\.isEnabled) private var isEnabled
    public init(tint: Color? = nil) { self.tint = tint }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(tint == nil ? Ink.text : Color.black.opacity(0.85))
            .padding(.horizontal, 13)
            .frame(height: 32)
            .contentShape(.capsule)
            .panel(tint: tint, interactive: true)
            .opacity(isEnabled ? configuration.isPressed ? 0.75 : 1 : 0.4)
    }
}
