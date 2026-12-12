import Foundation

/// One message from a controller, in MIDI 1.0 terms.
struct MIDIMessage: Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case note, control, pitchBend }
    /// Display name of the controller.
    var device: String
    /// 0 to 15.
    var channel: UInt8
    var kind: Kind
    /// Note or controller number; 0 for pitch bend.
    var number: UInt8
    /// 0 to 127, or 0 to 16383 for pitch bend.
    var value: UInt16
    /// A note-on with velocity 0 counts as released.
    var pressed: Bool { value > 0 }
}

/// A physical control: a button, fader, knob or wheel.
struct Control: Hashable, Codable, Sendable {
    var channel: UInt8
    var kind: MIDIMessage.Kind
    var number: UInt8

    init(channel: UInt8, kind: MIDIMessage.Kind, number: UInt8) {
        (self.channel, self.kind, self.number) = (channel, kind, number)
    }

    init(_ m: MIDIMessage) { self.init(channel: m.channel, kind: m.kind, number: m.number) }

    /// "Note 36, channel 1", the way a manual writes it.
    var name: String {
        switch kind {
        case .note: "Button \(number), channel \(channel + 1)"
        case .control: "Control \(number), channel \(channel + 1)"
        case .pitchBend: "Pitch bend, channel \(channel + 1)"
        }
    }
}

/// Something a control can do in Tsjoen DJ.
struct Function: Hashable, Codable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        // Per deck.
        case play, cue, sync, loop, loopHalf, loopDouble, hotCue, jumpBack, jumpForward, nudgeBack, nudgeForward
        case jog, jogTouch, tempo, fader, trim, low, mid, high, filter, headphoneCue, keylock, voice, music, slip, load
        // The mixer and the rest.
        case crossfader, master, headphones, cueMix, browse, browsePress, mix, automix, record, effect, effectAmount, samplerPad
    }
    var kind: Kind
    /// Deck 0 to 3, for deck functions.
    var deck: Int?
    /// Hot cue or sampler pad from 0; effect slot (unit × 3 + slot).
    var index: Int?

    var id: String { "\(kind.rawValue)-\(deck ?? -1)-\(index ?? -1)" }

    static func deck(_ kind: Kind, _ deck: Int, _ index: Int? = nil) -> Self { Self(kind: kind, deck: deck, index: index) }
    static func global(_ kind: Kind, _ index: Int? = nil) -> Self { Self(kind: kind, deck: nil, index: index) }

    enum Style { case button, momentary, absolute, relative }

    /// Whether the deck and index point at something that exists. Saved maps can be edited by
    /// hand, so they are checked when read.
    var isValid: Bool {
        let perDeck = Kind.allCases.firstIndex(of: kind).map { $0 <= Kind.allCases.firstIndex(of: .load) ?? 0 } ?? false
        if perDeck { guard let deck, (0..<4).contains(deck) else { return false } }
        switch kind {
        case .hotCue: return (0..<8).contains(index ?? 0)
        case .samplerPad: return (0..<16).contains(index ?? 0)
        case .effect, .effectAmount: return (0..<6).contains(index ?? 0)
        default: return true
        }
    }

    /// The name without the deck, for lists that are already grouped by deck.
    var shortName: String {
        guard let deck else { return name }
        let letter = ["A", "B", "C", "D"][(deck % 4 + 4) % 4]
        if kind == .load { return "Load a track" }
        return name.hasPrefix("\(letter) ") ? String(name.dropFirst(2)) : name
    }

    /// How the control behaves.
    var style: Style {
        switch kind {
        case .cue, .nudgeBack, .nudgeForward, .jogTouch, .samplerPad: .momentary
        case .tempo, .fader, .trim, .low, .mid, .high, .filter, .crossfader, .master, .headphones, .cueMix, .effectAmount: .absolute
        case .jog, .browse: .relative
        default: .button
        }
    }

    var name: String {
        let deck = deck.map { "\(["A", "B", "C", "D"][($0 % 4 + 4) % 4]) " } ?? ""
        let n = (index ?? 0) + 1
        return switch kind {
        case .play: "\(deck)Play"
        case .cue: "\(deck)Cue"
        case .sync: "\(deck)Sync"
        case .loop: "\(deck)Loop"
        case .loopHalf: "\(deck)Loop half"
        case .loopDouble: "\(deck)Loop double"
        case .hotCue: "\(deck)Hot cue \(n)"
        case .jumpBack: "\(deck)Jump back"
        case .jumpForward: "\(deck)Jump forward"
        case .nudgeBack: "\(deck)Nudge back"
        case .nudgeForward: "\(deck)Nudge forward"
        case .jog: "\(deck)Jog wheel, turning"
        case .jogTouch: "\(deck)Jog wheel, touching the top"
        case .tempo: "\(deck)Tempo fader"
        case .fader: "\(deck)Volume fader"
        case .trim: "\(deck)Gain"
        case .low: "\(deck)Low"
        case .mid: "\(deck)Mid"
        case .high: "\(deck)High"
        case .filter: "\(deck)Filter"
        case .headphoneCue: "\(deck)Headphone cue"
        case .keylock: "\(deck)Keylock"
        case .voice: "\(deck)Voice"
        case .music: "\(deck)Music"
        case .slip: "\(deck)Slip"
        case .load: "Load on \(deck)".trimmingCharacters(in: .whitespaces)
        case .crossfader: "Crossfader"
        case .master: "Master volume"
        case .headphones: "Headphone volume"
        case .cueMix: "Headphones: cue and mix"
        case .browse: "Browse the library"
        case .browsePress: "Load on a free deck"
        case .mix: "Mix button"
        case .automix: "Automix"
        case .record: "Record"
        case .effect: "Effect \(n % 3 == 0 ? 3 : n % 3) of unit \((index ?? 0) / 3 + 1), on and off"
        case .effectAmount: "Effect \(n % 3 == 0 ? 3 : n % 3) of unit \((index ?? 0) / 3 + 1), mix"
        case .samplerPad: "Sampler pad \(n)"
        }
    }
}

/// How a turning control reports a turn.
enum Turning: String, Codable, Sendable {
    /// 1, 2, 3 for clockwise and 127, 126 for counterclockwise.
    case twosComplement
    /// 65, 66 for clockwise and 63, 62 for counterclockwise.
    case centered
}

/// A control that does a function.
struct ControlLink: Codable, Hashable, Sendable {
    var control: Control
    var function: Function
    /// Turns faders and knobs the other way round.
    var reversed = false
    var turning: Turning?
}

/// All links of one controller, saved by its name.
struct ControllerMap: Codable, Equatable, Sendable {
    var device: String
    var bindings: [ControlLink] = []
    /// Source samples per tick of a jog wheel, as a share of a second of audio.
    var jogSpeed: Double = 0.012

    func binding(for control: Control) -> ControlLink? { bindings.first { $0.control == control } }

    init(device: String, bindings: [ControlLink] = [], jogSpeed: Double = 0.012) {
        (self.device, self.bindings, self.jogSpeed) = (device, bindings, jogSpeed)
    }

    /// Reads a saved map, leaving out links to functions that do not exist.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try c.decode(String.self, forKey: .device)
        bindings = (try c.decodeIfPresent([ControlLink].self, forKey: .bindings) ?? []).filter(\.function.isValid)
        let speed = try c.decodeIfPresent(Double.self, forKey: .jogSpeed) ?? 0.012
        jogSpeed = speed.isFinite && speed > 0 ? speed : 0.012
    }

    /// Links a control to a function; each control and each function has one link.
    mutating func bind(_ b: ControlLink) {
        bindings.removeAll { $0.control == b.control || $0.function == b.function }
        bindings.append(b)
    }
}

/// Reads the values of controls: fine faders, turning wheels, and taking over from the screen.
struct Reader {
    private struct Source: Hashable {
        var device: String
        var control: Control
    }
    /// Most significant halves of 14-bit controls, by controller and control 0–31.
    private var high: [Source: UInt16] = [:]
    /// Controls that have caught up with the value on screen.
    private var engaged: Set<Function> = []
    /// Where the control last was, 0 to 1.
    private var last: [Function: Double] = [:]

    private static func coarse(_ m: MIDIMessage) -> Source {
        Source(device: m.device, control: Control(channel: m.channel, kind: .control, number: m.number - 32))
    }

    /// A fader or knob position from 0 to 1. With `isFine` the message is the second half of a
    /// 14-bit pair; a control 32 to 63 with a link of its own is not.
    mutating func position(_ m: MIDIMessage, isFine: Bool = false) -> Double {
        switch m.kind {
        case .pitchBend: return Double(m.value) / 16_383
        case .note: return Double(m.value) / 127
        case .control:
            // Controls 32 to 63 carry the fine half of 0 to 31.
            if isFine, m.number >= 32, m.number < 64, let h = high[Self.coarse(m)] {
                return Double(h << 7 | m.value) / 16_383
            }
            if m.number < 32 { high[Source(device: m.device, control: Control(m))] = m.value }
            return Double(m.value) / 127
        }
    }

    /// Whether a message is the fine half of a 14-bit pair, which `position` already uses.
    func isFineHalf(_ m: MIDIMessage) -> Bool {
        m.kind == .control && m.number >= 32 && m.number < 64 && high[Self.coarse(m)] != nil
    }

    /// Steps of a turn: positive is clockwise.
    static func steps(_ value: UInt16, _ turning: Turning) -> Int {
        let v = Int(value & 0x7F)
        return switch turning {
        case .twosComplement: v < 64 ? v : v - 128
        case .centered: v - 64
        }
    }

    /// Guesses how a control turns from a clockwise turn.
    static func turning(fromClockwise value: UInt16) -> Turning { value >= 64 ? .centered : .twosComplement }

    /// Soft takeover: a control only moves the setting once it reaches where the setting is now, so
    /// nothing jumps when the screen and the controller disagree. `current` is the setting, 0 to 1.
    mutating func takeOver(_ f: Function, at position: Double, current: Double) -> Bool {
        defer { last[f] = position }
        if engaged.contains(f) { return true }
        let previous = last[f] ?? position
        let crossed = (previous - current) * (position - current) <= 0
        if abs(position - current) < 0.03 || (last[f] != nil && crossed) {
            engaged.insert(f)
            return true
        }
        return false
    }

    /// Something else moved the setting: the control has to catch up again.
    mutating func release(_ f: Function) { engaged.remove(f) }
}
