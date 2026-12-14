import AppKit
import Observation
import SwiftUI

/// How the room looks. Every theme is dark: a DJ booth is, and the deck colours depend on it.
public enum Theme: String, CaseIterable, Identifiable, Sendable {
    /// Deep blue-black, the default.
    case dark = "Dark"
    /// Pure black, with the quietest cards, for a dark room.
    case midnight = "Midnight"
    /// Brighter text and sharper edges, to read in sunlight or a bright room.
    case daylight = "Daylight"
    public var id: String { rawValue }

    /// The theme in use. Set it on the main thread, never while a view is being built. Views that
    /// read a colour of `Ink` are drawn again when it changes, without losing their state.
    public static var current: Theme {
        get { ThemeStore.shared.theme }
        set { if ThemeStore.shared.theme != newValue { ThemeStore.shared.theme = newValue } }
    }
}

/// Holds the theme so that SwiftUI sees who reads it.
@Observable
public final class ThemeStore: @unchecked Sendable {
    // Unchecked: written on the main thread only; observation does its own locking.
    public static let shared = ThemeStore()
    public var theme = Theme.dark
}

/// All colours, sizes and motion of Tsjoen DJ. Views never use raw values.
public enum Ink {
    private static var theme: Theme { Theme.current }
    /// The dark room behind everything.
    public static var room: Color { theme == .midnight ? rgb(0x000000) : theme == .daylight ? rgb(0x0B0D12) : rgb(0x07080B) }
    /// Cards that hold controls.
    public static var card: Color { Color.white.opacity(theme == .midnight ? 0.035 : theme == .daylight ? 0.085 : 0.045) }
    public static var cardEdge: Color { Color.white.opacity(theme == .midnight ? 0.07 : theme == .daylight ? 0.3 : 0.08) }
    /// Wells that controls sit in.
    public static var well: Color { Color.black.opacity(theme == .daylight ? 0.55 : 0.38) }
    public static var text: Color { Color.white.opacity(theme == .daylight ? 1 : 0.95) }
    public static var dim: Color { Color.white.opacity(theme == .daylight ? 0.82 : 0.62) }
    public static var faint: Color { Color.white.opacity(theme == .daylight ? 0.68 : 0.48) }
    public static var hairline: Color { Color.white.opacity(theme == .daylight ? 0.16 : 0.07) }
    public static let record = rgb(0xFF4D4D)
    public static let warning = rgb(0xFFC24D)

    public static func rgb(_ hex: UInt32) -> Color {
        Color(
            .displayP3, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

/// The colours of one deck. A is warm like embers, B is cool like moonlight; the pair stays
/// distinct with every common kind of colour blindness.
public struct DeckInk: Sendable {
    public let letter: String
    public let accent, low, mid, high: Color

    public init(letter: String, accent: Color, low: Color, mid: Color, high: Color) {
        (self.letter, self.accent, self.low, self.mid, self.high) = (letter, accent, low, mid, high)
    }

    /// The colours of the four decks as the DJ chose them. Views that read them are drawn again
    /// when they change.
    public static var decks: [DeckInk] { DeckColors.shared.inks }
}

/// Colours of keys: one hue per place on the wheel, so neighbours look alike; major keys lighter.
public enum KeyInk {
    /// `code` as on the wheel, such as "8A"; grey when it is not a key.
    public static func color(_ code: String?) -> Color {
        guard let code, let number = Int(code.dropLast()), (1...12).contains(number) else { return Color.white.opacity(0.5) }
        let major = code.hasSuffix("B")
        return Color(hue: Double(number - 1) / 12, saturation: major ? 0.38 : 0.55, brightness: major ? 1 : 0.92)
    }
}

/// Colours of how well two tracks follow each other.
public enum FitInk {
    public static let good = CueInk.colors[3]
    public static let fair = Ink.warning
    public static let clash = Ink.record
    /// The lines of tempo and energy along a route or a set.
    public static let tempo = CueInk.colors[5]
    public static let energy = CueInk.colors[7]
}

public enum CueInk {
    public static let colors: [Color] = [0xFF5C7A, 0xFFB03A, 0xF5E663, 0x58D68D, 0x3FD0D6, 0x6C9BFF, 0xB388FF, 0xFF8AD8].map(Ink.rgb)
}

public enum Type {
    /// BPM and other figures to read from two metres away.
    public static let figure = Font.system(size: 38, weight: .semibold, design: .rounded).monospacedDigit()
    public static let title = Font.system(size: 18, weight: .semibold)
    public static let body = Font.system(size: 13)
    public static let bodyStrong = Font.system(size: 13, weight: .semibold)
    public static let number = Font.system(size: 13, weight: .medium, design: .rounded).monospacedDigit()
    public static let label = Font.system(size: 10, weight: .semibold)
}

public enum Space {
    public static let small: CGFloat = 6
    public static let medium: CGFloat = 12
    public static let large: CGFloat = 18
    public static let corner: CGFloat = 18
    public static let control: CGFloat = 10
}

public enum Motion {
    /// Buttons and pads.
    public static let press = Animation.spring(duration: 0.14, bounce: 0.1)
    /// Panels and lists.
    public static let move = Animation.spring(duration: 0.34, bounce: 0.16)
}

/// A card that holds a group of controls.
public struct Card<Content: View>: View {
    let tint: Color?
    let content: Content

    public init(tint: Color? = nil, @ViewBuilder content: () -> Content) {
        self.tint = tint
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Space.corner, style: .continuous)
        content
            .background {
                shape.fill(Ink.card)
                if let tint {
                    shape.fill(LinearGradient(colors: [tint.opacity(0.10), .clear], startPoint: .top, endPoint: .center))
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [Ink.cardEdge, Ink.cardEdge.opacity(0.35)], startPoint: .top, endPoint: .bottom))
            }
            .clipShape(shape)
    }
}

/// A key on the keyboard, shown next to what it does.
public struct KeyHint: View {
    let key: String
    public init(_ key: String) { self.key = key }
    public var body: some View {
        Text(key)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(Ink.dim)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 17)
            .background(Color.white.opacity(0.09), in: .rect(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}
