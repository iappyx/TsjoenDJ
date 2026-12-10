import Observation
import TsjoenCore

/// Effects in the order the engine knows them.
enum EffectKind: UInt8, CaseIterable, Identifiable {
    case echo, pingPong, reverb, flanger, phaser, gate, crusher, roll, riser
    case wobble, tapeEcho, spiral, vinyl, pump, pitch, compressor
    var id: UInt8 { rawValue }

    var name: String {
        switch self {
        case .echo: "Echo"
        case .pingPong: "Ping-Pong"
        case .reverb: "Reverb"
        case .flanger: "Flanger"
        case .phaser: "Phaser"
        case .gate: "Gate"
        case .crusher: "Crusher"
        case .roll: "Roll"
        case .riser: "Riser"
        case .wobble: "Wobble"
        case .tapeEcho: "Tape Echo"
        case .spiral: "Spiral"
        case .vinyl: "Vinyl"
        case .pump: "Pump"
        case .pitch: "Pitch"
        case .compressor: "Compressor"
        }
    }

    /// What the second knob does; `nil` when it does nothing.
    var color: String? {
        switch self {
        case .echo, .pingPong: "REPEAT"
        case .reverb: "SIZE"
        case .flanger, .phaser: "EDGE"
        case .gate: "OPEN"
        case .crusher: "CRUSH"
        case .roll: nil
        case .riser: "BRIGHT"
        case .wobble: "RESO"
        case .tapeEcho, .spiral: "REPEAT"
        case .vinyl: "AGE"
        case .pump: "DEPTH"
        case .pitch: "TONE"
        case .compressor: "SQUEEZE"
        }
    }

    var usesBeats: Bool { ![.reverb, .crusher, .vinyl, .pitch, .compressor].contains(self) }

    /// A length that sounds right straight away.
    var usualBeats: Float {
        switch self {
        case .echo, .pingPong: 0.75
        case .flanger, .phaser: 8
        case .gate, .roll: 0.25
        case .riser: 2
        case .reverb, .crusher, .vinyl, .pump, .pitch, .compressor: 1
        case .wobble: 4
        case .tapeEcho: 0.75
        case .spiral: 0.5
        }
    }
}

/// What the filter knob of a channel does.
enum ColorFxKind: UInt8, CaseIterable, Identifiable {
    case filter, noise, crush, space, dubEcho
    var id: UInt8 { rawValue }
    var name: String {
        switch self {
        case .filter: "Filter"
        case .noise: "Noise"
        case .crush: "Crush"
        case .space: "Space"
        case .dubEcho: "Dub Echo"
        }
    }
    /// Short enough for under the knob.
    var label: String {
        switch self {
        case .filter: "FILTER"
        case .noise: "NOISE"
        case .crush: "CRUSH"
        case .space: "SPACE"
        case .dubEcho: "DUB"
        }
    }
    var help: String {
        switch self {
        case .filter: "Low-pass to the left, high-pass to the right"
        case .noise: "Filtered noise over the music"
        case .crush: "Fewer bits, either way"
        case .space: "Reverb, with the filter at half strength"
        case .dubEcho: "A long echo that keeps going"
        }
    }
}

/// One effect slot.
@MainActor @Observable
final class Effect {
    let unit: Int
    let slot: Int
    @ObservationIgnored var player: Player?
    @ObservationIgnored private var adopting = false
    var kind = EffectKind.echo {
        didSet {
            guard kind != oldValue, !adopting else { return }
            beats = kind.usualBeats
            send()
        }
    }
    var isOn = false { didSet { send() } }
    var amount: Float = 0.5 { didSet { send() } }
    var color: Float = 0.5 { didSet { send() } }
    var beats: Float = 0.5 { didSet { send() } }

    static let lengths: [(String, Float)] = [("⅛", 0.125), ("¼", 0.25), ("½", 0.5), ("¾", 0.75), ("1", 1), ("2", 2), ("4", 4), ("8", 8), ("16", 16)]
    var lengthName: String { Self.lengths.first { $0.1 == beats }?.0 ?? "\(beats)" }

    init(unit: Int, slot: Int) {
        self.unit = unit
        self.slot = slot
    }

    private func send() {
        guard !adopting else { return }
        player?.fx(unit: UInt8(unit), slot: UInt8(slot), s: FxSettings(kind: kind.rawValue, on: isOn, amount: amount, color: color, beats: beats))
    }

    func adopt(_ s: FxSettings) {
        adopting = true
        defer { adopting = false }
        kind = EffectKind(rawValue: s.kind) ?? .echo
        (isOn, amount, color, beats) = (s.on, s.amount, s.color, s.beats)
    }

    /// First start: give every effect its own good length.
    func prepare() { beats = kind.usualBeats }
}
