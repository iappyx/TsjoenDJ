import SwiftUI
import TsjoenCore
import TsjoenDesign

struct DeckView: View {
    let model: AppModel
    @Bindable var deck: Deck
    let mirrored: Bool
    @State private var isTargeted = false

    var body: some View {
        Card(tint: deck.ink.accent) {
            VStack(spacing: Space.medium) {
                // In a narrow window the platter gets smaller, so the figures stay whole.
                ViewThatFits(in: .horizontal) {
                    top(platter: 158)
                    top(platter: 104)
                }
                .frame(height: 158)
                overview
                HStack(spacing: Space.medium) {
                    if mirrored {
                        Pads(model: model, deck: deck)
                        Transport(deck: deck, hints: ["I", "O", "P"], keys: model.keys(of: deck))
                    } else {
                        Transport(deck: deck, hints: ["Q", "W", "E"], keys: model.keys(of: deck))
                        Pads(model: model, deck: deck)
                    }
                }
            }
            .padding(Space.medium)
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

    private func top(platter size: CGFloat) -> some View {
        HStack(alignment: .top, spacing: Space.medium) {
            if mirrored {
                info
                platter.frame(width: size, height: size).frame(height: 158)
                TempoColumn(deck: deck)
            } else {
                TempoColumn(deck: deck)
                platter.frame(width: size, height: size).frame(height: 158)
                info
            }
        }
    }

    private var platter: some View {
        ZStack {
            Platter(model: model, deck: deck)
            if !deck.isLoaded {
                VStack(spacing: 4) {
                    Image(systemName: "arrow.down").font(.system(size: 15, weight: .semibold))
                    Text("Drop a track").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(Ink.text)
                .allowsHitTesting(false)
            }
            if deck.isPreparing { ProgressView().controlSize(.small) }
        }
        .hint(platterHint(deck))
    }

    private var info: some View {
        VStack(alignment: mirrored ? .trailing : .leading, spacing: 2) {
            Text(deck.track?.title ?? "No track")
                .font(Type.title)
                .foregroundStyle(deck.isLoaded ? Ink.text : Ink.faint)
                .lineLimit(1)
            Text(deck.track.map { $0.artist.isEmpty ? $0.album : $0.artist } ?? "Double-click one in the library")
                .font(Type.body).foregroundStyle(Ink.dim).lineLimit(1)
            Spacer(minLength: 0)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if mirrored { tempoText }
                Text(deck.isLoaded && deck.bpm > 0 ? deck.bpm.formatted(.number.precision(.fractionLength(2))) : deck.isLoaded ? "···" : " ")
                    .font(Type.figure)
                    .foregroundStyle(deck.isLoaded ? Ink.text : Ink.faint)
                    .contentTransition(.numericText())
                    .contextMenu { if let id = deck.track?.id { Button("Analyse Again") { model.analyzeAgain([id]) } } }
                    .hint(bpmHint(deck))
                if !mirrored { tempoText }
            }
            .fixedSize()
            // Voice and music buttons with words when there is room, as icons when not.
            ViewThatFits(in: .horizontal) {
                keyRow(compact: false)
                keyRow(compact: true)
            }
            .frame(height: 24)
            Text(deck.isLoaded ? "−\(clockText(deck.remaining))" : " ")
                .font(.system(size: 20, weight: .medium, design: .rounded)).monospacedDigit()
                .foregroundStyle(deck.isEnding ? deck.ink.accent : Ink.dim)
                .hint(deck.isLoaded ? "Time left in the track at this tempo. The deck glows when the end is near." : nil)
        }
        .frame(maxWidth: .infinity, alignment: mirrored ? .trailing : .leading)
    }

    private func keyRow(compact: Bool) -> some View {
        HStack(spacing: 8) {
            if mirrored { StemButtons(deck: deck, drumsBass: model.drumsBass, keys: model.keys(of: deck), compact: compact).padding(.trailing, 4) }
            KeyMenu(model: model, deck: deck)
            if deck.isAnalyzing {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    if !compact { Text("Listening").font(Type.body).foregroundStyle(Ink.dim) }
                }
            } else if let energy = deck.track?.energy {
                EnergyBars(value: Int(energy), tint: deck.ink.accent)
            }
            if !mirrored { StemButtons(deck: deck, drumsBass: model.drumsBass, keys: model.keys(of: deck), compact: compact).padding(.leading, 4) }
        }
        .fixedSize()
    }

    @ViewBuilder private var tempoText: some View {
        if deck.isLoaded {
            Text("\(((deck.rate - 1) * 100).formatted(.number.precision(.fractionLength(1)).sign(strategy: .always()))) %").font(Type.number).foregroundStyle(Ink.dim)
                .hint("How much faster or slower than the original the track plays now")
        }
    }

    private var overview: some View {
        ZStack {
            ExplainedOverview(model: model, deck: deck)
        }
        .frame(height: 50)
        .clipShape(.rect(cornerRadius: 8, style: .continuous))
    }
}

/// Voice, music, drums and bass of a track on their own switches.
struct StemButtons: View {
    @Bindable var deck: Deck
    let drumsBass: DrumsBassModel
    let keys: DeckKeys
    var compact = false
    @State private var offering = false
    @State private var leveling = false

    var body: some View {
        if deck.isLoaded {
            HStack(spacing: 4) {
                HStack(spacing: 4) {
                    button("Voice", "music.mic", on: deck.voice, level: deck.voiceLevel, ready: ready, off: voiceHint, hint: deck.voice ? "Voice on. Click to mute the singing and keep the music\(keys.voice)." : "Voice off. Click to bring the singing back\(keys.voice).") { deck.press(.voice) { deck.toggleVoice() } }
                    .waits(deck.waiting[.voice])
                    button("Music", "pianokeys", on: deck.music, level: deck.musicLevel, ready: ready, off: voiceHint, hint: deck.music ? "Music on. Click to mute everything but the separated parts." : "Music off. Click to bring the music back.") { deck.press(.music) { deck.toggleMusic() } }
                    .waits(deck.waiting[.music])
                }
                .disabled(!ready)
                .opacity(ready ? 1 : 0.4)
                .overlay { if deck.isSeparating, !deck.hasVoice { ProgressView().controlSize(.mini) } }
                .hint(ready ? nil : voiceHint)
                HStack(spacing: 4) {
                    button("Drums", "metronome", on: deck.drums, level: deck.drumsLevel, ready: rhythm, off: rhythmHint, hint: deck.drums ? "Drums on. Click to mute the drums." : "Drums off. Click to bring the drums back.") { press { deck.press(.drums) { deck.toggleDrums() } } }
                    .waits(deck.waiting[.drums])
                    button("Bass", "guitars", on: deck.bass, level: deck.bassLevel, ready: rhythm, off: rhythmHint, hint: deck.bass ? "Bass on. Click to mute the bass." : "Bass off. Click to bring the bass back.") { press { deck.press(.bass) { deck.toggleBass() } } }
                    .waits(deck.waiting[.bass])
                }
                .disabled(drumsBass.isReady && !rhythm)
                .opacity(rhythm ? 1 : 0.4)
                .overlay { if splitting { ProgressView().controlSize(.mini) } }
                .hint(rhythm ? nil : rhythmHint)
                .popover(isPresented: $offering, arrowEdge: .bottom) { DrumsBassOffer(model: drumsBass).padding(16).frame(width: 340).systemHints() }
                // Once the model is in, the note has done its job and the buttons work.
                .onChange(of: drumsBass.isReady) { _, ready in if ready { offering = false } }
                levelsButton
            }
            .animation(Motion.move, value: ready)
            .animation(Motion.move, value: rhythm)
        }
    }

    /// A button that is off can always be switched on again.
    private var ready: Bool { deck.canSwitchStems }

    /// Also without the model, for a track that was split before it was removed.
    private var rhythm: Bool { deck.canSwitchDrumsBass }

    private var splitting: Bool { (deck.isSplittingDrumsBass && !deck.hasDrumsBass) || drumsBass.isBusy }

    private var voiceHint: String {
        deck.isSeparating ? "The voice is being split from the music. Ready in a moment." : "Voice and music are not split for this track. Settings › Mixing can split every track you load."
    }

    private var rhythmHint: String {
        if !drumsBass.isReady {
            return drumsBass.isBusy ? "The model for drums and bass is on its way." : "Drums and bass need a model that Tsjoen DJ can download. Click to see more."
        }
        return deck.isSplittingDrumsBass
            ? "The drums and bass are being split from the music. Ready in a moment."
            : "Drums and bass are not split for this track. Settings › Mixing can split every track you load."
    }

    /// Without the model, a press offers it instead.
    private func press(_ action: () -> Void) {
        if rhythm || drumsBass.isReady { action() } else { offering = true }
    }

    /// `off` says why a button that is not ready does nothing, or what a press offers. A part that
    /// is turned down shows how far, in a thin bar under its button.
    private func button(_ name: String, _ icon: String, on: Bool, level: Float, ready: Bool, off: String, hint: String, _ action: @escaping () -> Void) -> some View {
        let down = on && level < 0.995
        let said = down ? hint.replacingOccurrences(of: " on.", with: " at \(Int((level * 100).rounded())) %.") : hint
        return LitButton("\(name), deck \(deck.ink.letter)", icon: icon, text: compact ? nil : name.uppercased(), on: on, tint: deck.ink.accent, height: 22, hint: ready ? said : off, press: action)
            .frame(width: compact ? 30 : 74)
            .overlay(alignment: .bottomLeading) {
                if down {
                    GeometryReader { g in
                        Capsule().fill(Color.black.opacity(0.55)).frame(width: max(g.size.width - 8, 0) * CGFloat(level), height: 2)
                            .offset(x: 4, y: g.size.height - 4)
                    }
                    .allowsHitTesting(false)
                }
            }
            .accessibilityValue(on ? "\(Int((level * 100).rounded())) percent" : "off")
    }

    /// How loud each part is, part of the way, on sliders of their own.
    private var levelsButton: some View {
        let changed = [deck.voiceLevel, deck.musicLevel, deck.drumsLevel, deck.bassLevel].contains { $0 < 0.995 }
        return Button { leveling = true } label: {
            Image(systemName: "slider.vertical.3").font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .foregroundStyle(changed ? deck.ink.accent : Ink.dim)
                .background(Ink.well, in: .rect(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!ready && !rhythm)
        .opacity(ready || rhythm ? 1 : 0.4)
        .hint("How loud the voice, music, drums and bass of deck \(deck.ink.letter) are: turn a part down part of the way")
        .accessibilityLabel("Part levels, deck \(deck.ink.letter)")
        .popover(isPresented: $leveling, arrowEdge: .bottom) { PartLevels(deck: deck, voice: ready, rhythm: rhythm).systemHints() }
    }
}

/// Four sliders: how loud the voice, music, drums and bass of a deck are while they are on.
struct PartLevels: View {
    @Bindable var deck: Deck
    let voice: Bool
    let rhythm: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Parts of deck \(deck.ink.letter)").font(Type.bodyStrong)
                Spacer()
                Button("All to 100 %") { withAnimation(Motion.move) { (deck.voiceLevel, deck.musicLevel, deck.drumsLevel, deck.bassLevel) = (1, 1, 1, 1) } }
                    .buttonStyle(.plain).font(Type.body).foregroundStyle(Ink.dim)
                    .help("Every part as loud as in the track itself")
            }
            row("Voice", $deck.voiceLevel, ready: voice)
            row("Music", $deck.musicLevel, ready: voice)
            row("Drums", $deck.drumsLevel, ready: rhythm)
            row("Bass", $deck.bassLevel, ready: rhythm)
            Text("The buttons still switch a part off and on; these set how loud it is while on.")
                .font(.system(size: 11)).foregroundStyle(Ink.faint).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 280)
    }

    private func row(_ name: String, _ level: Binding<Float>, ready: Bool) -> some View {
        HStack(spacing: 10) {
            Text(name).font(Type.body).frame(width: 46, alignment: .leading)
            Fader("\(name) level, deck \(deck.ink.letter)", value: level, neutral: 1, tint: deck.ink.accent, vertical: false, hint: "How loud the \(name.lowercased()) is while it is on. Double-click for 100 %.") { "\(Int(($0 * 100).rounded())) percent" }
                .frame(height: 26)
            Text("\(Int((level.wrappedValue * 100).rounded())) %").font(Type.number).frame(width: 44, alignment: .trailing)
        }
        .disabled(!ready)
        .opacity(ready ? 1 : 0.4)
    }
}

/// What the model for drums and bass is, and the way to get it or follow it arriving.
struct DrumsBassOffer: View {
    let model: DrumsBassModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Separate drums and bass").font(.headline)
            Text("Tsjoen DJ can split the drums and the bass from every track you load, so you can switch them on and off like the voice. This needs a model by \(DrumsBassModel.makers) that is free to use (\(DrumsBassModel.license)). It is downloaded once from the makers (\(DrumsBassModel.size)), checked, and kept on this Mac.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DrumsBassStatus(model: model)
        }
    }
}

/// Download button, progress, or the result.
struct DrumsBassStatus: View {
    let model: DrumsBassModel

    var body: some View {
        switch model.state {
        case .missing:
            HStack {
                if let page = DrumsBassModel.page { Link("About the Model", destination: page).font(.callout) }
                Spacer()
                Button("Download (\(DrumsBassModel.size))") { model.start() }.placed("Download drums and bass model")
            }
        case .downloading(let share):
            HStack {
                ProgressView(value: share).frame(maxWidth: .infinity)
                Button("Cancel") { model.cancel() }
            }
        case .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking and unpacking…").font(.callout).foregroundStyle(.secondary)
            }
        case .ready:
            Label("Installed. Tracks you load now get drums and bass buttons that work.", systemImage: "checkmark.circle.fill")
                .font(.callout).foregroundStyle(.secondary)
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 6) {
                Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Try Again") { model.start() }
                }
            }
        }
    }
}

struct KeyChip: View {
    let keyCode: String

    var body: some View {
        Text(keyCode)
            .font(.system(size: 12, weight: .bold, design: .rounded))
            .foregroundStyle(Color.black.opacity(0.82))
            .padding(.horizontal, 8)
            .frame(height: 21)
            .background(Self.color(keyCode), in: .capsule)
            .accessibilityLabel("Key \(keyCode)")
    }

    /// Neighbours on the wheel of keys have neighbouring colours, so matching keys look alike.
    static func color(_ keyCode: String) -> Color {
        let number = Double(keyCode.dropLast()) ?? 1
        return Color(hue: (number * 30 + 130).truncatingRemainder(dividingBy: 360) / 360, saturation: keyCode.hasSuffix("A") ? 0.42 : 0.30, brightness: keyCode.hasSuffix("A") ? 0.88 : 1)
    }
}

struct EnergyBars: View {
    let value: Int
    let tint: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                Capsule()
                    .fill(value > i * 2 ? tint.opacity(value > i * 2 + 1 ? 1 : 0.55) : Color.white.opacity(0.12))
                    .frame(width: 3, height: CGFloat(5 + i * 2))
            }
        }
        .hint("Energy \(value) of 10: how loud, busy and bright the track is")
        .accessibilityElement()
        .accessibilityLabel("Energy \(value) of 10")
    }
}

/// Tempo fader with keylock and range.
struct TempoColumn: View {
    @Bindable var deck: Deck

    var body: some View {
        VStack(spacing: 6) {
            Fader(
                "Tempo, deck \(deck.ink.letter)",
                // Down is faster, as on a turntable.
                value: Binding(get: { 2 - deck.tempo }, set: { deck.tempo = 2 - $0 }),
                in: (1 - deck.tempoRange)...(1 + deck.tempoRange), neutral: 1, tint: deck.ink.accent,
                hint: deck.isSynced && !deck.isLeader
                    ? "Sync sets the tempo of this deck now. Switch sync off to move it."
                    : "Tempo: drag down to play faster, up for slower. Double-click to reset, Shift-drag for fine steps."
            ) { String(format: "%+.1f percent", (1 - $0) * 100) }
            .disabled(deck.isSynced && !deck.isLeader)
            .opacity(deck.isSynced && !deck.isLeader ? 0.45 : 1)
            Menu("±\(Int(deck.tempoRange * 100))") {
                ForEach(Deck.tempoRanges, id: \.self) { r in
                    Button("±\(Int(r * 100)) %") { deck.chosenRange = r }
                        .disabled(Deck.range(r, fitting: deck.tempo) != r)
                }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .font(.system(size: 10, weight: .semibold, design: .rounded)).foregroundStyle(Ink.dim)
            .hint("Tempo range: how far the fader reaches, now ±\(Int(deck.tempoRange * 100)) %. Widens by itself when sync needs more.")
            PressButton(
                "Keylock: keep the pitch when the tempo changes",
                hint: deck.keylock
                    ? "Keylock on: the key stays the same when the tempo changes. Click to switch off."
                    : "Keylock off: faster also sounds higher, like a record. Click to keep the key.",
                press: { deck.keylock.toggle() }
            ) { held in
                Image(systemName: deck.keylock ? "lock.fill" : "lock.open")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(deck.keylock ? Color.black.opacity(0.85) : Ink.dim)
                    .frame(width: 34, height: 22)
                    .background(LitShape(on: deck.keylock, held: held, tint: deck.ink.accent, corner: 7))
            }
            .accessibilityAddTraits(deck.keylock ? .isSelected : [])
        }
        .frame(width: 36)
    }
}

struct Transport: View {
    let deck: Deck
    let hints: [String]
    let keys: DeckKeys

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                round(
                    "Cue", hint: "Cue: when stopped, sets the start spot; hold to play from it. While playing, goes back to it\(keys.cue).",
                    tint: Ink.warning, on: false, press: { deck.cue(true) }, release: { deck.cue(false) }) {
                    Text("CUE").font(.system(size: 11, weight: .heavy)).tracking(0.5)
                }
                round(
                    deck.pauses ? "Pause" : "Play",
                    hint: deck.pauses ? "Pause\(keys.play)" : deck.isPreparing ? "Play as soon as the track is ready\(keys.play)" : "Play\(keys.play)",
                    tint: deck.ink.accent, on: deck.isPlaying || deck.playsWhenReady, press: { deck.press(.play) { deck.togglePlay() } }) {
                    Image(systemName: deck.pauses ? "pause.fill" : "play.fill").font(.system(size: 19, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                }
                .waits(deck.waiting[.play])
                VStack(spacing: 6) {
                    LitButton("Sync to the other deck", text: "SYNC", on: deck.isSynced, tint: deck.ink.accent, height: 25, hint: syncHint(deck, keys), press: { deck.pressSync(phrases: NSEvent.modifierFlags.contains(.shift)) })
                    HStack(spacing: 4) {
                        LitButton(
                            "Nudge back", icon: "minus", tint: deck.ink.accent, height: 21,
                            hint: "Nudge: hold to play 3 % slower, to pull the beat back in line\(keys.slower).", press: { deck.bend(-0.03) }, release: { deck.bend(0) })
                        LitButton(
                            "Nudge forward", icon: "plus", tint: deck.ink.accent, height: 21,
                            hint: "Nudge: hold to play 3 % faster, to push the beat ahead\(keys.faster).", press: { deck.bend(0.03) }, release: { deck.bend(0) })
                    }
                }
                .frame(width: 58)
            }
            HStack(spacing: 8) {
                ForEach(Array(hints.enumerated()), id: \.offset) { i, h in KeyHint(h).frame(width: i == 2 ? 58 : 52) }
            }
        }
        .disabled(!deck.isLoaded)
        .opacity(deck.isLoaded ? 1 : 0.4)
        .animation(Motion.move, value: deck.isLoaded)
    }

    private func round(
        _ name: String, hint: String, tint: Color, on: Bool, press: @escaping () -> Void, release: @escaping () -> Void = {},
        @ViewBuilder label: @escaping () -> some View
    ) -> some View {
        PressButton(name, hint: hint, press: press, release: release) { held in
            label()
                .foregroundStyle(on || held ? Color.black.opacity(0.85) : tint)
                .frame(width: 52, height: 52)
                .background(LitShape(on: on, held: held, tint: tint, corner: 26))
        }
    }
}

struct Pads: View {
    let model: AppModel
    @Bindable var deck: Deck
    private static let loops: [(String, Double)] = [("¼", 0.25), ("½", 0.5), ("1", 1), ("2", 2), ("4", 4), ("8", 8), ("16", 16), ("32", 32)]
    private static let jumps: [Double] = [-32, -16, -4, -1, 1, 4, 16, 32]

    static let needsGrid = "Needs a beat grid, the beat markers that analysis finds. This track has none yet."

    /// The help of hot cue pad `slot` (0 to 7), playing or setting it.
    static func cueHint(_ slot: Int, model: AppModel, deck: Deck) -> String {
        let key = model.keys(of: deck).cue(slot)
        guard deck.hotCues.indices.contains(slot), deck.hotCues[slot] != nil else {
            if deck.isLooping, let beats = deck.loopBeats, deck.scene.beats != nil {
                return "Save the \(beatsText(beats))-beat loop that is running as hot cue \(slot + 1)\(key): it jumps there and loops again."
            }
            let snap = model.quantize && deck.scene.beats != nil ? " on the nearest beat" : ""
            return "Set hot cue \(slot + 1) here\(snap)\(key): a saved spot to jump back to. While a loop runs, the loop is saved."
        }
        if let beats = deck.hotLoops[slot] {
            return "Jump to hot cue \(slot + 1) and loop \(beatsText(beats)) \(beats <= 1 ? "beat" : "beats") from there\(key). Right-click to delete it."
        }
        return "Jump to hot cue \(slot + 1) and play\(key). Right-click to delete it."
    }

    /// Beats as on the loop pads: ¼, ½, 1, 2 and so on.
    static func beatsText(_ beats: Double) -> String {
        loops.first { abs($0.1 - beats) < 0.001 }?.0 ?? beats.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// What a hot cue pad says under its number: the loop it starts, or where it is.
    static func cueSubtitle(_ slot: Int, deck: Deck) -> String? {
        guard deck.hotCues.indices.contains(slot), let cue = deck.hotCues[slot] else { return nil }
        if let beats = deck.hotLoops[slot] { return "loop \(beatsText(beats))" }
        return clockText((cue / max(deck.sampleRate, 1)).wholeOrZero)
    }

    /// The help of a loop pad of `beats` beats.
    static func loopHint(_ title: String, beats: Double, on: Bool) -> String {
        let unit = beats <= 1 ? "beat" : "beats"
        return on ? "Stop this \(title)-beat loop and play on." : "Loop: repeat the next \(title) \(unit) over and over. Press again to stop."
    }

    /// The help of a pad that jumps `beats` beats, back when negative.
    static func jumpHint(_ beats: Double) -> String {
        let n = Int(abs(beats))
        let bars = n >= 4 ? " (\(n / 4) \(n == 4 ? "bar" : "bars"))" : ""
        return "Jump \(n) \(n == 1 ? "beat" : "beats")\(bars) \(beats < 0 ? "back" : "forward"). A running loop moves along."
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 3) {
                // All kinds side by side when there is room, else a menu.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 3) {
                        ForEach(PadMode.allCases) { mode in
                            Button(mode.rawValue) { deck.padMode = mode }
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(deck.padMode == mode ? Ink.text : Ink.faint)
                                .padding(.horizontal, 8).frame(height: 19)
                                .background(Color.white.opacity(deck.padMode == mode ? 0.13 : 0), in: .capsule)
                                .accessibilityAddTraits(deck.padMode == mode ? .isSelected : [])
                                .fixedSize()
                                .hint(mode.hint)
                                .placed("\(mode.rawValue) pads")
                        }
                    }
                    Menu {
                        Picker("Pads", selection: $deck.padMode) { ForEach(PadMode.allCases) { Text($0.rawValue).tag($0) } }.pickerStyle(.inline)
                    } label: {
                        Text("\(deck.padMode.rawValue) ▾").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.text)
                            .padding(.horizontal, 8).frame(height: 19)
                            .background(Color.white.opacity(0.13), in: .capsule)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Pads, \(deck.padMode.rawValue)")
                    .hint("Choose what the pads do. Now: \(deck.padMode.hint)")
                }
                Spacer(minLength: 0)
                if deck.padMode == .jumps, deck.scene.beats == nil {
                    Text("Needs a beat grid").font(.system(size: 11)).foregroundStyle(Ink.faint).hint(Self.needsGrid)
                } else if deck.padMode == .slicer {
                    Text(deck.scene.beats == nil ? "Needs a beat grid" : "Hold a beat")
                        .font(.system(size: 11)).foregroundStyle(Ink.faint)
                        .hint(deck.scene.beats == nil ? Self.needsGrid : nil)
                } else if deck.padMode == .perform {
                    Button("Slip") { deck.slip.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(deck.slip ? deck.ink.accent : Ink.faint)
                        .hint(
                            "Slip \(deck.slip ? "on" : "off"): the song keeps running underneath loops, scratches and reverse; "
                                + "when you let go it carries on where it would have been.")
                        .accessibilityAddTraits(deck.slip ? .isSelected : [])
                }
                // A running loop can be moved and left from every pad mode.
                if deck.isLooping {
                    if let beats = deck.loopBeats, deck.scene.beats != nil {
                        moveLoop(-beats)
                        moveLoop(beats)
                    }
                    Button("Exit loop") { deck.press(.loop) { deck.toggleLoop() } }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(deck.ink.accent)
                        .padding(.leading, 8)
                        .hint("Stop the loop and play on\(model.keys(of: deck).loop).")
                }
            }
            .frame(height: 19)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(0..<2, id: \.self) { row in GridRow { ForEach(0..<4, id: \.self) { pad(row * 4 + $0) } } }
            }
        }
        .frame(maxWidth: .infinity)
        .disabled(!deck.isLoaded)
        .opacity(deck.isLoaded ? 1 : 0.4)
    }

    /// Moves the running loop by its own length: back when `beats` is negative.
    private func moveLoop(_ beats: Double) -> some View {
        let back = beats < 0
        let n = Self.beatsText(abs(beats))
        return Button { deck.jump(beats) } label: {
            Text(back ? "‹ Move" : "Move ›").font(.system(size: 11, weight: .semibold)).foregroundStyle(deck.ink.accent)
        }
        .buttonStyle(.plain)
        .padding(.leading, back ? 8 : 4)
        .fixedSize()
        .hint("Move the loop \(n) \(abs(beats) <= 1 ? "beat" : "beats") \(back ? "back" : "forward"): the stretch \(back ? "before" : "after") it loops instead. The jump pads move it by 1 to 32 beats.")
        .accessibilityLabel(back ? "Move the loop back" : "Move the loop forward")
    }

    @ViewBuilder private func pad(_ i: Int) -> some View {
        switch deck.padMode {
        case .cues:
            let cue = deck.hotCues[i]
            let section = cue == nil ? deck.sectionCues[i] : nil
            Pad(
                cue == nil && section == nil ? "Set hot cue \(i + 1)" : "Hot cue \(i + 1)", title: "\(i + 1)",
                subtitle: section?.title ?? Self.cueSubtitle(i, deck: deck), filled: cue != nil, dashed: section != nil, tint: CueInk.colors[i],
                hint: section.map { "\($0.title): a cue at the start of this part, for now. Right-click to keep it." } ?? Self.cueHint(i, model: model, deck: deck), press: { deck.press(.cue(i)) { deck.hotCue(i, quantize: model.quantize, library: model.library) } })
            .waits(deck.waiting[.cue(i)])
            .contextMenu {
                if cue != nil { Button("Delete Cue \(i + 1)", role: .destructive) { deck.setHotCue(i, nil, library: model.library) } }
                if section != nil { Button("Keep This Cue") { deck.keepSectionCue(i, library: model.library) } }
            }
        case .loops:
            let (title, beats) = Self.loops[i]
            let on = deck.loopBeats.map { abs($0 - beats) < 0.01 } ?? false
            Pad("Loop \(title) beats", title: title, on: on, tint: deck.ink.accent, hint: Self.loopHint(title, beats: beats, on: on), press: { deck.loop(beats) })
        case .jumps:
            let beats = Self.jumps[i]
            Pad(
                "Jump \(Int(abs(beats))) beats \(beats < 0 ? "back" : "forward")", title: "\(beats < 0 ? "‹ " : "")\(Int(abs(beats)))\(beats > 0 ? " ›" : "")",
                tint: deck.ink.accent, hint: deck.scene.beats == nil ? Self.needsGrid : Self.jumpHint(beats), press: { deck.press(beats < 0 ? .jumpBack : .jumpForward) { deck.jump(beats) } })
            .waits(deck.waiting[beats < 0 ? .jumpBack : .jumpForward])
            .disabled(deck.scene.beats == nil)
        case .perform: performPad(i)
        case .slicer:
            Pad(
                "Slice \(i + 1): hold to repeat beat \(i + 1) of these two bars", title: "\(i + 1)", subtitle: i % 4 == 0 ? "bar \(i / 4 + 1)" : "beat",
                tint: i < 4 ? deck.ink.accent : CueInk.colors[5],
                hint: deck.scene.beats == nil
                    ? Self.needsGrid
                    : "Slicer: hold to repeat beat \(i % 4 + 1) of bar \(i / 4 + 1) of the two bars playing now. Let go and the song carries on.",
                press: { deck.slice(i) }, release: { deck.slice(nil) })
            .disabled(deck.scene.beats == nil)
        case .grid: gridPad(i)
        }
    }

    @ViewBuilder private func performPad(_ i: Int) -> some View {
        let rolls: [(String, Double)] = [("⅛", 0.125), ("¼", 0.25), ("½", 0.5), ("1", 1)]
        if i < 4 {
            Pad(
                "Roll \(rolls[i].0) beat while held", title: rolls[i].0, subtitle: "roll", tint: deck.ink.accent,
                hint: "Roll: hold to repeat the last \(rolls[i].0) beat as a stutter. The song runs on underneath and carries on when you let go.",
                press: { deck.roll(rolls[i].1) }, release: { deck.roll(nil) })
        } else {
            let moves: [(String, String, RecordMotion, Bool, String)] = [
                ("⟲", "reverse", .reverse, true, "Hold to play backwards. Let go to play on from there, or with Slip on, from where the song would be."),
                ("⤺", "censor", .censor, true, "Censor: hold to play backwards; when you let go the song carries on where it would have been."),
                ("⏻", "brake", .brake, false, "Brake: slows the record down to a stop, like switching off a turntable."),
                ("↺↺", "spin back", .spinBack, false, "Spin back: throws the record backwards and stops."),
            ]
            let m = moves[i - 4]
            Pad(m.1.capitalized, title: m.0, subtitle: m.1, tint: Ink.warning, hint: m.4, press: { deck.move(m.2) }, release: { if m.3 { deck.move(nil) } })
        }
    }

    /// Corrects the beatgrid by ear and eye. Every edit can be undone and is never overwritten.
    @ViewBuilder private func gridPad(_ i: Int) -> some View {
        let edit = { (name: String, change: @escaping (BeatGrid, Double) -> BeatGrid) in deck.editGrid(name, library: model.library, change) }
        let tint = Ink.rgb(0x58D68D)
        switch i {
        case 0: Pad("Make this the first beat of a bar", title: "1", subtitle: "is here", tint: tint, hint: "Make the beat at the playhead the first beat of a bar, so bars and phrases line up.", press: { edit("Set Downbeat") { $0.withDownbeat(at: $1) } })
        case 1: Pad("Move the grid 3 ms earlier", title: "‹", subtitle: "3 ms", tint: tint, hint: "Move the beat grid (the beat markers) 3 ms earlier, to line them up with the drums.", press: { edit("Move Grid") { g, _ in g.moved(bySeconds: -0.003) } })
        case 2: Pad("Move the grid 3 ms later", title: "›", subtitle: "3 ms", tint: tint, hint: "Move the beat grid (the beat markers) 3 ms later, to line them up with the drums.", press: { edit("Move Grid") { g, _ in g.moved(bySeconds: 0.003) } })
        case 3: Pad("Tap along with the beat", title: "Tap", tint: tint, hint: "Tap along with the beat. From the fourth tap the grid takes your tempo.", press: { deck.tapTempo(library: model.library) })
        case 4: Pad("Half as many beats: the BPM, bars and loops. Sync already plays half or double time at the right speed", title: "÷2", tint: tint, hint: "Halve the BPM: half as many beats, bars and loops. Sync already plays half time at the right speed.", press: { edit("Halve Tempo") { g, _ in g.scaled(by: 0.5) } })
        case 5: Pad("Twice as many beats: the BPM, bars and loops. Sync already plays half or double time at the right speed", title: "×2", tint: tint, hint: "Double the BPM: twice as many beats, bars and loops. Sync already plays double time at the right speed.", press: { edit("Double Tempo") { g, _ in g.scaled(by: 2) } })
        case 6: Pad("One constant tempo, rounded", title: "Even", subtitle: "tempo", tint: tint, hint: "Make the tempo the same all through the track, its average rounded to 0.1 BPM.", press: { edit("Constant Tempo") { $0.constant(bpm: ($0.averageBpm * 10).rounded() / 10, around: $1) } })
        default: Pad(
                "Undo the last grid change on this deck", title: "Undo", subtitle: "grid", filled: deck.canUndoGrid, tint: tint,
                hint: deck.canUndoGrid ? "Undo the last grid change on this deck." : "Nothing to undo: no grid changes on this deck yet.", press: { deck.undoGrid() })
        }
    }
}

/// The key, with ways to change it.
struct KeyMenu: View {
    let model: AppModel
    @Bindable var deck: Deck

    var body: some View {
        if let key = deck.heardKey {
            Menu {
                if let source = model.decks.first(where: { $0 !== deck && $0.isPlaying && $0.isLeader })
                    ?? model.decks.first(where: { $0 !== deck && $0.isPlaying }) ?? model.decks.first(where: { $0 !== deck && $0.isLoaded }),
                    let other = source.heardKey, let original = deck.track?.keyCode
                {
                    // Without keylock the tempo moves the key too; the shift is on top of that.
                    if let shift = KeyWheel.shift(KeyWheel.shifted(original, by: deck.tempoSemitones), toMatch: other) {
                        Button("Match \(other) on Deck \(source.ink.letter) (\(shift == 0 ? "no change" : String(format: "%+d", shift)))") { deck.keyShift = shift }
                    } else {
                        Text("No close match with \(other)")
                    }
                    Divider()
                }
                Button("Semitone Up") { deck.keyShift = min(deck.keyShift + 1, 12) }
                Button("Semitone Down") { deck.keyShift = max(deck.keyShift - 1, -12) }
                Button("Original Key") { deck.keyShift = 0 }.disabled(deck.keyShift == 0)
            } label: {
                HStack(spacing: 5) {
                    KeyChip(keyCode: key)
                    if deck.keyShift != 0 { Text(String(format: "%+d", deck.keyShift)).font(Type.number).foregroundStyle(deck.ink.accent) }
                }
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .hint(
                deck.tempoSemitones == 0
                    ? "Key \(key): neighbouring codes mix well. Click to shift the key or match another deck."
                    : "Key \(key), moved \(String(format: "%+d", deck.tempoSemitones)) semitones by the tempo (keylock is off). Click to shift it or match another deck.")
        }
    }
}

/// The keyboard keys of a deck, for help bubbles. Empty when the keyboard plays another deck.
struct DeckKeys {
    /// Whether the left hand plays this deck (A or C).
    let left: Bool
    /// Whether the keyboard plays this deck.
    let on: Bool

    private func key(_ left: String, _ right: String) -> String { on ? " (key \(self.left ? left : right))" : "" }
    var cue: String { key("Q", "I") }
    var play: String { key("W", "O") }
    var sync: String { key("E", "P") }
    var loop: String { key("R", "U") }
    var slower: String { key("A", "K") }
    var faster: String { key("S", "L") }
    var voice: String { key("D", "J") }
    /// Keys for the first four hot cues only.
    func cue(_ slot: Int) -> String {
        guard (0..<4).contains(slot) else { return "" }
        return key(["1", "2", "3", "4"][slot], ["7", "8", "9", "0"][slot])
    }
}

extension AppModel {
    func keys(of deck: Deck) -> DeckKeys { DeckKeys(left: deck.index % 2 == 0, on: hasKeys(deck)) }
}

extension PadMode {
    /// What the pads do in this mode, for help bubbles.
    var hint: String {
        switch self {
        case .cues: "Hot cues: saved spots in the track to jump to."
        case .loops: "Loops: repeat a stretch of ¼ to 32 beats."
        case .jumps: "Jump: skip back or ahead by 1 to 32 beats."
        case .perform: "Perform: loop rolls, reverse, brake and spin back."
        case .slicer: "Slicer: hold a pad to repeat one beat of the two bars playing now."
        case .grid: "Grid: fix the beat markers by ear and eye. Every change can be undone."
        }
    }
}

@MainActor func syncHint(_ deck: Deck, _ keys: DeckKeys) -> String {
    guard deck.isSynced else {
        return "Sync: match this deck's tempo and beat to the leading deck\(keys.sync). ⇧-click also lines up the phrases."
    }
    return deck.isLeader
        ? "Sync on, and this deck leads: the other synced decks follow it. Click to switch off\(keys.sync)."
        : "Sync on: this deck follows the tempo and beat of the leading deck. Click to switch off\(keys.sync)."
}

@MainActor func bpmHint(_ deck: Deck) -> String? {
    guard deck.isLoaded else { return nil }
    return deck.bpm > 0
        ? "Beats per minute, as it plays now. Right-click to analyse the track again."
        : deck.isAnalyzing ? "Listening for the beat. The BPM shows in a moment."
        : "No beat found yet. Right-click to analyse the track again."
}

/// The help of the record of a deck.
@MainActor func platterHint(_ deck: Deck) -> String {
    deck.isLoaded
        ? "The record: drag around it to scratch, or to nudge the beat. With Slip on the song runs on underneath."
        : "Drop a track here, or double-click one in the library."
}

extension View {
    /// A control waiting for the next phrase blinks, with the bars still to go.
    func waits(_ bars: Int?) -> some View {
        overlay(alignment: .topTrailing) {
            if let bars {
                TimelineView(.periodic(from: .now, by: 0.25)) { t in
                    let on = Int(t.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
                    Text("\(bars)")
                        .font(.system(size: 9, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 4).frame(minWidth: 14, minHeight: 14)
                        .background(Color.white.opacity(on ? 1 : 0.55), in: .capsule)
                        .offset(x: 4, y: -4)
                }
                .allowsHitTesting(false)
                .accessibilityLabel("Waits for the next phrase, \(bars) \(bars == 1 ? "bar" : "bars")")
            }
        }
    }
}
