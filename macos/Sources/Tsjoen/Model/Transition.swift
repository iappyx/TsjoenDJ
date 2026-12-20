import Foundation
import Observation
import SwiftUI
import TsjoenCore
import TsjoenDesign

/// Ways to get from one track to the next.
enum Recipe: String, CaseIterable, Identifiable {
    case blend = "Long Blend"
    case bassSwap = "Bass Swap"
    case filter = "Filter Fade"
    case echo = "Echo Out"
    case cut = "Cut on the One"
    case acapella = "Acapella Mix"
    case voiceEcho = "Voice Echo"
    var id: String { rawValue }

    var bars: Double {
        switch self {
        case .blend, .acapella: 16
        case .bassSwap, .filter, .voiceEcho: 8
        case .echo: 4
        case .cut: 1
        }
    }

    var summary: String {
        switch self {
        case .blend: "16 bars, the bass changes hands halfway"
        case .bassSwap: "8 bars, quick change of bass"
        case .filter: "8 bars, the old track thins out"
        case .echo: "4 bars, the old track leaves in an echo"
        case .cut: "Straight into the next track"
        case .acapella: "16 bars, the old singer carries on over the new track"
        case .voiceEcho: "8 bars, the last words of the old singer echo away"
        }
    }

    /// Part of the transition in which only the voice of the old track is heard.
    var solo: ClosedRange<Double>? {
        switch self {
        case .acapella: 0.25...0.85
        case .voiceEcho: 0.5...0.875
        default: nil
        }
    }

    /// Part in which the new singer may take over, while the old one can still be heard well;
    /// `nil` when the tracks hardly overlap.
    var handover: ClosedRange<Double>? {
        switch self {
        case .blend, .bassSwap: 0...0.75
        case .filter: 0...0.875
        case .acapella: 0.5...0.875
        case .voiceEcho: 0.875...0.875
        case .echo, .cut: nil
        }
    }

    /// Control positions at `p` (0 to 1) of the transition. EQ from -1 (kill) to 0 (neutral).
    func settings(_ p: Double) -> (out: Channel, in: Channel) {
        func ramp(_ from: Double, _ to: Double) -> Float {
            let t = min(max((p - from) / (to - from), 0), 1)
            return Float(t * t * (3 - 2 * t))
        }
        var (a, b) = (Channel(fader: 1), Channel(fader: 1))
        switch self {
        case .blend, .bassSwap:
            b.fader = 0.35 + 0.65 * ramp(0, 0.4)
            let swap = ramp(0.48, 0.54)
            b.low = swap - 1
            a.low = -swap
            a.high = -0.5 * ramp(0.55, 0.9)
            a.fader = 1 - ramp(0.6, 1)
        case .filter:
            b.fader = 0.4 + 0.6 * ramp(0, 0.4)
            b.low = ramp(0.45, 0.55) - 1
            a.filter = 0.85 * ramp(0.1, 0.95)
            a.fader = 1 - ramp(0.8, 1)
        case .echo:
            // The last bar belongs to the echo alone.
            b.fader = p >= 0.5 ? 1 : 0
            a.fader = p >= 0.5 ? 0 : 1
            a.echo = p >= 0.25
        case .cut:
            a.fader = 0
        case .acapella:
            b.fader = 0.35 + 0.65 * ramp(0, 0.2)
            // Whatever separating leaves of the old bass goes too.
            let swap = ramp(0.22, 0.25)
            b.low = swap - 1
            a.low = -swap
            a.music = p < 0.25
            a.fader = 1 - ramp(0.85, 1)
        case .voiceEcho:
            b.fader = 0.35 + 0.65 * ramp(0, 0.4)
            let swap = ramp(0.46, 0.5)
            b.low = swap - 1
            a.low = -swap
            a.music = p < 0.5
            a.echo = p >= 0.75
            // The last bar belongs to the echo alone.
            a.fader = p >= 0.875 ? 0 : 1
        }
        return (a, b)
    }

    struct Channel: Equatable {
        var fader: Float
        var low: Float = 0
        var high: Float = 0
        var filter: Float = 0
        var echo = false
        var music = true
    }
}

/// Why a transition with only a voice may not work.
enum Concern: String {
    case notReady = "voice not ready"
    case noSinging = "no singing"
    case keys = "keys clash"
    case tempo = "tempos far apart"
    /// With these there would be nothing to hear, or too much.
    var isImpossible: Bool { self == .notReady || self == .noSinging }
}

/// Performs a transition: starts the next track on the bar and moves the controls in time.
@MainActor @Observable
final class Mixer {
    @ObservationIgnored private unowned let model: AppModel
    var recipe: Recipe
    private(set) var active: Run?
    /// The beat of the outgoing track at the last look, and when that was in seconds of uptime.
    @ObservationIgnored private var lastSeen: (beat: Double, at: Double)?

    struct Run {
        let from: Deck
        let to: Deck
        let recipe: Recipe
        /// Beat of the outgoing track at which it starts. A loop or jump in that track moves it
        /// along, so a transition goes on in musical time.
        var start: Double
        var began = false
        /// When the next track started, in seconds of uptime.
        var beganAt = 0.0
        var progress = 0.0
        /// Bars until it starts.
        var countdown = 0
        /// Beats after the start at which the new singer takes over.
        var handover: Double?
        /// How the voice and music buttons were, and how the transition last set them.
        var before = Parts()
        var set = Parts()
    }

    /// Voice and music buttons of both decks.
    struct Parts: Equatable {
        var outMusic = true
        var outVoice = true
        var inVoice = true
    }

    init(model: AppModel) {
        self.model = model
        recipe = model.preferences.recipe
    }

    /// The deck that plays and the one that could follow.
    var pair: (from: Deck, to: Deck)? {
        let playing = model.decks.filter { $0.isPlaying }
        guard playing.count == 1, let from = playing.first, from.scene.beats != nil else { return nil }
        let ready = model.decks.filter { $0 !== from && $0.isLoaded && !$0.isPreparing }
        // With four decks: rather a track that was not played yet.
        guard let to = ready.first(where: isFresh) ?? ready.first else { return nil }
        return (from, to)
    }

    /// Not played yet, with enough left to play on.
    func isFresh(_ deck: Deck) -> Bool {
        deck.isLoaded && !deck.isPreparing && deck.remaining > 60 && deck.track.map { !model.playedTonight.contains($0.id) } == true
    }

    /// What speaks against a transition between these decks, starting at a beat of the old track
    /// or, without one, anywhere.
    func concern(_ recipe: Recipe, from: Deck, to: Deck, at start: Double? = nil) -> Concern? {
        guard let solo = recipe.solo else { return nil }
        // Until the voice is separated, where somebody sings is only a guess: wait for it.
        guard from.isVoiceReady, from.voice else { return .notReady }
        guard let phrases = from.phrases, !phrases.isEmpty else { return .noSinging }
        guard to.isVoiceReady || to.phrases?.isEmpty != false else { return .notReady }
        if let start {
            let length = recipe.bars * 4
            let (a, b) = (start + solo.lowerBound * length, start + solo.upperBound * length)
            if Singers.sung(phrases, a, b) < 0.25 * (b - a) { return .noSinging }
        }
        if let a = from.heardKey, let b = to.heardKey, !keysMatch(a: a, b: b) { return .keys }
        if let speed = to.speed(toMatch: from), abs(speed - 1) > 0.08 { return .tempo }
        return nil
    }

    /// Starts at the next multiple of `bars`, or cancels what is going on. Automix also avoids
    /// transitions that could work but probably do not sound good.
    func toggle(everyBars bars: Double = 4, automatic: Bool = false) {
        if active != nil {
            cancel()
            // Automix would start the same one again at once.
            if !automatic { model.assistant.isAutomixing = false }
            return
        }
        guard let (from, to) = pair, let beat = from.currentBeat else { return }
        var recipe = recipe
        let unit = (recipe == .cut ? 1 : bars) * 4
        var start = ((beat + 1) / unit).rounded(.up) * unit
        // The end of the track does not wait.
        if let last = from.lastBeat { start = min(start, ((last - recipe.bars * 4) / 4).rounded(.down) * 4) }
        start = max(start, (beat / 4).rounded(.up) * 4)
        if let concern = concern(recipe, from: from, to: to, at: start), concern.isImpossible || automatic {
            if !automatic {
                model.tell(Self.explain(concern, recipe: recipe, from: from, to: to), "music.mic")
            }
            // Just as long or longer, so it may have to start earlier.
            recipe = .blend
            if let last = from.lastBeat { start = max(min(start, ((last - recipe.bars * 4) / 4).rounded(.down) * 4), (beat / 4).rounded(.up) * 4) }
        }
        lastSeen = nil
        active = Run(from: from, to: to, recipe: recipe, start: start)
        // The set log says which transition this was, for replaying the set.
        model.player?.mixStarted(recipe: UInt8(Recipe.allCases.firstIndex(of: recipe) ?? 0), from: UInt8(from.index), to: UInt8(to.index))
    }

    /// Why the Mix button plays a Long Blend instead, in words.
    static func explain(_ concern: Concern, recipe: Recipe, from: Deck, to: Deck) -> String {
        let bars = Int(recipe.bars)
        return switch concern {
        case .noSinging where from.phrases?.isEmpty != false:
            "No singing was found in “\(from.track?.title ?? "this track")”, so this is a Long Blend."
        case .noSinging:
            "Nobody sings in the next \(bars) bars of deck \(from.ink.letter), so this is a Long Blend. Try again when the singer is in."
        case .notReady where !from.voice:
            "The voice of deck \(from.ink.letter) is switched off, so this is a Long Blend."
        case .notReady:
            (from.isVoiceReady ? to : from).isSeparating
                ? "The voice of deck \((from.isVoiceReady ? to : from).ink.letter) is still being split from the music, so this is a Long Blend."
                : "The voice of deck \((from.isVoiceReady ? to : from).ink.letter) is not split from the music, so this is a Long Blend. Settings › Mixing can split every track you load."
        default:
            "This is a Long Blend: \(concern.rawValue)."
        }
    }

    /// Leaves everything as it is and gives the controls back.
    func cancel() {
        if active != nil { model.player?.mixEnded(stopped: true) }
        if let run = active { setEcho(false, on: run.from) }
        active = nil
    }

    /// Ends a transition that began, as if it had come to its end.
    func settle() {
        guard let run = active else { return }
        guard run.began else { return cancel() }
        finish(run)
        apply(Recipe.Channel(fader: 1), to: run.from)
    }

    /// The DJ stopped the next track: the one before goes on as it was.
    private func giveBack(_ run: Run) {
        cancel()
        model.assistant.isAutomixing = false
        apply(Recipe.Channel(fader: 1), to: run.from)
        (run.from.music, run.from.voice) = (run.before.outMusic, run.before.outVoice)
        run.to.voice = run.before.inVoice
        model.tell("Deck \(run.to.ink.letter) was stopped, so deck \(run.from.ink.letter) plays on.", "hand.raised.fill")
    }

    /// Keeps counting through a loop, a hot cue or a jump: those move `start` along.
    private func follow(_ run: inout Run, _ beat: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastSeen = (beat, now) }
        guard let last = lastSeen else { return }
        let expected = run.from.isPlaying ? (now - last.at) * run.from.bpm / 60 : 0
        let jumped = beat - last.beat - expected
        if abs(jumped) > 0.5, run.began || run.from.isLooping { run.start += jumped }
    }

    func update() {
        guard var run = active else { return }
        guard run.from.isPlaying || run.began, let beat = run.from.currentBeat ?? run.to.currentBeat else { return cancel() }
        if run.from.isPlaying {
            follow(&run, beat)
            if run.start != active?.start { active?.start = run.start }
        }
        if !run.began {
            if run.to.pauses {
                model.tell("You started deck \(run.to.ink.letter) yourself, so the mix is yours.", "hand.raised.fill")
                model.assistant.isAutomixing = false
                return cancel()
            }
            let left = run.start - beat
            let bars = (left / 4).rounded(.up).wholeOrZero
            if bars != run.countdown {
                run.countdown = bars
                active = run
            }
            if left > 8 * 4 * 4 { return cancel() }
            // Within half a beat, sync puts it exactly in place.
            guard left < 0.3 else { return }
            run.before = Parts(outMusic: run.from.music, outVoice: run.from.voice, inVoice: run.to.voice)
            run.set = run.before
            run.handover = handover(of: run)
            setParts(&run, at: 0, music: true)
            apply(run.recipe.settings(0).in, to: run.to)
            if model.crossfader != 0.5 { model.crossfader = 0.5 }
            run.to.keylock = true
            if !run.to.isSynced { run.to.toggleSync() }
            run.to.togglePlay()
            run.began = true
            run.beganAt = ProcessInfo.processInfo.systemUptime
            active = run
            return
        }
        if !run.to.isPlaying, run.from.isPlaying, model.isConnected, ProcessInfo.processInfo.systemUptime - run.beganAt > 1 { return giveBack(run) }
        let p = run.from.isPlaying ? (beat - run.start) / (run.recipe.bars * 4) : 1
        let s = run.recipe.settings(min(max(p, 0), 1))
        // The engine smooths every control, so small steps at a calm rate sound the same as every
        // frame, without hundreds of commands a second. The end is always exact.
        let now = ProcessInfo.processInfo.systemUptime
        let exact = p >= 1
        // A jump, such as a bass kill on the beat, does not wait for the next turn.
        let jumps = Self.jumps(s.out, run.from) || Self.jumps(s.in, run.to)
        if exact || jumps || now - lastSent >= Self.sendInterval {
            lastSent = now
            apply(s.out, to: run.from, exact: exact)
            apply(s.in, to: run.to, exact: exact)
        }
        setEcho(s.out.echo, on: run.from)
        if p >= 1 { return finish(run) }
        let parts = run.set
        setParts(&run, at: beat - run.start, music: s.out.music)
        if abs(p - run.progress) > 0.004 || run.set != parts {
            run.progress = p
            active = run
        }
    }

    /// When the new singer takes over. A voice that is switched off by hand does not count.
    private func handover(of run: Run) -> Double? {
        // Without this, transitions that are about the voice would not work.
        guard model.preferences.oneSinger || run.recipe.solo != nil else { return nil }
        guard let within = run.recipe.handover, let old = run.from.phrases, let new = run.to.seconds, let speed = run.to.speed(toMatch: run.from) else { return nil }
        // The new track counts in seconds until it runs at the same speed.
        let perSecond = run.from.bpm / 60 / speed
        return Singers.handover(
            out: run.from.voice ? old.map { $0.lowerBound - run.start...$0.upperBound - run.start } : [],
            in: run.to.voice ? new.map { $0.lowerBound * perSecond...$0.upperBound * perSecond } : [],
            length: run.recipe.bars * 4, within: within, canMuteOut: run.from.isVoiceReady, canMuteIn: run.to.isVoiceReady)
    }

    /// Switches voices and music, but only when the plan changes, so your own hand always wins.
    private func setParts(_ run: inout Run, at beat: Double, music: Bool) {
        let voices = Singers.voices(at: beat, handover: run.handover, out: run.before.outVoice, in: run.before.inVoice)
        let next = Parts(outMusic: run.before.outMusic && music, outVoice: voices.out, inVoice: voices.in)
        if next.outMusic != run.set.outMusic { run.from.music = next.outMusic }
        if next.outVoice != run.set.outVoice { run.from.voice = next.outVoice }
        if next.inVoice != run.set.inVoice { run.to.voice = next.inVoice }
        run.set = next
    }

    private func finish(_ run: Run) {
        model.player?.mixEnded(stopped: false)
        if run.from.isPlaying { run.from.togglePlay() }
        setEcho(false, on: run.from)
        if run.to.isSynced { run.to.toggleSync() }
        apply(Recipe.Channel(fader: 1), to: run.to)
        if run.set.inVoice != run.before.inVoice { run.to.voice = run.before.inVoice }
        active = nil
        let track = run.from.track?.id
        // The deck that is done goes back to neutral once its sound is gone.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !run.from.isPlaying else { return }
            apply(Recipe.Channel(fader: 1), to: run.from)
            if run.from.track?.id == track { (run.from.music, run.from.voice) = (run.before.outMusic, run.before.outVoice) }
        }
    }

    /// Seconds between changes of the controls during a transition, at most.
    static let sendInterval = 1.0 / 30
    /// The smallest change of a control worth sending during a transition.
    nonisolated static let step: Float = 0.005
    @ObservationIgnored private var lastSent = 0.0

    /// Moves the controls of a deck. Unless `exact`, a control only moves when it changes by a
    /// step or reaches a resting value (off, neutral, full).
    private func apply(_ c: Recipe.Channel, to deck: Deck, exact: Bool = true) {
        func moves(_ now: Float, _ next: Float) -> Bool { Self.moves(now, next, exact: exact) }
        if moves(deck.fader, c.fader) { deck.fader = c.fader }
        if moves(deck.low, c.low) { deck.low = c.low }
        if moves(deck.high, c.high) { deck.high = c.high }
        if moves(deck.filter, c.filter) { deck.filter = c.filter }
    }

    /// Whether a channel's controls jump: to a resting value, or by more than a quarter.
    private static func jumps(_ c: Recipe.Channel, _ deck: Deck) -> Bool {
        jumps(deck.fader, c.fader) || jumps(deck.low, c.low) || jumps(deck.high, c.high) || jumps(deck.filter, c.filter)
    }

    nonisolated static func jumps(_ now: Float, _ next: Float) -> Bool {
        now != next && ([-1, 0, 1].contains(next) || abs(next - now) > 0.25)
    }

    /// Whether a control at `now` should be set to `next`.
    nonisolated static func moves(_ now: Float, _ next: Float, exact: Bool) -> Bool {
        guard now != next else { return false }
        return exact || abs(next - now) >= step || [-1, 0, 1].contains(next)
    }

    private func setEcho(_ on: Bool, on deck: Deck) {
        guard let unit = model.effectDecks.firstIndex(where: { $0 & (1 << deck.index) != 0 }) else { return }
        let effect = model.effects[unit].first { $0.kind == .echo } ?? model.effects[unit][0]
        guard effect.isOn != on, on || active?.recipe == .echo || active?.recipe == .voiceEcho else { return }
        if on, effect.kind != .echo { effect.kind = .echo }
        if on { (effect.amount, effect.color, effect.beats) = (0.9, 0.6, 0.75) }
        effect.isOn = on
    }
}

/// Suggests the next track and, in Automix, plays it.
@MainActor @Observable
final class Assistant {
    @ObservationIgnored unowned let model: AppModel
    private(set) var suggestions: [NextTrack] = []
    /// The track the suggestions follow.
    private(set) var basis: Track?
    /// A way to a track the DJ wants to reach; while there is one, Next Up and Automix follow it.
    var route: Route?
    /// A route is being looked for.
    var isPlanning = false
    var direction = SetDirection.hold { didSet { if direction != oldValue { refresh() } } }
    var isAutomixing = false {
        didSet {
            guard isAutomixing != oldValue else { return }
            lastLoad = 0
            (mayStart, queued, silentSince) = (isAutomixing, nil, nil)
            if !isAutomixing { refusedAt = model.decks.first(where: \.isPlaying)?.track?.id }
            model.player?.automix(on: isAutomixing)
            refresh()
        }
    }
    /// The track that played when the DJ switched Automix off: gig mode does not switch it on
    /// again for that one.
    @ObservationIgnored private(set) var refusedAt: Int64?
    /// Automix starts from silence when it is switched on, and after a track that ended.
    @ObservationIgnored private var mayStart = false
    @ObservationIgnored private var silentSince: Double?
    @ObservationIgnored private var endedByItself = false
    /// What Automix put on a deck itself. It may have been played before.
    @ObservationIgnored private var queued: Int64?
    /// Tracks that could not be loaded; they are not tried again until the app is opened again.
    @ObservationIgnored private(set) var unreadable: Set<Int64> = []
    /// What was played tonight, oldest first.
    @ObservationIgnored private var played: [Int64] = []

    func couldNotLoad(_ id: Int64) {
        unreadable.insert(id)
        refresh()
    }
    @ObservationIgnored private var key = ""
    @ObservationIgnored private var lastLook = 0.0
    @ObservationIgnored private var lastLoad = 0.0

    init(model: AppModel) { self.model = model }

    /// What the room hears: the leader, else anything that plays, else what is loaded.
    var followed: Deck? {
        model.decks.first { $0.isPlaying && $0.isLeader } ?? model.decks.first(where: \.isPlaying) ?? model.decks.first(where: \.isLoaded)
    }

    /// Called every frame; looks at the decks a few times a second.
    func update(_ time: Double) {
        guard time - lastLook > 0.25 else { return }
        lastLook = time
        let deck = followed
        let now = "\(deck?.track?.id ?? 0) \(deck?.track?.analyzed ?? false) \(model.playedTonight.count) \(model.decks.map { $0.track?.id ?? 0 })"
        if now != key {
            key = now
            basis = deck?.track
            if let id = basis?.id { arrive(at: id) }
            refresh()
        }
        played += model.playedTonight.subtracting(played)
        if isAutomixing { automix(time) }
    }

    func refresh() {
        if let route {
            let loaded = Set(model.decks.compactMap { $0.track?.id })
            let next = route.steps.filter { !loaded.contains($0.track.id) && !unreadable.contains($0.track.id) }
            if next.map(\.track.id) != suggestions.map(\.track.id) { withAnimation(Motion.move) { suggestions = next } }
            return
        }
        guard let track = basis, track.analyzed, let library = model.library else {
            suggestions = []
            return
        }
        let never = Array(unreadable) + model.decks.compactMap { $0.track?.id }
        let skip = Array(model.playedTonight) + never
        // When everything was played, Automix starts again with what was played longest ago.
        let again = isAutomixing ? Array(played.suffix((played.count + 1) / 2)) + never : nil
        let direction = direction
        Task {
            let found = await Task.detached(priority: .userInitiated) { () -> [NextTrack] in
                let fresh = (try? library.suggest(from: track.id, direction: direction, skip: skip, count: 12)) ?? []
                guard fresh.isEmpty, let again else { return fresh }
                return (try? library.suggest(from: track.id, direction: direction, skip: again, count: 12)) ?? []
            }.value
            if basis?.id == track.id { withAnimation(Motion.move) { suggestions = found } }
        }
    }

    private func automix(_ time: Double) {
        guard model.mixer.active == nil else { return }
        guard model.isConnected else { return silentSince = nil }
        let playing = model.decks.filter(\.isPlaying)
        if playing.isEmpty {
            if mayStart || endedByItself {
                // Nothing plays: start what is there.
                if let ready = model.decks.first(where: model.mixer.isFresh) ?? model.decks.first(where: { $0.isLoaded && !$0.isPreparing && $0.remaining > 60 }) {
                    ready.togglePlay()
                }
            } else if let since = silentSince {
                // A moment, because an engine that restarts is silent too.
                if time - since > 1 {
                    isAutomixing = false
                    model.tell("You stopped the music, so Automix is off.", "pause.circle")
                }
            } else {
                silentSince = time
            }
            return
        }
        (mayStart, silentSince) = (false, nil)
        endedByItself = playing.allSatisfy { $0.remaining <= 2 }
        if playing.contains(where: { $0.track?.id == queued }) { queued = nil }
        guard playing.count == 1, let from = playing.first else { return }
        let others = model.decks.filter { $0 !== from }
        guard let next = others.first(where: { $0.isPreparing }) ?? others.first(where: model.mixer.isFresh) ?? others.first(where: { !$0.isLoaded }) ?? others.first else { return }
        let used = next.track.map { model.playedTonight.contains($0.id) && $0.id != queued } ?? true
        if used || !next.isLoaded {
            // Give the first track some time, so the suggestion follows the right one.
            if from.playedSeconds > 8, time - lastLoad > 5, let best = suggestions.first?.track {
                lastLoad = time
                queued = best.id
                model.load(best, on: next, byHand: false)
            }
            return
        }
        guard !next.isPreparing, let beat = from.currentBeat, let out = from.mixOutBeat, beat >= out - 8 else { return }
        model.mixer.toggle(everyBars: 4, automatic: true)
    }
}
