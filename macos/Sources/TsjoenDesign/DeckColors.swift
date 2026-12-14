import AppKit
import SwiftUI

/// A colour a deck can have: the accent of its controls and the three bands of its waveform
/// (bass, mids, highs), chosen to look good together.
public struct DeckColor: Identifiable, Hashable, Sendable, Codable {
    public let name: String
    public let accent, low, mid, high: UInt32
    public var id: String { name }

    /// The colours to choose from. The first four are the decks' own.
    public static let palette: [DeckColor] = [
        DeckColor(name: "Ember", accent: 0xFF8B4A, low: 0xF0501E, mid: 0xFFA245, high: 0xFFEBC8),
        DeckColor(name: "Moonlight", accent: 0x6EA8FF, low: 0x2F5BFF, mid: 0x58ACFF, high: 0xDDF1FF),
        DeckColor(name: "Gold", accent: 0xF2C94C, low: 0xC98A10, mid: 0xF5CE55, high: 0xFFF8DC),
        DeckColor(name: "Violet", accent: 0xB794FF, low: 0x7A3FF2, mid: 0xB48CFF, high: 0xF0E6FF),
        DeckColor(name: "Rose", accent: 0xFF7AA8, low: 0xE0306A, mid: 0xFF8DB4, high: 0xFFE6EF),
        DeckColor(name: "Coral", accent: 0xFF7466, low: 0xD93A2B, mid: 0xFF8A7A, high: 0xFFE5E1),
        DeckColor(name: "Amber", accent: 0xFFB13B, low: 0xD9780A, mid: 0xFFBF55, high: 0xFFF1D6),
        DeckColor(name: "Lime", accent: 0xB6E85A, low: 0x6FA515, mid: 0xBFEB64, high: 0xF3FCDD),
        DeckColor(name: "Jade", accent: 0x4FD8A0, low: 0x0FA36B, mid: 0x5BE0AA, high: 0xDDFBEF),
        DeckColor(name: "Aqua", accent: 0x4FD6E8, low: 0x0E97B5, mid: 0x5ADCEB, high: 0xDDF8FC),
        DeckColor(name: "Magenta", accent: 0xE879F9, low: 0xB42ED1, mid: 0xEC8BFA, high: 0xFBE8FE),
        DeckColor(name: "Silver", accent: 0xC9D3E0, low: 0x8494AB, mid: 0xD2DAE6, high: 0xF6F8FB),
    ]

    /// A colour of the DJ's own: the waveform bands are worked out from it, deeper for the bass
    /// and almost white for the highs.
    public static func custom(_ color: Color) -> DeckColor {
        let ns = NSColor(color).usingColorSpace(.displayP3) ?? .orange
        var (h, s, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        func hex(_ h: CGFloat, _ s: CGFloat, _ b: CGFloat) -> UInt32 {
            let c = NSColor(colorSpace: .displayP3, hue: h, saturation: min(max(s, 0), 1), brightness: min(max(b, 0), 1), alpha: 1)
            return UInt32((c.redComponent * 255).rounded()) << 16 | UInt32((c.greenComponent * 255).rounded()) << 8 | UInt32((c.blueComponent * 255).rounded())
        }
        // Dark picks are lifted until they look light enough to read on the dark room: deep blues
        // need more than yellows, so it goes by how light the colour looks, not by brightness alone.
        var (sat, bright) = (s, max(b, 0.55))
        for _ in 0..<40 where Self.lightness(h, sat, bright) < 0.3 {
            if bright < 1 { bright = min(bright + 0.05, 1) } else { sat = max(sat - 0.05, 0) }
        }
        return DeckColor(
            name: "Custom", accent: hex(h, sat, bright), low: hex(h, sat * 1.15 + 0.12, bright * 0.86),
            mid: hex(h, sat * 0.95, min(bright * 1.04, 1)), high: hex(h, sat * 0.14, 1))
    }

    /// How light a colour looks, 0 for black to 1 for white: relative luminance in sRGB.
    static func lightness(_ h: CGFloat, _ s: CGFloat, _ b: CGFloat) -> CGFloat {
        let c = NSColor(colorSpace: .displayP3, hue: h, saturation: s, brightness: b, alpha: 1).usingColorSpace(.sRGB) ?? .white
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    public var swiftUI: Color { Ink.rgb(accent) }
}

/// The colour of each deck, remembered between launches.
@Observable
public final class DeckColors: @unchecked Sendable {
    // Unchecked: changed on the main thread only, as `ThemeStore`.
    public static let shared = DeckColors()
    private static let key = "deckColors"
    private static let letters = ["A", "B", "C", "D"]

    /// Chosen colours of decks A to D.
    public private(set) var chosen: [DeckColor]

    init() {
        let saved = ControlMap.isOn ? nil : UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([DeckColor].self, from: $0) }
        chosen = saved?.count == 4 ? saved ?? [] : Array(DeckColor.palette.prefix(4))
    }

    public var inks: [DeckInk] {
        zip(Self.letters, chosen).map { letter, c in
            DeckInk(letter: letter, accent: Ink.rgb(c.accent), low: Ink.rgb(c.low), mid: Ink.rgb(c.mid), high: Ink.rgb(c.high))
        }
    }

    /// Gives deck `index` (0 is A) a colour.
    public func set(_ index: Int, _ color: DeckColor) {
        guard chosen.indices.contains(index), chosen[index] != color else { return }
        chosen[index] = color
        guard !ControlMap.isOn, let data = try? JSONEncoder().encode(chosen) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    /// Back to the colour the deck has out of the box.
    public func reset(_ index: Int) { set(index, DeckColor.palette[index]) }
}
