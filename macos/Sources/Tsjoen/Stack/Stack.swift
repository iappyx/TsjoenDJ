// Stack: everything of it lives in this folder, plus `TsjoenDesign/StackInk.swift` and the lines
// marked "Stack" elsewhere.
import AppKit
import Foundation
import Observation
import SwiftUI
import TsjoenC
import TsjoenCore
import TsjoenDesign

/// Loops caught from the decks and the microphone, layered into something new on a clock of
/// their own, under the decks of the Stack layout, and handed back to a deck afterwards.
@MainActor @Observable
final class Stack {
    /// What a layer is made of.
    enum Part: String, CaseIterable, Identifiable {
        case whole = "All", drums = "Drums", bass = "Bass", voice = "Voice", music = "Music", mic = "Mic", bounce = "Bounce"
        var id: String { rawValue }

        var ink: Color { StackInk.part(rawValue) }

        var cut: StackPart? {
            switch self {
            case .whole: .whole
            case .drums: .drums
            case .bass: .bass
            case .voice: .voice
            case .music: .music
            case .mic, .bounce: nil
            }
        }

        /// The step of a handover in which a deck takes this part over from the stack.
        var handoverStep: Int {
            switch self {
            case .drums, .mic: 1
            case .bass: 2
            case .voice: 3
            case .whole, .music, .bounce: 4
            }
        }
    }

    struct Layer: Identifiable {
        let id = UUID()
        let part: Part
        /// For example "A · Night Drive".
        let source: String
        let bars: Int
        /// Stack beats at which its first frame plays, and from which it is heard.
        let anchor: Double
        let from: Double
        /// Key on the wheel where it was caught, such as "8A".
        let key: String?
        var on = true
        /// Stack beat of the bar on which a switch lands, while it waits for it.
        var switchAt: Double?
        var level: Float = 1
        /// Share of the loop that repeats: 1, ½, ¼, ⅛.
        var span = 1.0
        var reverse = false
        var semitones = 0
        var filter: Float = 0
        /// 0 echo, 1 roll.
        var effect: Int?
        /// The slice each step plays, -1 silent; nil plays the loop as it is.
        var pattern: [Int]?
        /// Loudest sample per bin, 0 to 1, to draw it; empty for the microphone and bounces.
        var peaks: [Float] = []
        var pcm: URL?
        /// The deck and the track this part was lifted off, to give it back when the loop goes.
        var lifted: (deck: Int, track: Int64)?

        init(part: Part, source: String, bars: Int, anchor: Double, from: Double, key: String?, pcm: URL? = nil) {
            (self.part, self.source, self.bars, self.anchor, self.from, self.key, self.pcm) = (part, source, bars, anchor, from, key, pcm)
        }

        var name: String { part == .whole ? "All" : part.rawValue }
        var heardKey: String? { key.map { KeyWheel.shifted($0, by: semitones) } }
    }

    /// A deck taking over from the stack, one part at a time.
    struct Handover {
        let deck: Int
        /// Stack beat at which the deck starts.
        let start: Double
        /// Where the crossfader was.
        let from: Float
        /// Parts switched off on the deck for the handover, which it takes over step by step.
        let drumsBass: Bool, voice: Bool
        /// Where the handover last put the crossfader; once the DJ moves it, it is left alone.
        var steered: Float?
        var manual = false
        /// Steps of 4 bars: drums, bass, voice, then the stack fades out.
        static let beatsPerStep = 16.0
        static let steps = 4.0
    }

    /// Ways to switch many layers at once, on the next bar.
    enum Scene: String, CaseIterable, Identifiable {
        case build = "Build", drop = "Drop", breakdown = "Break", outro = "Outro"
        var id: String { rawValue }
        var detail: String {
            switch self {
            case .build: "everything on"
            case .drop: "only the voice"
            case .breakdown: "no drums"
            case .outro: "just the bass"
            }
        }
        func keeps(_ part: Part) -> Bool {
            switch self {
            case .build: true
            case .drop: part == .voice || part == .mic
            case .breakdown: part != .drums && part != .whole
            case .outro: part == .bass
            }
        }
    }

    /// Layers the engine has.
    static let slots = 8
    static let catchLengths = [1, 2, 4, 8]

    private(set) var layers: [Layer?] = Array(repeating: nil, count: slots) { didSet { refreshCrossfader() } }
    var bars = 1
    /// Level of the whole stack, 0 to 1: its channel fader in the mixer.
    var level: Float = 1 {
        didSet {
            guard level != oldValue else { return }
            if !applying { player?.stackLevel(level: shown == true ? level : 0) }
            refreshCrossfader()
        }
    }
    /// The layer the drop keeps and the pattern editor shows.
    var selected: Int?
    private(set) var scene: Scene?
    private(set) var dropped = false
    private(set) var handover: Handover?
    private(set) var bouncing: (slot: Int, from: Double)?
    /// Catches on their way, by "deck part", with the stack beat they start on.
    private(set) var catching: [String: Double] = [:]
    private(set) var message: String?
    /// The crossfader runs from A through the stack to B.
    private(set) var isThreeWay = false
    /// The lower half shows the library instead of the stack.
    var showsLibrary = false
    /// A part clicked goes onto a sampler pad instead of a loop.
    var toPads = false
    /// A caught part plays on in its deck as well, instead of lifting off it.
    var keepsParts = !Harness.isActive && UserDefaults.standard.bool(forKey: "stackKeepsParts") {
        didSet { if !Harness.isActive { UserDefaults.standard.set(keepsParts, forKey: "stackKeepsParts") } }
    }
    /// The first of the 8 sampler pads shown under the loops.
    var padRow = 0

    // Read every frame by the views that move; not observed, so the rest is not drawn again.
    @ObservationIgnored private(set) var beat = 0.0
    @ObservationIgnored private(set) var origin = 0.0
    @ObservationIgnored private(set) var bpm = 120.0
    @ObservationIgnored private(set) var peak = 0.0
    private(set) var sounding: UInt64 = 0

    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var applying = false
    /// Whether the Stack layout shows, the only place the stack is heard.
    @ObservationIgnored private var shown: Bool?
    /// The deck to keep heard when the crossfader changes its way of working next.
    @ObservationIgnored private var toward: Int?
    /// The deck caught from last.
    @ObservationIgnored private var caughtFrom: Int?
    /// Where the crossfader was in the Stack layout, and where leaving it put it: back in the
    /// layout with the crossfader untouched, it goes back there.
    @ObservationIgnored private var leftAt: (through: Float, plain: Float)?
    @ObservationIgnored private let folder: URL
    private var player: Player? { model.player }

    init(model: AppModel, folder: URL) {
        self.model = model
        self.folder = folder
        // Loops of an earlier session are of no use any more.
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    // MARK: Every frame

    func update(_ s: TsjSnapshot) {
        beat = s.stack_beat
        origin = s.stack_origin
        bpm = s.stack_bpm > 0 ? s.stack_bpm : 120
        peak = s.stack_peak
        if sounding != s.stack_sounding { sounding = s.stack_sounding }
        for (slot, layer) in layers.enumerated() {
            if let at = layer?.switchAt, beat >= at { layers[slot]?.switchAt = nil }
        }
        if catching.values.contains(where: { beat >= $0 }) { catching = catching.filter { beat < $0.value } }
        if let b = bouncing, beat >= b.from { bounced(b.slot) }
        if let h = handover { steer(h) }
    }

    /// Bar of the stack that plays now, from 0, and the beat in it, 0 to 3.
    var barAndBeat: (bar: Int, beat: Int) {
        let b = beat - origin
        let bar = Int((b / 4).rounded(.down))
        return (bar, Int(b.rounded(.down)) - 4 * bar)
    }

    /// Bars after which every layer is back at its start.
    var cycleBars: Int { max(1, layers.compactMap { $0?.bars }.max() ?? 1) }

    var isEmpty: Bool { layers.allSatisfy { $0 == nil } }

    /// Stack beat of the next bar line.
    private var nextBar: Double { origin + 4 * (((beat - origin) / 4).rounded(.down) + 1) }

    func isCatching(_ layer: Layer) -> Bool { beat < layer.from }

    /// How many layers were caught from a part of a deck.
    func caught(_ deck: Deck, _ part: Part) -> Int {
        layers.compactMap { $0 }.filter { $0.source.hasPrefix("\(deck.ink.letter) ·") && $0.part == part }.count
    }

    // MARK: The crossfader through the stack

    /// The Stack layout came or went. Outside it the stack is silent, since nothing there shows
    /// or controls it; its loops wait for it to come back.
    func layoutChanged(isStack: Bool) {
        guard isStack != shown else { return }
        shown = isStack
        player?.stackLevel(level: isStack ? level : 0)
        refreshCrossfader(layout: true)
    }

    /// Whether the stack can be heard: its layout shows, its fader is up and a loop is on.
    private var audible: Bool { shown == true && level > 0 && layers.contains { $0?.on == true } }

    /// The crossfader runs from A through the stack to B while the stack can be heard; its middle
    /// is never a deck. Otherwise it is the usual one from A to B, so two decks can be mixed. When
    /// that changes the engine glides the decks to their new level. Within the layout the
    /// crossfader stays where the hand left it: the MASH fader or a loop never moves it, except
    /// just far enough out of the middle that a deck heard there keeps its level (with both
    /// heard, the one just caught from). Leaving the layout it moves so the decks heard stay
    /// heard, and coming back it returns to where it was.
    private func refreshCrossfader(layout: Bool = false) {
        let three = audible
        guard three != isThreeWay else { return }
        isThreeWay = three
        let side = toward.map { $0 % 2 }
        toward = nil
        let x = model.crossfader
        let (a, b) = (model.decks[0].isPlaying, model.decks[1].isPlaying)
        player?.stackThreeWay(on: three)
        if three {
            if layout, let left = leftAt, left.plain == x {
                leftAt = nil
                model.crossfader = left.through
                return
            }
            leftAt = nil
            // Usual crossfader: A is heard short of the B end, B short of the A end.
            let (heardA, heardB) = (a && x < 1, b && x > 0)
            let keep = heardA && heardB ? side : heardA ? 0 : heardB ? 1 : nil
            if let keep { model.crossfader = Self.keepingLevel(of: keep, at: x) }
        } else if layout {
            // Through the stack a deck is heard more than 0.05 from the middle. With both decks
            // playing and only the stack heard, the deck caught from last comes in.
            let (heardA, heardB) = (a && x < 0.45, b && x > 0.55)
            let plain: Float =
                heardA ? 0 : heardB ? 1 : a && b ? Float((caughtFrom ?? 0) % 2) : a ? 1 : b ? 0 : 0.5
            model.crossfader = plain
            leftAt = (x, plain)
        }
    }

    /// Where the crossfader through the stack gives the deck on `side` (0 A, 1 B) the level the
    /// usual crossfader gives it at `x`, as near to `x` as that allows; `x` itself when it does
    /// already. The curves are the engine's: usual, a side is full up to the middle; through the
    /// stack, a deck is silent within 0.05 of the middle and full from 0.25 away.
    nonisolated static func keepingLevel(of side: Int, at x: Float) -> Float {
        let usual = min(2 * (side == 0 ? 1 - x : x), 1)
        guard usual > 0 else { return x }
        if side == 0 { return min(x, 0.45 - 0.2 * usual) }
        return max(x, 0.55 + 0.2 * usual)
    }

    // MARK: Catching

    /// Catches the next bars of one part of a deck, onto the first free layer. With `keep` the deck
    /// keeps playing that part; otherwise the part lifts off the deck once it is caught.
    func catchLoop(_ deck: Deck, _ part: Part, keep: Bool = false) {
        message = nil
        guard let slot = layers.firstIndex(where: { $0 == nil }) else {
            return say("All \(Self.slots) layers are full. Take one away with ✕ first.")
        }
        let beats = Double(bars * 4)
        guard let cut = cutFrom(deck, part, beats: beats) else { return }
        // The first loop starts bar 1; the others land on the stack's bars.
        let anchor = isEmpty ? cut.stackStart : origin + 4 * ((cut.stackStart - origin) / 4).rounded()
        let file = folder.appending(path: "\(UUID().uuidString.prefix(8)).pcm")
        let layer = Layer(
            part: part, source: "\(deck.ink.letter) · \(cut.title)", bars: bars, anchor: anchor, from: cut.stackEnd,
            key: deck.heardKey, pcm: file)
        toward = deck.index
        caughtFrom = deck.index
        layers[slot] = layer
        toward = nil
        selected = slot
        catching["\(deck.index) \(part.rawValue)"] = cut.stackEnd
        let lift = !keep && part != .whole
        Task {
            let result = await Self.write(cut, to: file)
            guard layers[slot]?.id == layer.id else { return }
            switch result {
            case .success(let peaks):
                layers[slot]?.peaks = peaks
                player?.stackLayer(slot: UInt8(slot), pcm: file.path, beats: beats, anchor: anchor, from: cut.stackEnd)
                if lift { liftOff(deck, part, for: layer.id, at: cut.stackEnd) }
            case .failure(let e):
                layers[slot] = nil
                catching["\(deck.index) \(part.rawValue)"] = nil
                say(e.plain)
            }
        }
    }

    /// Catches the next beat of a part (the voice: the next two) onto a sampler pad, to tap over the
    /// music.
    func catchHit(_ deck: Deck, _ part: Part) {
        message = nil
        let beats = part == .voice ? 2.0 : 1.0
        guard let cut = cutFrom(deck, part, beats: beats, onBeat: true, fits: false) else { return }
        let target = model.sampler.newCatchFile()
        let name = "\(part == .whole ? "Hit" : part.rawValue) · \(cut.title)"
        catching["\(deck.index) hit"] = cut.stackEnd
        Task {
            let result = await Self.write(cut, to: target.url)
            switch result {
            case .success:
                guard let pad = model.sampler.placeCaught(target.name, name: name, bpm: deck.bpm) else {
                    return say("Every pad of this sampler bank is full. Empty one, or choose another bank.")
                }
                padRow = pad < 8 ? 0 : 8
                if pad >= 8 { say("Caught onto pad \(pad + 1). Pads 1 to 8 are full; empty one of them to put it on a key.") }
            case .failure(let e): say(e.plain)
            }
        }
    }

    /// The microphone, the next bars, onto the first free layer.
    func catchMic() {
        message = nil
        guard model.mic.isOn else { return say("Switch the microphone on first, with Mic in the top bar.") }
        guard let slot = layers.firstIndex(where: { $0 == nil }) else {
            return say("All \(Self.slots) layers are full. Take one away with ✕ first.")
        }
        let beats = Double(bars * 4)
        let anchor = isEmpty ? beat.rounded(.up) : nextBar
        layers[slot] = Layer(part: .mic, source: "your mic", bars: bars, anchor: anchor, from: anchor + beats, key: nil)
        player?.stackMic(slot: UInt8(slot), beats: beats, anchor: anchor)
        selected = slot
    }

    private struct Cut: Sendable {
        let full, voice, drums, bass: String
        let part: StackPart
        let from, to: Double
        let stackStart, stackEnd: Double
        let title: String
        let fit: StackFit?
    }

    /// Where the next bar (or beat) of `part` of a playing deck is, and when the stack gets there.
    /// A loop `fits`: it is cut to the stack's tempo, in the key the deck plays it in.
    private func cutFrom(_ deck: Deck, _ part: Part, beats: Double, onBeat: Bool = false, fits: Bool = true) -> Cut? {
        guard deck.isPlaying, let track = deck.track, let pcm = deck.pcm else {
            say("Deck \(deck.ink.letter) is not playing. Catch from a deck while it plays.")
            return nil
        }
        guard let grid = deck.scene.beats, let now = deck.currentBeat, deck.bpm > 0 else {
            say("\(track.title) has no beat grid yet, so there is no beat to catch.")
            return nil
        }
        guard let stackPart = part.cut else { return nil }
        let ready = part == .whole || (part == .voice ? deck.hasVoice : part == .music ? deck.hasVoice && deck.hasDrumsBass : deck.hasDrumsBass)
        if !ready {
            say("The \(part.rawValue.lowercased()) of \(track.title) is not separated yet. Switch that part off and on on the deck to separate it, or catch All.")
            return nil
        }
        let start = onBeat ? now.rounded(.up) : ((now / 4).rounded(.down) + 1) * 4
        let (from, to) = (grid.sample(at: start), grid.sample(at: start + beats))
        guard to < deck.length else {
            say("\(track.title) ends before that is over.")
            return nil
        }
        // Stack beats until the deck gets there.
        let speed = bpm / deck.bpm
        let w = model.working
        let heard = Float(deck.keyShift) + (deck.keylock ? 0 : Float(12 * log2(max(deck.rate, 0.01))))
        return Cut(
            full: pcm.path, voice: w.voice(of: pcm).path, drums: w.drums(of: pcm).path, bass: w.bass(of: pcm).path, part: stackPart,
            from: from, to: to, stackStart: beat + (start - now) * speed, stackEnd: beat + (start + beats - now) * speed, title: track.title,
            fit: fits ? StackFit(beats: beats, bpm: bpm, semitones: heard) : nil)
    }

    /// Cuts the part into `file` off the main thread; the loudest sample per bin to draw it.
    private nonisolated static func write(_ cut: Cut, to file: URL) async -> Result<[Float], Error> {
        await Task.detached(priority: .userInitiated) {
            Result {
                try stackCut(
                    full: cut.full, voice: cut.voice, drums: cut.drums, bass: cut.bass, part: cut.part,
                    start: UInt64(max(cut.from, 0)), frames: UInt64(max(cut.to - cut.from, 1)), to: file.path, fit: cut.fit)
                return peaks(file)
            }
        }.value
    }

    /// Switches the part off on the deck once the stack has it, so nothing doubles, unless the
    /// loop `id` went meanwhile. The loop remembers it, to give it back when it goes.
    private func liftOff(_ deck: Deck, _ part: Part, for id: UUID, at stackBeat: Double) {
        let wait = max(0, (stackBeat - beat) * 60 / bpm)
        Task {
            try? await Task.sleep(for: .seconds(wait))
            guard let slot = layers.firstIndex(where: { $0?.id == id }), let track = deck.track?.id else { return }
            layers[slot]?.lifted = (deck.index, track)
            switch part {
            case .drums: deck.drums = false
            case .bass: deck.bass = false
            case .voice: deck.voice = false
            case .music: deck.music = false
            default: break
            }
        }
    }

    /// The loudest sample in each of 256 bins of a working file.
    nonisolated static func peaks(_ url: URL) -> [Float] {
        var rate: UInt32 = 0
        var frames: UInt64 = 0
        guard let reader = tsj_pcm_open(url.path, &rate, &frames) else { return [] }
        defer { tsj_pcm_close(reader) }
        guard let samples = tsj_pcm_samples(reader), frames > 0 else { return [] }
        let bins = 256
        return (0..<bins).map { b in
            let (lo, hi) = (Int(frames) * b / bins, max(Int(frames) * (b + 1) / bins, Int(frames) * b / bins + 1))
            var top: Float = 0
            for i in lo..<min(hi, Int(frames)) { top = max(top, abs(samples[2 * i]), abs(samples[2 * i + 1])) }
            return min(top, 1)
        }
    }

    // MARK: Playing with the layers

    private func change(_ slot: Int, _ edit: (inout Layer) -> Void) {
        guard layers.indices.contains(slot), var layer = layers[slot] else { return }
        edit(&layer)
        layers[slot] = layer
    }

    func remove(_ slot: Int) {
        guard layers.indices.contains(slot), let layer = layers[slot] else { return }
        layers[slot] = nil
        player?.stackClear(slot: UInt8(slot))
        if bouncing?.slot == slot { bouncing = nil }
        if selected == slot { selected = layers.lastIndex { $0 != nil } }
        giveBack(layer)
        if let pcm = layer.pcm {
            // The engine lets it fade out first.
            Task {
                try? await Task.sleep(for: .seconds(4))
                try? FileManager.default.removeItem(at: pcm)
            }
        }
    }

    /// The part a loop lifted off its deck goes back on, if the deck still plays that track and no
    /// other loop holds that part.
    private func giveBack(_ layer: Layer) {
        guard let lift = layer.lifted, model.allDecks.indices.contains(lift.deck) else { return }
        let deck = model.allDecks[lift.deck]
        let held = layers.contains { $0?.lifted?.deck == lift.deck && $0?.lifted?.track == lift.track && $0?.part == layer.part }
        guard deck.track?.id == lift.track, !held else { return }
        switch layer.part {
        case .drums: deck.drums = true
        case .bass: deck.bass = true
        case .voice: deck.voice = true
        case .music: deck.music = true
        default: break
        }
    }

    func clear() {
        stopHandover()
        for slot in layers.indices where layers[slot] != nil { remove(slot) }
        if dropped { endDrop(into: nil) }
        bouncing = nil
        scene = nil
        level = 1
    }

    /// Switches a layer on or off on the next bar.
    func toggle(_ slot: Int) {
        guard layers.indices.contains(slot), let l = layers[slot] else { return }
        set(slot, on: !l.on)
        scene = nil
    }

    private func set(_ slot: Int, on: Bool) {
        guard let layer = layers[slot], layer.on != on else { return }
        let at = nextBar
        change(slot) {
            $0.on = on
            $0.switchAt = at
        }
        player?.stackLayerOn(slot: UInt8(slot), on: on)
    }

    /// Only this layer, on the next bar; again, everything.
    func solo(_ slot: Int) {
        let alone = layers.enumerated().allSatisfy { i, l in l == nil || l?.on == (i == slot) }
        for i in layers.indices where layers[i] != nil { set(i, on: alone || i == slot) }
        scene = nil
    }

    func recall(_ s: Scene) {
        for (i, l) in layers.enumerated() { if let l { set(i, on: s.keeps(l.part)) } }
        scene = s
    }

    func setLevel(_ slot: Int, _ v: Float) {
        change(slot) { $0.level = v }
        player?.stackLayerLevel(slot: UInt8(slot), level: v)
    }

    /// Halves (`by` ½) or doubles the part of the loop that repeats, between ⅛ and the whole.
    func span(_ slot: Int, by factor: Double) {
        guard let l = layers[slot] else { return }
        let next = min(1, max(0.125, l.span * factor))
        change(slot) { $0.span = next }
        player?.stackSpan(slot: UInt8(slot), span: next)
    }

    func toggleReverse(_ slot: Int) {
        guard let l = layers[slot] else { return }
        change(slot) { $0.reverse.toggle() }
        player?.stackReverse(slot: UInt8(slot), on: !l.reverse)
    }

    func shiftKey(_ slot: Int, by step: Int) {
        guard let l = layers[slot] else { return }
        let next = max(-6, min(6, l.semitones + step))
        change(slot) { $0.semitones = next }
        player?.stackKey(slot: UInt8(slot), semitones: Float(next))
    }

    /// The key the stack is in: that of its first layer with a key.
    var stackKey: String? { layers.compactMap { $0 }.first { $0.key != nil }?.heardKey }

    /// Whether a layer's key mixes with the stack's key; nil when either is unknown.
    func fits(_ layer: Layer) -> Bool? {
        guard let k = layer.heardKey, let target = stackKey else { return nil }
        return keysMatch(a: k, b: target)
    }

    /// Shifts a layer's key to mix with the stack's key, by the fewest semitones.
    func matchKey(_ slot: Int) {
        guard let l = layers[slot], let key = l.key, let target = stackKey, let shift = KeyWheel.shift(key, toMatch: target) else { return }
        shiftKey(slot, by: shift - l.semitones)
    }

    func setFilter(_ slot: Int, _ v: Float) {
        change(slot) { $0.filter = v }
        player?.stackFilter(slot: UInt8(slot), amount: v)
    }

    func toggleEffect(_ slot: Int, _ kind: Int) {
        guard let l = layers[slot] else { return }
        let next = l.effect == kind ? nil : kind
        change(slot) { $0.effect = next }
        player?.stackEffect(slot: UInt8(slot), kind: next.map(UInt8.init))
    }

    /// The slice each of 16 steps plays, -1 for silence; nil plays the loop as it is.
    func setPattern(_ slot: Int, _ steps: [Int]?) {
        change(slot) { $0.pattern = steps }
        player?.stackPattern(slot: UInt8(slot), steps: steps?.map { Int8(clamping: $0) } ?? [])
    }

    /// The layer that stays during a drop: the chosen one, or the top one.
    private var keeper: Int? { selected.flatMap { layers[$0] != nil ? $0 : nil } ?? layers.lastIndex { $0 != nil } }

    func startDrop() {
        guard let keep = keeper, !dropped else { return }
        dropped = true
        player?.stackDrop(keep: UInt8(keep), into: nil)
    }

    /// Ends the drop on the next bar: everything comes back, or `deck` starts and the stack goes silent.
    func endDrop(into deck: Int?) {
        guard dropped else { return }
        dropped = false
        if let deck, model.allDecks.indices.contains(deck) {
            let d = model.allDecks[deck]
            if !d.isSynced { d.toggleSync() }
            player?.stackDrop(keep: nil, into: UInt8(deck))
            // The engine silences the stack on that bar; the crossfader opens to the deck now,
            // with the stack still heard until then, and the other deck stays out.
            let through = isThreeWay
            applying = true
            level = 0
            applying = false
            if through { model.crossfader = Float(deck % 2) }
        } else {
            player?.stackDrop(keep: nil, into: nil)
        }
    }

    /// Everything that plays now, caught on the next bar into one new loop as long as the longest
    /// layer; the layers it used switch off once it is in.
    func bounce() {
        message = nil
        guard bouncing == nil, !isEmpty else { return }
        guard let slot = layers.firstIndex(where: { $0 == nil }) else {
            return say("All \(Self.slots) layers are full. Take one away with ✕ first.")
        }
        let bars = min(cycleBars, 8)
        let anchor = nextBar
        let beats = Double(bars * 4)
        let used = layers.compactMap { $0 }.filter(\.on).count
        layers[slot] = Layer(part: .bounce, source: "\(used) layers", bars: bars, anchor: anchor, from: anchor + beats, key: stackKey)
        bouncing = (slot, anchor + beats)
        player?.stackBounce(slot: UInt8(slot), beats: beats, anchor: anchor)
    }

    private func bounced(_ slot: Int) {
        bouncing = nil
        for (i, l) in layers.enumerated() where i != slot && l?.on == true { set(i, on: false) }
        selected = slot
    }

    /// The first deck that is loaded and quiet, which a drop or a handover can go into.
    var nextDeck: Int? { model.decks.first { $0.isLoaded && !$0.isPlaying }?.index }

    // MARK: Back to the set

    /// Starts `deck` on the next bar, in time with the stack, and hands everything over to it in
    /// four steps of four bars while the crossfader slides over to it: it takes the drums, the
    /// bass and the voice, and then the last loops switch off.
    func handOver(to index: Int) {
        guard model.allDecks.indices.contains(index), !isEmpty else { return }
        let deck = model.allDecks[index]
        guard deck.isLoaded, !deck.isPlaying else { return }
        if !deck.isSynced { deck.toggleSync() }
        let (drumsBass, voice) = (deck.hasDrumsBass, deck.hasVoice)
        if drumsBass { (deck.drums, deck.bass) = (false, false) }
        if voice { deck.voice = false }
        player?.stackStartDeck(deck: UInt8(index))
        handover = Handover(deck: index, start: nextBar, from: model.crossfader, drumsBass: drumsBass, voice: voice)
    }

    /// Stops a handover: the deck gets the parts it was still waiting for, or does not start if
    /// it had not yet.
    func stopHandover() {
        guard let h = handover else { return }
        handover = nil
        player?.stackCancelStart()
        let deck = model.allDecks[h.deck]
        if h.drumsBass { (deck.drums, deck.bass) = (true, true) }
        if h.voice { deck.voice = true }
    }

    /// 0 to 1 through a handover, or nil before it starts.
    var handoverProgress: Double? {
        guard let h = handover, beat >= h.start else { return nil }
        return min((beat - h.start) / (Handover.beatsPerStep * Handover.steps), 1)
    }

    private func steer(_ h: Handover) {
        guard beat >= h.start else { return }
        let deck = model.allDecks[h.deck]
        let b = beat - h.start
        let step = Int(b / Handover.beatsPerStep)
        let side: Float = deck.index % 2 == 0 ? 0 : 1
        // The crossfader slides to the deck's side over the handover, until the DJ takes it.
        if !h.manual {
            if let was = h.steered, abs(model.crossfader - was) > 0.01 {
                handover?.manual = true
            } else {
                let share = Float(min(b / (Handover.beatsPerStep * Handover.steps), 1))
                let target = h.from + (side - h.from) * share
                if abs(model.crossfader - target) > 0.004 { model.crossfader = target }
                handover?.steered = model.crossfader
            }
        }
        if step >= 1, !deck.drums { deck.drums = true }
        if step >= 2, !deck.bass { deck.bass = true }
        if step >= 3, !deck.voice { deck.voice = true }
        for (slot, layer) in layers.enumerated() {
            guard let layer, layer.on, step >= layer.part.handoverStep, layer.part.handoverStep < 4 else { continue }
            set(slot, on: false)
        }
        if b >= Handover.beatsPerStep * Handover.steps {
            let manual = handover?.manual ?? h.manual
            handover = nil
            // The deck has it all: the loops left switch off, and the crossfader is on its side.
            for (slot, layer) in layers.enumerated() where layer?.on == true { set(slot, on: false) }
            if !manual { model.crossfader = side }
        }
    }

    private func say(_ text: String) { message = text }

    // MARK: Keys, in the Stack layout

    /// ⇧1 to ⇧8 switch the layers, F1 to F4 recall the scenes. True when the key was for the stack.
    func key(_ code: UInt16, down: Bool, shift: Bool) -> Bool {
        let numbers: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28]
        if shift, let i = numbers.firstIndex(of: code) {
            if down, layers[i] != nil { toggle(i) }
            return true
        }
        let functions: [UInt16] = [122, 120, 99, 118]
        if let i = functions.firstIndex(of: code) {
            if down { recall(Scene.allCases[i]) }
            return true
        }
        return false
    }
}
