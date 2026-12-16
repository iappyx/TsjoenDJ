import SwiftUI
import TsjoenCore
import TsjoenDesign

/// A deck in half the height, for four at a time.
struct CompactDeckView: View {
    let model: AppModel
    @Bindable var deck: Deck
    let mirrored: Bool
    @State private var isTargeted = false
    @State private var picking = false

    private var hasKeys: Bool { model.hasKeys(deck) }
    private var keys: DeckKeys { model.keys(of: deck) }

    var body: some View {
        Card(tint: deck.ink.accent) {
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    if mirrored {
                        info
                        platter
                    } else {
                        platter
                        info
                    }
                }
                .frame(height: 78)
                ExplainedOverview(model: model, deck: deck).frame(height: 28).clipShape(.rect(cornerRadius: 7, style: .continuous))
                HStack(spacing: 8) {
                    if mirrored {
                        pads
                        transport
                    } else {
                        transport
                        pads
                    }
                }
                .frame(height: 34)
                .disabled(!deck.isLoaded)
                .opacity(deck.isLoaded ? 1 : 0.4)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Space.corner, style: .continuous)
                .strokeBorder(deck.ink.accent, lineWidth: 2)
                .opacity(isTargeted ? 1 : deck.isEnding ? 0.8 : 0)
                .animation(deck.isEnding ? .easeInOut(duration: 0.7).repeatForever() : Motion.press, value: deck.isEnding)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Deck \(deck.ink.letter)")
        .dropDestination(for: URL.self) { urls, _ in
            model.add(Array(urls.filter(\.isFileURL).prefix(1)), loadOn: deck)
            return !urls.isEmpty
        } isTargeted: { isTargeted = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Deck \(deck.ink.letter)")
    }

    private var platter: some View {
        ZStack {
            Platter(model: model, deck: deck)
            if deck.isPreparing { ProgressView().controlSize(.small) }
        }
        .frame(width: 78, height: 78)
        .hint(platterHint(deck))
    }

    private var info: some View {
        VStack(alignment: mirrored ? .trailing : .leading, spacing: 1) {
            HStack(spacing: 7) {
                if !mirrored { badge }
                Text(deck.track?.title ?? "Drop a track").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(deck.isLoaded ? Ink.text : Ink.faint).lineLimit(1)
                if mirrored { badge }
            }
            Text(deck.track?.artist ?? " ").font(.system(size: 11.5)).foregroundStyle(Ink.dim).lineLimit(1)
            Spacer(minLength: 0)
            // In a narrow window the time goes first, then the stem buttons.
            ViewThatFits(in: .horizontal) {
                numbers(time: true, stems: true)
                numbers(time: false, stems: true)
                numbers(time: false, stems: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: mirrored ? .trailing : .leading)
    }

    private func numbers(time: Bool, stems: Bool) -> some View {
            HStack(spacing: 9) {
                Text(deck.bpm > 0 && deck.isLoaded ? deck.bpm.formatted(.number.precision(.fractionLength(2))) : deck.isLoaded ? "···" : " ")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit().contentTransition(.numericText())
                    .contextMenu { if let id = deck.track?.id { Button("Analyse Again") { model.analyzeAgain([id]) } } }
                    .hint(bpmHint(deck))
                KeyMenu(model: model, deck: deck)
                if time {
                    Text(deck.isLoaded ? "−\(clockText(deck.remaining))" : " ").font(Type.number).foregroundStyle(deck.isEnding ? deck.ink.accent : Ink.dim)
                        .hint(deck.isLoaded ? "Time left in the track at this tempo. The deck glows when the end is near." : nil)
                }
                if deck.isAnalyzing { ProgressView().controlSize(.mini) }
                if stems { StemButtons(deck: deck, drumsBass: model.drumsBass, keys: keys, compact: true) }
            }
            .fixedSize()
    }

    /// Tab swaps only with four decks; Prep can show two.
    private var swaps: String { model.showsFour ? " Tab swaps A with C and B with D." : "" }

    /// The letter; lit when the keyboard plays this deck.
    private var badge: some View {
        Button { model.giveKeys(to: deck) } label: {
            Text(deck.ink.letter).font(.system(size: 11, weight: .heavy, design: .rounded))
                .foregroundStyle(hasKeys ? Color.black.opacity(0.85) : deck.ink.accent)
                .frame(width: 19, height: 19)
                .background(deck.ink.accent.opacity(hasKeys ? 1 : 0.18), in: .circle)
        }
        .buttonStyle(.plain)
        .hint(
            hasKeys
                ? "The keyboard plays deck \(deck.ink.letter).\(swaps) Right-click for its colour."
                : "Click to play deck \(deck.ink.letter) with the keyboard.\(swaps) Right-click for its colour.")
        .accessibilityLabel("Keyboard on deck \(deck.ink.letter)")
        .accessibilityAddTraits(hasKeys ? .isSelected : [])
        .contextMenu { Button("Deck \(deck.ink.letter) Colour…") { picking = true } }
        .deckColorPopover(deck.index, isPresented: $picking)
    }

    private var transport: some View {
        HStack(spacing: 5) {
            LitButton(
                "Cue", text: "CUE", tint: Ink.warning, height: 34,
                hint: "Cue: when stopped, sets the start spot; hold to play from it. While playing, goes back to it\(keys.cue).", press: { deck.cue(true) }, release: { deck.cue(false) }).frame(width: 44)
            LitButton(deck.pauses ? "Pause" : "Play", icon: deck.pauses ? "pause.fill" : "play.fill", on: deck.isPlaying || deck.playsWhenReady, tint: deck.ink.accent, height: 34,
                hint: deck.pauses ? "Pause\(keys.play)" : deck.isPreparing ? "Play as soon as the track is ready\(keys.play)" : "Play\(keys.play)",
                press: { deck.press(.play) { deck.togglePlay() } }
            ).frame(width: 44)
            LitButton("Sync to the leading deck", text: "SYNC", on: deck.isSynced, tint: deck.ink.accent, height: 34, hint: syncHint(deck, keys), press: { deck.pressSync(phrases: NSEvent.modifierFlags.contains(.shift)) }).frame(width: 50)
            Knob(
                "", value: $deck.tempo, in: (1 - deck.tempoRange)...(1 + deck.tempoRange), neutral: 1, tint: deck.ink.accent, size: 34,
                hint: deck.isSynced && !deck.isLeader
                    ? "Sync sets the tempo of this deck now. Switch sync off to change it."
                    : "Tempo: drag up to play faster, down for slower. Double-click to reset, Shift-drag for fine steps."
            ) { String(format: "%+.1f", ($0 - 1) * 100) }
                .frame(height: 34, alignment: .top)
                .disabled(deck.isSynced && !deck.isLeader)
        }
    }

    /// The kinds of pads a compact deck has room for.
    nonisolated static let compactModes: [PadMode] = [.cues, .loops, .jumps]

    /// What the pads show here: the deck's choice, or hot cues when that choice (such as the slicer)
    /// needs the big deck.
    nonisolated static func compactMode(_ mode: PadMode) -> PadMode { compactModes.contains(mode) ? mode : .cues }

    private var shownMode: PadMode { Self.compactMode(deck.padMode) }

    /// Four pads of the chosen kind.
    private var pads: some View {
        HStack(spacing: 5) {
            Menu {
                Picker("Pads", selection: Binding(get: { shownMode }, set: { deck.padMode = $0 })) {
                    ForEach(Self.compactModes) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: shownMode == .loops ? "repeat" : shownMode == .jumps ? "arrow.left.arrow.right" : "flag.fill")
                    .font(.system(size: 11, weight: .bold)).frame(width: 22, height: 34)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).foregroundStyle(Ink.dim)
            .hint("Choose what the pads do. Now: \(shownMode.hint)").accessibilityLabel("Pads, \(shownMode.rawValue)")
            ForEach(0..<4, id: \.self) { i in pad(i) }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func pad(_ i: Int) -> some View {
        switch shownMode {
        case .loops:
            let beats = [1.0, 4, 8, 16][i]
            let on = deck.loopBeats.map { abs($0 - beats) < 0.01 } ?? false
            Pad(
                "Loop \(Int(beats)) beats", title: "\(Int(beats))", on: on, tint: deck.ink.accent,
                hint: Pads.loopHint("\(Int(beats))", beats: beats, on: on), press: { deck.loop(beats) })
        case .jumps:
            let beats = [-16.0, -4, 4, 16][i]
            Pad(
                "Jump \(Int(beats)) beats", title: "\(beats > 0 ? "+" : "−")\(Int(abs(beats)))", tint: deck.ink.accent,
                hint: deck.scene.beats == nil ? Pads.needsGrid : Pads.jumpHint(beats), press: { deck.press(beats < 0 ? .jumpBack : .jumpForward) { deck.jump(beats) } })
                .disabled(deck.scene.beats == nil)
        default:
            let cue = deck.hotCues[i]
            let section = cue == nil ? deck.sectionCues[i] : nil
            Pad(cue == nil && section == nil ? "Set hot cue \(i + 1)" : "Hot cue \(i + 1)", title: "\(i + 1)",
                subtitle: section?.title ?? deck.hotLoops[i].map { "loop \(Pads.beatsText($0))" }, filled: cue != nil, dashed: section != nil, tint: CueInk.colors[i],
                hint: section.map { "\($0.title): a cue at the start of this part, for now. Right-click to keep it." } ?? Pads.cueHint(i, model: model, deck: deck),
                press: { deck.press(.cue(i)) { deck.hotCue(i, quantize: model.quantize, library: model.library) } })
                .waits(deck.waiting[.cue(i)])
                .contextMenu {
                    if cue != nil { Button("Delete Cue \(i + 1)", role: .destructive) { deck.setHotCue(i, nil, library: model.library) } }
                    if section != nil { Button("Keep This Cue") { deck.keepSectionCue(i, library: model.library) } }
                }
        }
    }
}

/// Four channels around the master.
struct FourMixerView: View {
    @Bindable var model: AppModel

    var body: some View {
        Card {
            VStack(spacing: 6) {
                HStack(alignment: .top, spacing: 6) {
                    Channel(model: model, deck: model.allDecks[2])
                    Channel(model: model, deck: model.allDecks[0])
                    master
                    Channel(model: model, deck: model.allDecks[1])
                    Channel(model: model, deck: model.allDecks[3])
                }
                HStack(spacing: 10) {
                    Text("A C").foregroundStyle(model.allDecks[0].ink.accent)
                    Fader(
                        "Crossfader", value: $model.crossfader, neutral: 0.5, tint: .white, vertical: false,
                        hint: "Crossfader: to the left fades out B and D, to the right A and C. Double-click to centre."
                    ) { $0 == 0.5 ? "Middle" : "\(Int(abs($0 - 0.5) * 200)) percent to the \($0 < 0.5 ? "left" : "right")" }
                        .frame(height: 32)
                    Text("B D").foregroundStyle(model.allDecks[1].ink.accent)
                }
                .font(.system(size: 12, weight: .heavy, design: .rounded))
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mixer")
    }

    private var master: some View {
        VStack(spacing: 6) {
            Knob("MASTER", value: $model.master, in: 0...1.5, neutral: 1, tint: .white, size: 42, hint: "Master volume: what the room hears. Double-click to reset.") { $0 <= 0.001 ? "Off" : String(format: "%+.1f", 20 * log10($0)) }
            Meter(model: model, source: .master, tint: Ink.rgb(0x58D68D)).frame(width: 18).frame(maxHeight: .infinity)
            Knob(
                "MIX", value: $model.cueMix, neutral: 0, tint: .white, size: 24,
                hint: "Headphone mix: left for the decks you cue, right for the master. Double-click to reset."
            ) { "\(Int($0 * 100))" }
            Knob("VOL", value: $model.headphones, in: 0...1.5, neutral: 0.8, tint: .white, size: 24, hint: "Headphone volume. Double-click to reset.") { "\(Int($0 * 100))" }
        }
        .frame(width: 52).frame(maxHeight: .infinity)
    }

    private struct Channel: View {
        let model: AppModel
        @Bindable var deck: Deck

        var body: some View {
            let percent: (Float) -> String = { $0 <= -0.995 ? "Kill" : String(format: "%+.0f", $0 * 100) }
            let band = { (name: String) in
                "\(name) of deck \(deck.ink.letter): left to cut, right to boost; all the way left removes them. Double-click to reset."
            }
            VStack(spacing: 3) {
                HStack(spacing: 2) {
                    Knob(
                        "TRIM", value: $deck.trim, in: -12...12, neutral: 0, tint: .white, size: 29,
                        hint: "Trim: the input level of deck \(deck.ink.letter), to even out loud and quiet tracks. Double-click to reset."
                    ) { String(format: "%+.1f", $0) }
                    Knob(deck.colorFx == .filter ? "FILT" : String(deck.colorFx.label.prefix(5)), value: $deck.filter, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 29,
                        hint: deck.colorFx == .filter
                            ? "Filter: turn left to take away the highs, right to take away the lows. Double-click for off."
                            : "\(deck.colorFx.name): \(deck.colorFx.help.prefix(1).lowercased() + deck.colorFx.help.dropFirst()). Double-click for off."
                    ) { $0 == 0 ? "Off" : "\(Int($0 * 100))" }
                        .overlay(alignment: .bottom) { ColorFxMenu(deck: deck) }
                }
                HStack(alignment: .top, spacing: 2) {
                    VStack(spacing: 2) {
                        Knob("HIGH", value: $deck.high, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 31, hint: band("Highs"), format: percent)
                        Knob("MID", value: $deck.mid, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 31, hint: band("Mids"), format: percent)
                        Knob("LOW", value: $deck.low, in: -1...1, neutral: 0, tint: deck.ink.accent, size: 31, hint: band("Lows"), format: percent)
                        Spacer(minLength: 0)
                        LitButton("Hear deck \(deck.ink.letter) in the headphones", icon: "headphones", on: deck.pfl, tint: deck.ink.accent, height: 24,
                            hint: deck.pfl
                                ? "Deck \(deck.ink.letter) is in your headphones. Click to take it out."
                                : "Hear deck \(deck.ink.letter) in your headphones before the room does.",
                            press: { deck.pfl.toggle() })
                            .frame(width: 32)
                        Text(deck.ink.letter).font(.system(size: 13, weight: .heavy, design: .rounded)).foregroundStyle(deck.ink.accent)
                    }
                    .frame(width: 33)
                    Fader(
                        "Volume, deck \(deck.ink.letter)", value: $deck.fader, tint: deck.ink.accent,
                        hint: "Volume of deck \(deck.ink.letter). Shift-drag for fine steps."
                    ) { "\(Int($0 * 100)) percent" }.frame(width: 27)
                    Meter(model: model, source: .deck(deck.index), tint: deck.ink.accent).frame(width: 5).padding(.vertical, 10)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(width: 70)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Deck \(deck.ink.letter) channel")
        }
    }
}
