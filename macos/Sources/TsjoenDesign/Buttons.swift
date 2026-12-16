import SwiftUI

/// A button that acts on press and reports the release, like hardware.
public struct PressButton<Label: View>: View {
    let name: String
    let press: () -> Void
    let release: () -> Void
    let label: (Bool) -> Label
    let hint: String?
    @State private var down = false

    /// `label` receives whether the button is held. `hint` explains it in a help bubble; without
    /// one the bubble shows `name`.
    public init(
        _ name: String, hint: String? = nil, press: @escaping () -> Void, release: @escaping () -> Void = {},
        @ViewBuilder label: @escaping (Bool) -> Label
    ) {
        self.name = name
        self.hint = hint
        self.press = press
        self.release = release
        self.label = label
    }

    public var body: some View {
        label(down)
            .scaleEffect(down ? 0.96 : 1)
            .animation(Motion.press, value: down)
            .overlay(
                Surface { event in
                    switch event {
                    case .down:
                        down = true
                        press()
                    case .up:
                        down = false
                        release()
                    default: break
                    }
                })
            .hint(hint ?? name)
            .placed(name)
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                press()
                release()
            }
    }
}

/// The body of a lit button: dark when off, glowing when on.
public struct LitShape: View {
    let on: Bool
    let held: Bool
    let tint: Color
    let corner: CGFloat

    public init(on: Bool, held: Bool, tint: Color, corner: CGFloat = Space.control) {
        self.on = on
        self.held = held
        self.tint = tint
        self.corner = corner
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let lit = on || held
        shape
            .fill(lit ? AnyShapeStyle(LinearGradient(colors: [tint, tint.opacity(0.78)], startPoint: .top, endPoint: .bottom)) : AnyShapeStyle(Color.white.opacity(0.07)))
            .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(lit ? 0.5 : 0.16), .white.opacity(lit ? 0.12 : 0.04)], startPoint: .top, endPoint: .bottom)))
            .shadow(color: tint.opacity(lit ? 0.5 : 0), radius: 10)
    }
}

/// A round or rectangular control with an icon or short text.
public struct LitButton: View {
    let name: String
    let icon: String?
    let text: String?
    let on: Bool
    let tint: Color
    let height: CGFloat
    let press: () -> Void
    let release: () -> Void
    let hint: String?

    public init(
        _ name: String, icon: String? = nil, text: String? = nil, on: Bool = false, tint: Color, height: CGFloat = 30,
        hint: String? = nil, press: @escaping () -> Void, release: @escaping () -> Void = {}
    ) {
        self.name = name
        self.hint = hint
        self.icon = icon
        self.text = text
        self.on = on
        self.tint = tint
        self.height = height
        self.press = press
        self.release = release
    }

    public var body: some View {
        PressButton(name, hint: hint, press: press, release: release) { held in
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: height * 0.40, weight: .semibold)) }
                if let text { Text(text).font(.system(size: 11, weight: .bold)).tracking(0.4).fixedSize() }
            }
            .foregroundStyle(on || held ? Color.black.opacity(0.85) : Ink.text)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(LitShape(on: on, held: held, tint: tint))
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A performance pad.
public struct Pad: View {
    let name: String
    let title: String
    let subtitle: String?
    let on: Bool
    let filled: Bool
    let tint: Color
    let dashed: Bool
    let press: () -> Void
    let release: () -> Void
    let hint: String?

    /// `filled` pads hold something; `on` pads are active right now; `dashed` ones hold something
    /// the app put there for now, such as a cue at a section.
    public init(
        _ name: String, title: String, subtitle: String? = nil, on: Bool = false, filled: Bool = true, dashed: Bool = false,
        tint: Color, hint: String? = nil, press: @escaping () -> Void, release: @escaping () -> Void = {}
    ) {
        self.dashed = dashed
        self.name = name
        self.hint = hint
        self.title = title
        self.subtitle = subtitle
        self.on = on
        self.filled = filled
        self.tint = tint
        self.press = press
        self.release = release
    }

    public var body: some View {
        PressButton(name, hint: hint, press: press, release: release) { held in
            let shape = RoundedRectangle(cornerRadius: Space.control, style: .continuous)
            let lit = on || held
            VStack(spacing: 0) {
                Text(title).font(.system(size: 13, weight: .bold, design: .rounded))
                if let subtitle { Text(subtitle).font(.system(size: 9.5, weight: .medium)).monospacedDigit().opacity(0.75) }
            }
            .foregroundStyle(lit ? Color.black.opacity(0.85) : filled || dashed ? Ink.text : Ink.faint)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if dashed && !filled {
                    shape.fill(tint.opacity(lit ? 0.8 : 0.07))
                    shape.strokeBorder(tint.opacity(lit ? 1 : 0.6), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                } else {
                    shape.fill(filled ? tint.opacity(lit ? 1 : 0.20) : Color.white.opacity(lit ? 0.5 : 0.045))
                    shape.strokeBorder(filled ? tint.opacity(lit ? 1 : 0.55) : Color.white.opacity(0.08))
                }
            }
            .shadow(color: tint.opacity(lit ? 0.55 : 0), radius: 9)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}
