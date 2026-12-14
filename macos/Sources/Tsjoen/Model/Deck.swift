import AppKit
import SwiftUI
import TsjoenC
import TsjoenCore
import TsjoenDesign
import TsjoenRender

enum PadMode: String, CaseIterable, Identifiable {
    case cues = "Cues"
    case loops = "Loops"
    case jumps = "Jump"
    case perform = "Perform"
    case slicer = "Slicer"
    case grid = "Grid"
    var id: String { rawValue }
}

/// How waveforms are coloured.
enum WaveColors: String, CaseIterable, Identifiable {
    /// In the colours of the deck, so A and B never look alike.
    case deck = "Deck Colours"
    /// Red lows, green mids, blue highs: what the sound is made of, on every deck.
    case spectrum = "Spectrum"
    /// White, brighter where it is louder.
    case mono = "White"
    var id: String { rawValue }
    @MainActor static var current: WaveColors { WaveColors(rawValue: UserDefaults.standard.string(forKey: "waveColors") ?? "") ?? .deck }
}

/// One deck as the interface sees it. Settings go to the engine when they change; what the
/// engine does comes back through `update`, which only touches values that changed.
@MainActor @Observable
final class Deck {
    let index: Int
    /// The colours of this deck, as the DJ chose them.
    var ink: DeckInk { DeckInk.decks[index] }
    @ObservationIgnored let scene: DeckScene
    @ObservationIgnored var player: Player?
    private var id: UInt8 { UInt8(index) }

    // What is loaded
    private(set) var track: Track?
    private(set) var details: TrackDetails?
    private(set) var artwork: NSImage?
    /// Working file that is playing, so it is not cleaned up.
    @ObservationIgnored var pcm: URL?
    var isPreparing = false
    var isAnalyzing = false
    /// The voice is being taken out of the music right now.
    var isSeparating = false
    /// The drums and the bass are being taken out of the music right now.
    var isSplittingDrumsBass = false
    var padMode = PadMode.cues
    /// The part of the track under the mouse in the overview, at a share of its width.
    var hoveredPart: (at: CGFloat, part: TrackSection)? {
        didSet { scene.highlight = hoveredPart.flatMap { h in details?.sections.firstIndex(of: h.part) } }
    }

    // What the engine reports
    private(set) var isPlaying = false
    private(set) var isSynced = false
    private(set) var isLeader = false
    private(set) var isLooping = false
    /// The song runs on underneath a roll, scratch or reverse.
    private(set) var isSlipping = false
    /// The voice can be switched at the playhead.
    private(set) var hasVoice = false
    /// The drums and the bass can be switched at the playhead.
    private(set) var hasDrumsBass = false
    private(set) var loopBeats: Double?
    /// Where the running loop starts, in source samples.
    private(set) var loopStart: Double?
    private(set) var bpm = 0.0
    private(set) var rate = 1.0
    private(set) var remaining = 0
    private(set) var elapsed = 0
    private(set) var isEnding = false
    /// For example "Drop in 12 bars".
    private(set) var upcoming: (title: String, bars: Int)?
    private(set) var section: SectionType?
    @ObservationIgnored private(set) var playedSeconds = 0.0

    // Settings
    static let tempoRanges: [Float] = [0.06, 0.08, 0.16, 0.5]
    /// The range picked in the menu. Sync can need more; see `tempoRange`.
    var chosenRange: Float = 0.08 { didSet { tempoRange = Self.range(chosenRange, fitting: tempo) } }
    /// How far the tempo fader reaches either way. It widens when the tempo would not fit, and goes back with the next track.
    private(set) var tempoRange: Float = 0.08
    /// Speed as a ratio: 1 is the original.
    var tempo: Float = 1 {
        didSet {
            guard tempo != oldValue else { return }
            let fitting = Self.range(tempoRange, fitting: tempo)
            if fitting != tempoRange { tempoRange = fitting }
            if !applying { player?.tempo(deck: id, ratio: Double(tempo)) }
        }
    }
    var keylock = true { didSet { if !applying { player?.keylock(deck: id, on: keylock) } } }
    var music = true { didSet { if !applying, music != oldValue { sendStems() } } }
    var voice = true { didSet { if !applying, voice != oldValue { sendStems() } } }
    var drums = true { didSet { if !applying, drums != oldValue { sendDrumsBass() } } }
    var bass = true { didSet { if !applying, bass != oldValue { sendDrumsBass() } } }
    /// How loud each part is while it is on, 0 to 1: the switches above take a part out, these
    /// turn it down part of the way.
    var musicLevel: Float = 1 { didSet { if !applying, musicLevel != oldValue { sendStems() } } }
    var voiceLevel: Float = 1 { didSet { if !applying, voiceLevel != oldValue { sendStems() } } }
    var drumsLevel: Float = 1 { didSet { if !applying, drumsLevel != oldValue { sendDrumsBass() } } }
    var bassLevel: Float = 1 { didSet { if !applying, bassLevel != oldValue { sendDrumsBass() } } }
    var slip = false { didSet { if !applying { player?.slip(deck: id, on: slip) } } }
    /// Semitones up or down.
    var keyShift = 0 { didSet { if keyShift != oldValue, !applying { player?.keyShift(deck: id, semitones: Float(keyShift)) } } }
    var trim: Float = 0 { didSet { if !applying { player?.trim(deck: id, db: trim) } } }
    /// EQ knobs from -1 (kill) to 1 (+6 dB).
    var low: Float = 0 { didSet { sendEq() } }
    var mid: Float = 0 { didSet { sendEq() } }
    var high: Float = 0 { didSet { sendEq() } }
    var filter: Float = 0 { didSet { if !applying { player?.filter(deck: id, amount: filter) } } }
    var colorFx = ColorFxKind.filter { didSet { if !applying, colorFx != oldValue { player?.colorFx(deck: id, kind: colorFx.rawValue) } } }
    var fader: Float = 1 { didSet { if !applying { player?.fader(deck: id, level: fader) } } }
    var pfl = false { didSet { if !applying { player?.pfl(deck: id, on: pfl) } } }
    @ObservationIgnored private var applying = false

    /// The waveform colours of a deck in a style.
    static func palette(_ ink: DeckInk, _ style: WaveColors) -> DeckScene.Palette {
        switch style {
        case .deck: .init(low: ink.low.linear, mid: ink.mid.linear, high: ink.high.linear, accent: ink.accent.linear)
        case .spectrum: .init(low: Ink.rgb(0xF23A3A).linear, mid: Ink.rgb(0x46D66A).linear, high: Ink.rgb(0x4A8CFF).linear, accent: ink.accent.linear)
        case .mono: .init(low: Ink.rgb(0x9AA0AC).linear, mid: Ink.rgb(0xD5D9E0).linear, high: Ink.rgb(0xFFFFFF).linear, accent: ink.accent.linear)
        }
    }

    func recolor(_ style: WaveColors) {
        scene.palette = Self.palette(ink, style)
        if artwork == nil { scene.glow = ink.accent.linear }
    }

    init(index: Int) {
        self.index = index
        scene = DeckScene(
            index: index,
            palette: Self.palette(DeckInk.decks[index], WaveColors.current))
    }

    var isLoaded: Bool { track != nil }
    var hotCues: [Double?] { details?.hotCues ?? Array(repeating: nil, count: 8) }
    /// For each hot cue, the beats of the loop it starts, if it starts one.
    var hotLoops: [Double?] { details?.hotLoops ?? Array(repeating: nil, count: 8) }
    var sampleRate: Double { details?.grid?.sampleRate ?? current.sample_rate }
    /// Length of the loaded track in source samples.
    var length: Double { current.length }
    @ObservationIgnored private var current = TsjDeck()
    @ObservationIgnored private var position = 0.0

    // MARK: Loading

    func show(_ track: Track, _ details: TrackDetails) {
        playsWhenReady = false
        if self.track?.id != track.id { forgetGridEdits() }
        tempoRange = Self.range(chosenRange, fitting: tempo)
        self.track = track
        artwork = nil
        playedSeconds = 0
        keyShift = 0
        // A new track starts whole; the engine does the same.
        applying = true
        (music, voice, isSeparating) = (true, true, false)
        (drums, bass, isSplittingDrumsBass) = (true, true, false)
        (musicLevel, voiceLevel, drumsLevel, bassLevel) = (1, 1, 1, 1)
        applying = false
        if heardVocals?.track != track.id { heardVocals = nil }
        scene.waveform = nil
        scene.stems = nil
        scene.artwork = nil
        scene.glow = ink.accent.linear
        apply(details)
    }

    func clear() {
        forgetGridEdits()
        playsWhenReady = false
        track = nil
        details = nil
        artwork = nil
        pcm = nil
        scene.waveform = nil
        scene.stems = nil
        scene.artwork = nil
        scene.beats = nil
        scene.sections = []
        scene.hotCues = []
    }

    func refresh(_ track: Track) { if track.id == self.track?.id { self.track = track } }

    func apply(_ details: TrackDetails) {
        self.details = details
        scene.beats = details.grid.flatMap { g in
            BeatMap(sampleRate: g.sampleRate, points: g.points.map { .init(sample: $0.sample, beat: $0.beat) }, lastBpm: g.lastBpm)
        }
        scene.sections = details.sections.map { .init(start: $0.start, end: $0.end, color: $0.kind.color.linear) }
        scene.hotCues = zip(details.hotCues, CueInk.colors).compactMap { cue, color in cue.map { ($0, color.linear) } }
    }

    /// `label` is for tracks without a picture: it goes on the record instead of the image.
    func show(artwork image: NSImage?, label: CGImage?) {
        artwork = image
        guard let cg = label ?? image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        scene.hasPlainLabel = label != nil
        scene.artwork = Gpu.shared?.texture(from: cg)
        // Mostly the artwork, with enough of the deck's own colour to keep A and B apart.
        if let color = cg.dominantColor { scene.glow = Color(nsColor: color).linear * 0.6 + ink.accent.linear * 0.4 }
    }

    // MARK: Actions

    /// Play pressed while the track is still on its way; it starts as soon as the engine has it.
    var playsWhenReady = false

    /// Playing only for now: a cue held down, a brake or a spin-back. Play keeps it going.
    private(set) var stopsSoon = false

    /// Whether Play/Pause would pause: not while the deck only plays for now.
    var pauses: Bool { isPlaying && !stopsSoon }

    func togglePlay() {
        if isPreparing {
            playsWhenReady.toggle()
            return
        }
        player?.play(deck: id, on: !pauses)
    }
    /// The engine still has the track before this one, or nothing: what it reports is not about this track.
    private var isElsewhere: Bool { isPreparing || current.track_id != track?.id ?? 0 }

    func cue(_ pressed: Bool) {
        if pressed, isPreparing { return }
        player?.cue(deck: id, pressed: pressed)
    }
    func toggleSync() { player?.sync(deck: id, on: !isSynced) }
    /// Nudges held at the same time, by where they come from (keys, screen, controller, jog), so
    /// letting go of one keeps the others; the engine gets their sum.
    @ObservationIgnored private var bends: [String: Double] = [:]

    /// Nudges the speed by `amount` (0.03 is 3 % faster) while held; 0 lets go of this source's nudge.
    func bend(_ amount: Double, from source: String = "screen") {
        bends[source] = amount == 0 ? nil : amount
        player?.bend(deck: id, amount: max(-0.1, min(0.1, bends.values.reduce(0, +))))
    }
    func seek(_ sample: Double) { player?.seek(deck: id, sample: sample) }
    func jump(_ beats: Double) { player?.beatJump(deck: id, beats: beats) }
    func scratch(_ moved: Double?) { player?.scratch(deck: id, moved: moved) }

    func loop(_ beats: Double) {
        let active = isLooping && loopBeats.map { abs($0 - beats) < 0.01 } == true
        player?.setLoop(deck: id, beats: active ? nil : beats)
    }

    /// Stops the loop, or starts one of four beats.
    func toggleLoop() { player?.setLoop(deck: id, beats: isLooping ? nil : 4) }
    /// A short loop that gives the song its time back.
    func roll(_ beats: Double?) { player?.loopRoll(deck: id, beats: beats) }
    /// Holds beat `slice` (0 to 7) of the two bars playing now; `nil` lets go.
    func slice(_ slice: Int?) { player?.slice(deck: id, slice: slice.map(UInt8.init)) }
    func move(_ motion: RecordMotion?) { player?.motion(deck: id, motion: motion) }

    /// Key as heard, including the shift.
    var heardKey: String? { track?.keyCode.map { KeyWheel.shifted($0, by: keyShift + tempoSemitones) } }

    /// How far the tempo moves the key: nothing with keylock, otherwise the pitch goes with the speed.
    var tempoSemitones: Int { keylock ? 0 : KeyWheel.semitones(rate: rate) }

    /// Beat of this track right now; `nil` without a grid.
    var currentBeat: Double? { isLoaded ? scene.beats?.beat(at: position) : nil }
    var lastBeat: Double? { current.length > 0 ? scene.beats?.beat(at: current.length) : nil }

    /// Where a transition out of this track should start: its outro, or 24 bars before the end.
    var mixOutBeat: Double? {
        guard let beats = scene.beats, let last = lastBeat else { return nil }
        let outro = details?.sections.last { $0.kind == .drop }.map { beats.beat(at: $0.end) }
        let late = last - 24 * 4
        return min(outro ?? late, last - 8 * 4).rounded(.down)
    }

    // MARK: Singing

    /// The voice of the whole track can be switched.
    var isVoiceReady: Bool { hasVoice && !isSeparating }

    /// Where somebody sings, measured on the separated voice of the track that is loaded.
    var heardVocals: (track: Int64, ranges: [TimeRange])?

    /// Where somebody sings, in seconds of the track: measured on the separated voice when it is
    /// there, otherwise the guess of the analysis, which can miss quiet or effected singing.
    var vocals: [TimeRange]? {
        if let heard = heardVocals, heard.track == track?.id { return heard.ranges }
        return details?.vocals
    }

    /// When somebody sings, in beats of this track; `nil` without a grid.
    var phrases: [ClosedRange<Double>]? {
        guard let beats = scene.beats, let vocals else { return nil }
        return vocals.filter { $0.end > $0.start }.map { beats.beat(at: $0.start * sampleRate)...beats.beat(at: $0.end * sampleRate) }
    }

    /// When somebody sings, in seconds of this track counted from the playhead.
    var seconds: [ClosedRange<Double>]? {
        guard sampleRate > 0 else { return nil }
        let now = position / sampleRate
        return vocals?.filter { $0.end > $0.start }.map { $0.start - now...$0.end - now }
    }

    /// How fast this track has to run to follow another one, also at half or double time.
    func speed(toMatch other: Deck) -> Double? {
        guard let own = track?.bpm, own > 0, other.bpm > 0 else { return nil }
        return [0.5, 1, 2].map { other.bpm * $0 / own }.min { abs(log($0)) < abs(log($1)) }
    }

    // MARK: Beatgrid

    @ObservationIgnored private var tap = TapTempo()

    /// Told when an edit here changed the track as the library has it.
    @ObservationIgnored var onEdited: ((Track) -> Void)?
    /// Tells the DJ, in words, that an edit plays now but was not saved.
    @ObservationIgnored var onProblem: ((String) -> Void)?

    /// Saves one edit to the library; says so when it fails. The edit plays either way.
    private func save(_ what: String, _ change: () throws -> Void) {
        do { try change() } catch { onProblem?("\(what) works for now but was not saved, so it is gone when the track loads again. \(error.plain)") }
    }

    /// Grid changes of the track on this deck, for the Undo pad. A new track starts afresh.
    @ObservationIgnored private let gridUndo = UndoManager()
    private(set) var canUndoGrid = false

    /// Changes the grid, keeps it for good and makes the change undoable.
    func editGrid(_ name: String, library: Library?, _ change: (BeatGrid, Double) -> BeatGrid) {
        guard let track, let details, !isElsewhere else { return }
        // Without a grid, start from the tempo the engine counts at, from the playhead.
        let old = details.grid
        let base = old ?? BeatGrid(sampleRate: current.sample_rate, points: [GridPoint(sample: position, beat: 0)], lastBpm: bpmWithoutGrid())
        guard base.sampleRate > 0, setGrid(change(base, position), of: track.id, library: library) else { return }
        remember(old, of: track.id, name: name, library: library)
    }

    private func forgetGridEdits() {
        gridUndo.removeAllActions()
        canUndoGrid = false
    }

    func undoGrid() {
        if gridUndo.canUndo { gridUndo.undo() }
        canUndoGrid = gridUndo.canUndo
    }

    /// Undo puts `grid` back on track `id`, and only on that track.
    private func remember(_ grid: BeatGrid?, of id: Int64, name: String, library: Library?) {
        gridUndo.registerUndo(withTarget: self) { deck in
            MainActor.assumeIsolated { deck.restoreGrid(grid, of: id, name: name, library: library) }
        }
        gridUndo.setActionName(name)
        canUndoGrid = gridUndo.canUndo
    }

    private func restoreGrid(_ grid: BeatGrid?, of id: Int64, name: String, library: Library?) {
        guard track?.id == id, var next = details else { return }
        let now = next.grid
        if let grid {
            guard setGrid(grid, of: id, library: library) else { return }
        } else {
            // The track had no grid before the first edit.
            save("The beat grid") { try library?.clearGrid(id: id) }
            next.grid = nil
            apply(next)
            player?.setGrid(deck: self.id, trackId: id, grid: nil, autoGainDb: next.autoGainDb)
            if let fresh = try? library?.track(id: id) {
                refresh(fresh)
                onEdited?(fresh)
            }
        }
        remember(now, of: id, name: name, library: library)
    }

    @discardableResult
    private func setGrid(_ grid: BeatGrid, of id: Int64, library: Library?) -> Bool {
        guard track?.id == id, var next = details, (20...400).contains(grid.averageBpm) else { return false }
        save("The beat grid") { try library?.setGrid(id: id, grid: grid, bpm: grid.averageBpm) }
        next.grid = grid
        apply(next)
        player?.setGrid(deck: self.id, trackId: id, grid: grid, autoGainDb: next.autoGainDb)
        if let fresh = try? library?.track(id: id) {
            refresh(fresh)
            onEdited?(fresh)
        }
        return true
    }

    /// Tap along; from the fourth tap on the grid follows. The beat nearest the tap moves onto it,
    /// and the bars keep their numbers, so loops and phrases stay where they were.
    func tapTempo(library: Library?) {
        guard let heard = tap.tap(ProcessInfo.processInfo.systemUptime) else { return }
        let bpm = (heard / max(rate, 0.1) * 10).rounded() / 10
        editGrid("Tap Tempo", library: library) { $0.constant(bpm: bpm, around: $1).aligned(at: $1) }
    }

    func scaleLoop(_ factor: Double) { player?.scaleLoop(deck: id, factor: factor) }

    /// Plays a hot cue, or sets it when the slot is empty: at the playhead, or, while a loop runs
    /// on a track with a beat grid, as that loop.
    func hotCue(_ slot: Int, quantize: Bool, library: Library?) {
        guard hotCues.indices.contains(slot), !isElsewhere else { return }
        if hotCues[slot] != nil {
            player?.hotCue(deck: id, slot: UInt8(slot))
        } else if isLooping, let start = loopStart, let beats = loopBeats, scene.beats != nil {
            setHotCue(slot, max(start, 0), loop: beats, library: library)
        } else {
            var sample = position
            if quantize, let beats = scene.beats { sample = beats.sample(at: beats.beat(at: sample).rounded()) }
            setHotCue(slot, max(sample, 0), library: library)
        }
    }

    /// Sets or clears a hot cue; with `loop` it starts a loop of that many beats.
    func setHotCue(_ slot: Int, _ sample: Double?, loop: Double? = nil, library: Library?) {
        guard let track, var next = details, next.hotCues.indices.contains(slot) else { return }
        next.hotCues[slot] = sample
        if next.hotLoops.indices.contains(slot) { next.hotLoops[slot] = sample == nil ? nil : loop }
        apply(next)
        player?.setHotCue(deck: id, slot: UInt8(slot), sample: sample, loopBeats: loop)
        let what = sample == nil ? "Clearing hot cue \(slot + 1)" : loop == nil ? "Hot cue \(slot + 1)" : "Saving the loop on hot cue \(slot + 1)"
        save(what) { try library?.setCue(id: track.id, slot: UInt8(slot), sample: sample, loopBeats: loop) }
    }

    private func sendStems() { player?.stems(deck: id, music: music ? musicLevel : 0, voice: voice ? voiceLevel : 0) }

    /// Voice and music can be switched once the voice is separated; one that is off can always come back.
    var canSwitchStems: Bool { hasVoice || !voice || !music }

    func toggleVoice() { if canSwitchStems { voice.toggle() } }

    func toggleMusic() { if canSwitchStems { music.toggle() } }

    private func sendDrumsBass() { player?.drumsBass(deck: id, drums: drums ? drumsLevel : 0, bass: bass ? bassLevel : 0) }

    /// Drums and bass can be switched once they are separated; one that is off can always come back.
    var canSwitchDrumsBass: Bool { hasDrumsBass || !drums || !bass }

    func toggleDrums() { if canSwitchDrumsBass { drums.toggle() } }

    func toggleBass() { if canSwitchDrumsBass { bass.toggle() } }

    private func sendEq() {
        guard !applying else { return }
        player?.eq(deck: id, low: Self.gain(low), mid: Self.gain(mid), high: Self.gain(high))
    }

    /// The smallest range of at least `range` that reaches `tempo`, or the widest there is.
    static func range(_ range: Float, fitting tempo: Float) -> Float {
        // The margin keeps rounding at the very end of the fader from widening it.
        tempoRanges.first { $0 >= range && abs(tempo - 1) <= $0 + 0.0005 } ?? tempoRanges.last ?? range
    }

    /// Knob to linear gain: silent fully left, 1 in the middle, 2 (+6 dB) fully right.
    static func gain(_ knob: Float) -> Float { knob < 0 ? pow(1 + knob, 1.6) : 1 + knob }
    static func knob(_ gain: Float) -> Float { gain < 1 ? pow(max(gain, 0), 1 / 1.6) - 1 : min(gain - 1, 1) }

    /// Takes over settings from the engine, after an app restart.
    func adopt(_ s: DeckSettings) {
        applying = true
        defer { applying = false }
        tempo = Float(s.tempo)
        keylock = s.keylock
        slip = s.slip
        // A part that is down part of the way is on, at that level.
        (music, voice) = (s.music > 0.001, s.voice > 0.001)
        (drums, bass) = (s.drums > 0.001, s.bass > 0.001)
        (musicLevel, voiceLevel) = (s.music > 0.001 ? min(s.music, 1) : 1, s.voice > 0.001 ? min(s.voice, 1) : 1)
        (drumsLevel, bassLevel) = (s.drums > 0.001 ? min(s.drums, 1) : 1, s.bass > 0.001 ? min(s.bass, 1) : 1)
        keyShift = Int(s.keyShift)
        trim = s.trimDb
        (low, mid, high) = (Self.knob(s.low), Self.knob(s.mid), Self.knob(s.high))
        filter = s.filter
        colorFx = ColorFxKind(rawValue: s.colorFx) ?? .filter
        fader = s.fader
        pfl = s.pfl
    }

    // MARK: Engine state

    func update(_ frame: Frame) {
        scene.advance(frame)
        let d = frame.deck(index)
        current = d
        guard let track, d.track_id == track.id, d.sample_rate > 0 else {
            set(\.isPlaying, false)
            set(\.isLooping, false)
            set(\.isEnding, false)
            set(\.hasVoice, false)
            set(\.hasDrumsBass, false)
            return
        }
        position = frame.position(index)
        let on = { (flag: Int) in d.flags & UInt64(flag) != 0 }
        set(\.isPlaying, on(TSJ_PLAYING))
        set(\.stopsSoon, on(TSJ_STOPS_SOON))
        let wasSynced = isSynced
        set(\.isSynced, on(TSJ_SYNCED))
        // Sync off keeps the speed sync had, without its small corrections: the fader shows
        // exactly that, so touching it later does not jump.
        if wasSynced, !isSynced, d.rate.isFinite, d.rate > 0, abs(Double(tempo) - d.rate) > 0.00001 {
            applying = true
            tempo = Float(d.rate)
            applying = false
        }
        set(\.isLeader, on(TSJ_LEADER))
        set(\.isLooping, on(TSJ_LOOPING))
        set(\.isSlipping, on(TSJ_GHOST))
        set(\.hasVoice, on(TSJ_VOCALS))
        set(\.hasDrumsBass, on(TSJ_DRUMS_BASS))
        // Like the engine: music and voice count once the voice is there, drums and bass once they are.
        let level = { (on: Bool, amount: Float, ready: Bool) -> Float in !ready ? 1 : on ? amount : 0 }
        scene.parts = [level(music, musicLevel, hasVoice), level(voice, voiceLevel, hasVoice), level(drums, drumsLevel, hasDrumsBass), level(bass, bassLevel, hasDrumsBass)]
        set(\.bpm, (d.bpm * 100).rounded() / 100)
        set(\.rate, (d.rate * 10_000).rounded() / 10_000)
        let left = (d.length - position) / d.sample_rate / max(d.rate, 0.1)
        set(\.remaining, left.rounded(.up).wholeOrZero)
        set(\.elapsed, (position / d.sample_rate).wholeOrZero)
        set(\.isEnding, isPlaying && left < 30 && !isLooping)
        if isPlaying { playedSeconds += frame.delta }
        if isSynced, !isLeader, abs(Double(tempo) - d.rate) > 0.0001 {
            // The fader shows the speed sync has chosen, so nothing jumps when sync goes off. The
            // leading deck sets the speed for the others with its own fader.
            applying = true
            tempo = Float(d.rate)
            applying = false
        }
        set(\.loopStart, isLooping ? d.loop_start : nil)
        if isLooping, let beats = scene.beats {
            let length = beats.beat(at: d.loop_end) - beats.beat(at: d.loop_start)
            set(\.loopBeats, (length * 64).rounded() / 64)
        } else if isLooping, d.sample_rate > 0 {
            // Without a grid the engine counts beats at a fixed tempo.
            let length = (d.loop_end - d.loop_start) / (d.sample_rate * 60 / bpmWithoutGrid())
            set(\.loopBeats, (length * 64).rounded() / 64)
        } else {
            set(\.loopBeats, nil)
        }
        updateStructure()
    }

    private func updateStructure() {
        let sections = details?.sections ?? []
        let now = sections.first { $0.start <= position && position < $0.end }
        set(\.section, now?.kind)
        guard let beats = scene.beats, let next = sections.first(where: { $0.start > position + 1 }) else {
            if upcoming != nil { upcoming = nil }
            return
        }
        let bars = ((beats.beat(at: next.start) - beats.beat(at: position)) / 4).rounded(.up).wholeOrZero
        if upcoming?.bars != bars || upcoming?.title != next.kind.title { upcoming = (next.kind.title, bars) }
    }

    private func set<T: Equatable>(_ path: ReferenceWritableKeyPath<Deck, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }
}

extension SectionType {
    var title: String {
        switch self {
        case .intro: "Intro"
        case .verse: "Groove"
        case .build: "Build"
        case .drop: "Drop"
        case .break: "Break"
        case .outro: "Outro"
        }
    }
    var color: Color {
        switch self {
        case .intro: Ink.rgb(0x7C8A9E)
        case .verse: Ink.rgb(0x4FC3A1)
        case .build: Ink.rgb(0xF5C04A)
        case .drop: Ink.rgb(0xFF4F6D)
        case .break: Ink.rgb(0x8C7BFF)
        case .outro: Ink.rgb(0x5C6675)
        }
    }
}

extension Color {
    /// For the shaders: linear Display P3 with premultiplied alpha.
    var linear: LinearColor {
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
            let c = NSColor(self).cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components, c.count == 4
        else { return LinearColor(1, 1, 1, 1) }
        let a = Float(c[3])
        return LinearColor(Float(c[0]) * a, Float(c[1]) * a, Float(c[2]) * a, a)
    }
}

extension CGImage {
    /// The most colourful common colour, bright enough to light a room.
    var dominantColor: NSColor? {
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.draw(self, in: CGRect(x: 0, y: 0, width: side, height: side))
        var weights = [Double](repeating: 0, count: 24)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let c = NSColor(srgbRed: Double(pixels[i]) / 255, green: Double(pixels[i + 1]) / 255, blue: Double(pixels[i + 2]) / 255, alpha: 1)
            weights[min(Int(c.hueComponent * 24), 23)] += c.saturationComponent * c.brightnessComponent
        }
        guard let best = weights.indices.max(by: { weights[$0] < weights[$1] }), weights[best] > 6 else { return nil }
        return NSColor(colorSpace: .sRGB, hue: (Double(best) + 0.5) / 24, saturation: 0.72, brightness: 1, alpha: 1)
    }
}
