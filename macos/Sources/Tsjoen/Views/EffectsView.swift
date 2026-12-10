import SwiftUI
import TsjoenDesign

/// Two effect units, one under each deck.
struct EffectsBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: Space.medium) {
            ForEach(0..<2, id: \.self) { unit in EffectUnit(model: model, unit: unit) }
        }
        .frame(height: 66)
    }
}

private struct EffectUnit: View {
    let model: AppModel
    let unit: Int

    private var tint: Color {
        // The colour of the deck, when there is exactly one.
        let mask = model.effectDecks[unit]
        return mask.nonzeroBitCount == 1 ? model.allDecks[min(mask.trailingZeroBitCount, 3)].ink.accent : .white
    }

    var body: some View {
        Card {
            HStack(spacing: 10) {
                if unit == 0 { assign }
                ForEach(model.effects[unit], id: \.slot) { effect in
                    EffectControl(effect: effect, tint: tint)
                    if effect.slot < 2 { Ink.hairline.frame(width: 1, height: 38) }
                }
                if unit == 1 { assign }
            }
            .padding(.horizontal, Space.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Effects \(unit + 1)")
    }

    /// Which decks go through this unit.
    private var assign: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 4), count: model.showsFour ? 2 : 1), spacing: 4) {
            ForEach(model.decks, id: \.index) { deck in
                let on = model.effectDecks[unit] & (1 << deck.index) != 0
                LitButton(
                    "Effects \(unit + 1) on deck \(deck.ink.letter)", text: deck.ink.letter, on: on, tint: deck.ink.accent, height: 20,
                    hint: on
                        ? "Deck \(deck.ink.letter) goes through these effects. Click to take it out."
                        : "Send deck \(deck.ink.letter) through these effects. A deck uses one effect unit at a time."
                ) {
                    model.toggleEffects(unit, deck: deck.index)
                }
            }
        }
        .frame(width: model.showsFour ? 60 : 30)
    }
}

private struct EffectControl: View {
    @Bindable var effect: Effect
    let tint: Color

    var body: some View {
        HStack(spacing: 7) {
            VStack(spacing: 4) {
                LitButton(
                    "\(effect.kind.name) on or off", text: effect.kind.name.uppercased(), on: effect.isOn, tint: tint, height: 25,
                    hint: "\(effect.kind.sound) Click to switch it \(effect.isOn ? "off" : "on")."
                ) { effect.isOn.toggle() }
                HStack(spacing: 8) {
                    Menu {
                        Picker("Effect", selection: $effect.kind) { ForEach(EffectKind.allCases) { Text($0.name).tag($0) } }.pickerStyle(.inline)
                    } label: {
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
                    }
                    .hint("Choose another effect for this slot, now \(effect.kind.name)")
                    .accessibilityLabel("Choose an effect, now \(effect.kind.name)")
                    if effect.kind.usesBeats {
                        Menu {
                            ForEach(Effect.lengths, id: \.1) { name, beats in Button("\(name) \(beats <= 1 ? "beat" : "beats")") { effect.beats = beats } }
                        } label: {
                            Text("\(effect.lengthName) ♩").font(.system(size: 10.5, weight: .semibold, design: .rounded)).fixedSize()
                        }
                        .hint(effect.kind.length)
                        .accessibilityLabel("Length, \(effect.lengthName) beats")
                    }
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .foregroundStyle(Ink.dim)
                .frame(height: 15)
            }
            .frame(maxWidth: .infinity)
            Knob(
                "MIX", value: $effect.amount, neutral: 0.5, tint: effect.isOn ? tint : .white, size: 32,
                hint: "How much of the \(effect.kind.name.lowercased()) you hear. Double-click for half."
            ) { "\(Int($0 * 100))" }
            Knob(
                effect.kind.color ?? "–", value: $effect.color, neutral: 0.5, tint: effect.isOn ? tint : .white, size: 32,
                hint: effect.kind.knob
            ) { "\(Int($0 * 100))" }
                .disabled(effect.kind.color == nil)
                .opacity(effect.kind.color == nil ? 0.3 : 1)
                .frame(width: 42)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Help-bubble texts, per effect.
extension EffectKind {
    /// What it sounds like.
    fileprivate var sound: String {
        switch self {
        case .echo: "Echo: repeats of the sound, in time with the beat."
        case .pingPong: "Ping-pong: echoes that bounce between left and right."
        case .reverb: "Reverb: space around the sound, like a big room or hall."
        case .flanger: "Flanger: a sweeping, jet-plane whoosh."
        case .phaser: "Phaser: a swirling, watery sweep."
        case .gate: "Gate: chops the sound on and off in time with the beat."
        case .crusher: "Crusher: gritty, lo-fi distortion."
        case .roll: "Roll: repeats the last bit over and over from the moment you switch it on, like a stutter."
        case .riser: "Riser: a rush of noise that climbs, to build up tension."
        case .wobble: "Wobble: a filter that sweeps by itself in time, a wah-wah wobble."
        case .tapeEcho: "Tape echo: a warm echo that wavers like old tape."
        case .spiral: "Spiral: an echo whose repeats rise higher and higher."
        case .vinyl: "Vinyl: an old record, thin, wavering and crackling."
        case .pump: "Pump: the music ducks on every beat and swells back."
        case .pitch: "Pitch: the music higher or lower, at the same tempo."
        case .compressor: "Compressor: makes the sound denser and louder."
        }
    }

    /// What the second knob does.
    fileprivate var knob: String {
        let reset = " Double-click to reset."
        return switch self {
        case .echo, .pingPong, .tapeEcho: "Repeat: how long the echoes keep coming back." + reset
        case .spiral: "Repeat: how long the rising echoes keep coming back." + reset
        case .reverb: "Size: left a small room, right a long hall." + reset
        case .flanger, .phaser: "Edge: how sharp and metallic the sweep sounds." + reset
        case .gate: "Open: how long the sound stays on each time. Left is choppier." + reset
        case .crusher: "Crush: how rough it sounds. More to the right." + reset
        case .roll: "Roll has no second knob. Set its length with the beats menu."
        case .riser: "Bright: how high the noise climbs." + reset
        case .wobble: "Reso: how much the sweeping filter whistles." + reset
        case .vinyl: "Age: how old the record sounds, duller and with more crackle." + reset
        case .pump: "Depth: how far the music ducks on each beat." + reset
        case .pitch: "Tone: up to an octave lower (left) or higher (right). Double-click for no change."
        case .compressor: "Squeeze: how hard it squeezes. Denser and louder to the right." + reset
        }
    }

    /// What the length in beats means.
    fileprivate var length: String {
        switch self {
        case .echo, .pingPong, .tapeEcho: "Time between the echoes, in beats"
        case .spiral: "Time to the first echo, in beats"
        case .flanger, .phaser, .wobble: "How long one sweep takes, in beats"
        case .gate: "How often the sound is chopped, in beats"
        case .roll: "How long the piece that repeats is, in beats"
        case .riser: "How long one climb takes, in beats"
        case .pump: "How often the music ducks, in beats"
        case .reverb, .crusher, .vinyl, .pitch, .compressor: "Length in beats"
        }
    }
}
