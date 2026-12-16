import SwiftUI
import TsjoenCore
import TsjoenDesign

struct MixerView: View {
    @Bindable var model: AppModel
    @AppStorage("layout") private var layout = Layout.standard

    var body: some View {
        Card {
            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    knobs(model.decks[0])
                    channel(model.decks[0])
                    master
                    channel(model.decks[1])
                    knobs(model.decks[1])
                }
                HStack(spacing: 10) {
                    Text("A").foregroundStyle(model.decks[0].ink.accent)
                    Fader(
                        // Stack: a wider stop in the middle, where the stack plays alone.
                        "Crossfader", value: $model.crossfader, neutral: 0.5, snap: 0.04, tint: .white, vertical: false,
                        hint: model.stack.isThreeWay
                            ? "Crossfader: from deck A through the stack (MASH, in the middle) to deck B. Around the middle only the stack plays; in between you hear both neighbours. With the stack empty, it is the usual crossfader."
                            : "Crossfader: slide from deck A to deck B. In the middle both play fully. Double-click to centre."
                    ) {
                        $0 == 0.5 ? "Middle" : "\(Int(abs($0 - 0.5) * 200)) percent to \($0 < 0.5 ? "A" : "B")"
                    }
                    .frame(height: 34)
                    .overlay(alignment: .bottom) {
                        // Stack: the middle of the crossfader is the stack alone.
                        if model.stack.isThreeWay {
                            Text("MASH").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(Ink.dim).offset(y: 9).allowsHitTesting(false)
                        }
                    }
                    Text("B").foregroundStyle(model.decks[1].ink.accent)
                }
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .padding(.horizontal, 4)
            }
            .padding(Space.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A mixer outside the app mixes: these controls only touch the app's own mix.
            .disabled(model.mixesOutside)
            .opacity(model.mixesOutside ? 0.3 : 1)
            // At the bottom: the meters above are drawn on top of anything laid over them.
            .overlay(alignment: .bottom) {
                if model.mixesOutside {
                    HStack(spacing: 8) {
                        Image(systemName: "slider.vertical.3").font(.system(size: 15))
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Your mixer mixes").font(.system(size: 12, weight: .bold))
                            Text("Each deck goes to its own outputs").font(.system(size: 10.5)).foregroundStyle(Ink.dim)
                        }
                    }
                    .foregroundStyle(Ink.text)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Ink.card.opacity(0.92), in: .rect(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Ink.cardEdge))
                    .hint("Settings ▸ Audio ▸ Mixer: each deck goes to its own outputs, and the mixer outside the app does the mixing.")
                    .padding(.bottom, 6)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mixer")
    }

    private func knobs(_ deck: Deck) -> some View {
        @Bindable var deck = deck
        let percent: (Float) -> String = { $0 <= -0.995 ? "Kill" : String(format: "%+.0f", $0 * 100) }
        let letter = deck.ink.letter
        let eq = "Left cuts, fully left removes it. Double-click to reset."
        return VStack(spacing: 0) {
            Knob(
                "TRIM", value: $deck.trim, in: -12...12, neutral: 0, tint: .white, size: 33,
                hint: "Trim: deck \(letter)'s input level, to make tracks equally loud. Double-click for 0 dB, Shift-drag for fine steps."
            ) { String(format: "%+.1f", $0) }
            Spacer(minLength: 0)
            Knob("HIGH", value: $deck.high, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 36, hint: "High EQ: the treble of deck \(letter), like hi-hats. \(eq)", format: percent)
            Spacer(minLength: 0)
            Knob("MID", value: $deck.mid, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 36, hint: "Mid EQ: the middle of deck \(letter), like voices and melody. \(eq)", format: percent)
            Spacer(minLength: 0)
            Knob("LOW", value: $deck.low, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 36, hint: "Low EQ: the bass and kick drum of deck \(letter). \(eq)", format: percent)
        }
        .frame(width: 48)
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Deck \(letter) EQ")
    }

    private func channel(_ deck: Deck) -> some View {
        @Bindable var deck = deck
        let isA = deck.index == 0
        return VStack(spacing: 7) {
            Knob("\(deck.colorFx.label) ▾", value: $deck.filter, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 46, hint: filterHint(deck.colorFx)) {
                $0 == 0 ? "Off" : $0 < 0 ? "Low \(Int(-$0 * 100))" : "High \(Int($0 * 100))"
            }
            .overlay(alignment: .bottom) { ColorFxMenu(deck: deck) }
            HStack(spacing: 5) {
                if isA { Meter(model: model, source: .deck(deck.index), tint: deck.ink.accent).frame(width: 7).padding(.vertical, 8) }
                Fader(
                    "Volume, deck \(deck.ink.letter)", value: $deck.fader, tint: deck.ink.accent,
                    hint: "Channel fader: how loud deck \(deck.ink.letter) is in the mix. Drag or scroll."
                ) { "\(Int($0 * 100)) percent" }
                    .frame(width: 34)
                if !isA { Meter(model: model, source: .deck(deck.index), tint: deck.ink.accent).frame(width: 7).padding(.vertical, 8) }
            }
            LitButton(
                "Hear deck \(deck.ink.letter) in the headphones", icon: "headphones", on: deck.pfl, tint: deck.ink.accent, height: 26,
                hint: deck.pfl
                    ? "Deck \(deck.ink.letter) plays in your headphones. Click to take it out."
                    : "Cue: hear deck \(deck.ink.letter) in your headphones, to prepare it before the audience hears it.",
                press: { deck.pfl.toggle() })
                .frame(width: 46)
        }
        .frame(maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Deck \(deck.ink.letter) channel")
    }

    private var master: some View {
        VStack(spacing: 7) {
            Knob(
                "MASTER", value: $model.master, in: 0...1.5, neutral: 1, tint: .white, size: 46,
                hint: "Master: the volume of the main mix the audience hears. Double-click for 0 dB."
            ) {
                $0 <= 0.001 ? "Off" : String(format: "%+.1f", 20 * log10($0))
            }
            if layout == .stack {
                // Stack: its channel next to a slimmer master meter.
                HStack(spacing: 6) {
                    Meter(model: model, source: .master, tint: Ink.rgb(0x58D68D)).frame(width: 8)
                    MashChannel(stack: model.stack)
                }
                .frame(maxHeight: .infinity)
            } else {
                Meter(model: model, source: .master, tint: Ink.rgb(0x58D68D)).frame(width: 20).frame(maxHeight: .infinity)
            }
            HStack(spacing: 10) {
                Knob(
                    "MIX", value: $model.cueMix, neutral: 0, tint: .white, size: 26,
                    hint: "Cue mix: what you hear in the headphones, from the decks you cue (left) to the main mix (right)."
                ) { "\(Int($0 * 100))" }
                Knob(
                    "VOL", value: $model.headphones, in: 0...1.5, neutral: 0.8, tint: .white, size: 26,
                    hint: "Headphone volume. Double-click for the usual level."
                ) { "\(Int($0 * 100))" }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// What the filter knob does, in the words of its current kind.
    private func filterHint(_ kind: ColorFxKind) -> String {
        let what =
            switch kind {
            case .filter: "Filter: left cuts the highs, right cuts the lows."
            case .noise: "Noise: adds a rush of noise, darker to the left, brighter to the right."
            case .crush: "Crush: a gritty, broken sound, either way you turn."
            case .space: "Space: reverb, with a gentle filter (left cuts highs, right cuts lows)."
            case .dubEcho: "Dub echo: a long echo that keeps going, with a gentle filter."
            }
        return "\(what) Middle is off; double-click to reset."
    }
}

/// The name under a filter knob, which opens a choice of what the knob does.
struct ColorFxMenu: View {
    @Bindable var deck: Deck

    var body: some View {
        Menu {
            Picker("Filter knob", selection: $deck.colorFx) {
                ForEach(ColorFxKind.allCases) { k in Text("\(k.name): \(k.help)").tag(k) }
            }
            .pickerStyle(.inline)
        } label: {
            Color.clear.frame(height: 13).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .hint("The knob above does \(deck.colorFx.name). Click to choose another sound for it: filter, noise, crush, space or dub echo.")
        .accessibilityLabel("Filter knob of deck \(deck.ink.letter): \(deck.colorFx.name)")
    }
}
