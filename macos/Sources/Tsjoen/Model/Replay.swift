import AppKit
import Observation
import SwiftUI
import TsjoenC
import TsjoenCore
import TsjoenDesign

/// One set played again: getting its tracks ready, its story, playing it on the decks, taking
/// over, edits and saving it as a recording.
@MainActor @Observable
final class Replay {
    enum Stage: Equatable {
        /// Getting the tracks ready, `done` of `total`.
        case gathering(done: Int, total: Int)
        /// Playing the set offline to understand it, 0 to 1.
        case listening(Double)
        case ready
        case failed(String)
    }

    enum Hands: Equatable {
        /// The replay plays the decks.
        case replay
        /// The DJ took over at this engine frame.
        case dj(from: UInt64)
        /// Waiting for what the DJ played.
        case handingBack
    }

    let info: SetLogInfo
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private let session: SetSession
    private(set) var stage = Stage.gathering(done: 0, total: 0)
    /// The set with its edits, and as it was played.
    private(set) var after: SetStory? { didSet { storyVersion &+= 1 } }
    private(set) var before: SetStory? { didSet { storyVersion &+= 1 } }
    /// Changes whenever a story is replaced, for caches of what is drawn from it.
    @ObservationIgnored private(set) var storyVersion = 0
    /// Which of the two plays and is shown.
    var showsBefore = false {
        didSet {
            guard showsBefore != oldValue else { return }
            // The other version numbers its items differently.
            (selectedIssue, selectedTransition) = (nil, nil)
            switchVersion()
        }
    }
    private(set) var isPlaying = false
    private(set) var hands = Hands.replay
    /// Output frame of the set under the playhead.
    private(set) var position: UInt64 = 0
    private(set) var undoLabel: String?
    private(set) var redoLabel: String?
    private(set) var hasEdits = false
    private(set) var exporting: Double?
    /// The set is being worked out again after an edit.
    private(set) var isUpdating = false
    /// Pause was pressed while the DJ played: the take is kept, and the replay stays paused after it.
    @ObservationIgnored private var pausesAfterTake = false
    var selectedIssue: UInt32?
    var selectedTransition: UInt32?
    @ObservationIgnored private var base: UInt64?
    /// Engine frame at which the DJ took over.
    @ObservationIgnored private var takeFrom: UInt64 = 0
    @ObservationIgnored private var startFrame: UInt64 = 0
    @ObservationIgnored private var engineRate: UInt32 = 48_000
    @ObservationIgnored private var tracks: [Int64: URL] = [:]
    @ObservationIgnored private var work: Task<Void, Never>?

    var story: SetStory? { showsBefore ? before : after }
    /// Frames per second of the story; never zero, so that divisions by it stay finite.
    var sampleRate: Double {
        let rate = Double(story?.sampleRate ?? 44_100)
        return rate > 0 ? rate : 44_100
    }
    var title: String {
        Date(timeIntervalSince1970: TimeInterval(info.startedMs) / 1000).formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute())
    }

    init(info: SetLogInfo, model: AppModel) throws {
        self.info = info
        self.model = model
        session = try SetSession.open(path: info.path)
        hasEdits = session.hasEdits()
        work = Task { await prepare() }
    }

    func close() {
        work?.cancel()
        if isPlaying || hands != .replay { model.player?.stopReplay(take: false) }
        isPlaying = false
    }

    // MARK: Getting ready

    private func prepare() async {
        let needs = session.needs()
        let total = needs.tracks.count + needs.voices.count + needs.stems.count
        stage = .gathering(done: 0, total: total)
        var done = 0
        var voices: [Int64: URL] = [:]
        var drums: [Int64: URL] = [:]
        var bass: [Int64: URL] = [:]
        var info: [SetTrack] = []
        await withTaskGroup(of: (Int64, URL?).self) { group in
            var waiting = needs.tracks.makeIterator()
            // A few at a time: decoding is quick, but each one is a process.
            for _ in 0..<3 {
                if let id = waiting.next() { group.addTask { await (id, self.model.workingFile(for: id)) } }
            }
            for await (id, url) in group {
                if let url { tracks[id] = url }
                done += 1
                stage = .gathering(done: done, total: total)
                if let id = waiting.next() { group.addTask { await (id, self.model.workingFile(for: id)) } }
            }
        }
        for id in needs.voices {
            guard !Task.isCancelled else { return }
            if let pcm = tracks[id], let voice = await model.voiceFile(for: pcm) { voices[id] = voice }
            done += 1
            stage = .gathering(done: done, total: total)
        }
        // Without the model the drums and bass stay in the music.
        for id in needs.stems {
            guard !Task.isCancelled else { return }
            if let pcm = tracks[id], let files = await model.drumsBassFiles(for: pcm) { (drums[id], bass[id]) = files }
            done += 1
            stage = .gathering(done: done, total: total)
        }
        for (id, url) in tracks {
            // A file that can't be read is missing: it plays as silence and is told, never at a guessed speed.
            guard let rate = Self.sampleRate(of: url) else {
                tracks[id] = nil
                continue
            }
            guard let track = try? model.library?.track(id: id) else { continue }
            let details = try? model.library?.details(id: id)
            info.append(SetTrack(id: id, title: track.title, artist: track.artist, sampleRate: rate, vocals: details?.vocals ?? []))
        }
        model.useReplayFiles(tracks)
        let samples = Dictionary(
            model.sampler.pads.compactMap { $0 }.map { (model.places.samples.appending(path: $0.pcm).path, $0.name) }, uniquingKeysWith: { a, _ in a })
        session.prepare(
            tracks: tracks.mapValues(\.path),
            parts: SetParts(voices: voices.mapValues(\.path), drums: drums.mapValues(\.path), bass: bass.mapValues(\.path)), info: info,
            recipes: Recipe.allCases.map(\.rawValue), samples: samples)
        await analyse()
    }

    /// Frames per second of a working file; nil when it can't be read.
    private static func sampleRate(of url: URL) -> Double? {
        var rate: UInt32 = 0
        var frames: UInt64 = 0
        guard let reader = tsj_pcm_open(url.path, &rate, &frames) else { return nil }
        tsj_pcm_close(reader)
        return rate > 0 ? Double(rate) : nil
    }

    /// Works the set out again, after preparing or after an edit.
    private func analyse() async {
        let first = after == nil
        if first { stage = .listening(0) } else { isUpdating = true }
        let progress = Progress { [weak self] p in Task { @MainActor in if first { self?.stage = .listening(p) } } }
        let session = session
        let result = await Task.detached(priority: .userInitiated) { Result { try session.analyse(listener: progress) } }.value
        isUpdating = false
        if case .failure(let e) = result {
            stage = .failed(e.plain)
            return
        }
        guard !Task.isCancelled else { return }
        before = session.story(after: false)
        after = session.story(after: true)
        // Items are numbered anew after an edit: a selection by number would point at another one.
        if !first { (selectedIssue, selectedTransition) = (nil, nil) }
        (undoLabel, redoLabel, hasEdits) = (session.undoLabel(), session.redoLabel(), session.hasEdits())
        if !hasEdits { showsBefore = false }
        stage = .ready
        if let missing = after?.missing, !missing.isEmpty {
            model.tell("\(missing.count) \(missing.count == 1 ? "track is" : "tracks are") not on this Mac any more and play as silence.", "questionmark.folder.fill", problem: true)
        }
    }

    // MARK: Playing

    func play(from frame: UInt64? = nil) {
        guard stage == .ready, let player = model.player else { return }
        var at = frame ?? position
        // Play at the end starts the set again.
        if let end = story?.frames, at >= end { at = 0 }
        engineRate = model.output?.sampleRate ?? 48_000
        guard let cue = try? session.cue(after: !showsBefore, frame: at, engineRate: engineRate) else { return }
        base = nil
        startFrame = cue.frame()
        position = startFrame
        hands = .replay
        model.prepareForReplay()
        player.replay(cue: cue)
        isPlaying = true
    }

    func pause() {
        guard isPlaying || hands != .replay else { return }
        if case .dj = hands {
            // Pause while the DJ plays keeps what was played, and stays put after it.
            pausesAfterTake = true
            handBack()
            isPlaying = false
            model.pauseAll()
            return
        }
        model.player?.stopReplay(take: false)
        isPlaying = false
        hands = .replay
        model.pauseAll()
    }

    /// The engine started over, or ended the replay by itself.
    func interrupted() {
        guard isPlaying || hands != .replay else { return }
        // Music the DJ took over plays on; nobody would mix out of the replay's.
        if hands == .replay {
            for deck in model.allDecks where deck.isLoaded { model.player?.play(deck: UInt8(deck.index), on: false) }
        }
        isPlaying = false
        hands = .replay
        base = nil
        pausesAfterTake = false
        model.tell("The replay stopped because the sound had to start over. Press Play to go on from here.", "pause.circle.fill", problem: true)
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func seek(to frame: UInt64) {
        guard hands == .replay else {
            model.tell("You are playing now. Hand back first; then the replay can go elsewhere in the set.", "hand.raised.fill")
            return
        }
        position = min(frame, story?.frames ?? frame)
        if isPlaying, hands == .replay { play(from: position) }
    }

    private func switchVersion() {
        if isPlaying, hands == .replay { play(from: position) }
    }

    /// The engine said when the replay starts.
    func replaying(base: UInt64) { self.base = base }

    /// Follows the engine, every frame.
    func update(_ snapshot: TsjSnapshot) {
        guard isPlaying, let base, case .replay = hands, snapshot.frames >= base else { return }
        let rate = sampleRate / Double(max(engineRate, 1))
        let now = startFrame &+ (Double(snapshot.frames - base) * rate).framesOrZero
        if now / 2048 != position / 2048 { position = now }
        if let end = story?.frames, now > end &+ (sampleRate * 3).framesOrZero {
            pause()
            position = end
        }
    }

    // MARK: Taking over

    /// The DJ touched a control during the replay.
    func takenOver() {
        guard isPlaying, base != nil else { return }
        hands = .dj(from: model.engineFrames)
        model.tell("You took over. Hand back when you are done, and the set goes on from there.", "hand.raised.fill")
    }

    /// Ends the take; the set goes on as it was played.
    func handBack() {
        guard case .dj(let from) = hands else { return }
        takeFrom = from
        hands = .handingBack
        model.player?.endTake()
    }

    /// What the DJ played, from the engine.
    func received(_ take: Take) {
        guard case .handingBack = hands, let base else { return }
        let (from, to, start, rate) = (takeFrom, model.engineFrames, startFrame, engineRate)
        let back = start &+ (Double(to.saturatingSub(base)) * sampleRate / Double(max(rate, 1))).framesOrZero
        // An edit or a save still going on finishes first, so the take is never dropped. Hands
        // stay "handing back" until then, which keeps the edit buttons off.
        let pending = work
        Task {
            await pending?.value
            while isUpdating || exporting != nil { try? await Task.sleep(for: .milliseconds(200)) }
            hands = .replay
            let pauses = pausesAfterTake
            pausesAfterTake = false
            apply { try $0.take(take: take, base: base, start: start, engineRate: rate, from: from, to: to) } then: {
                if pauses { self.position = back } else { self.play(from: back) }
            }
        }
    }

    // MARK: Edits

    // Every change is played at once, from just before it, so you hear what it did.
    // Items are numbered in the fixed version; "Before" shows the set as played, so edits wait for "After".
    func fix(_ issue: SetIssue) {
        guard canEditItems else { return }
        apply({ try $0.fix(issue: issue.index) }, then: listen(issue.start))
    }
    func leaveOut(_ action: SetAction) {
        guard canEditItems else { return }
        apply({ try $0.leaveOut(action: action.index) }, then: listen(action.start))
    }
    func move(_ transition: SetTransition, bars: Double) {
        guard canEditItems else { return }
        apply({ try $0.moveTransition(index: transition.index, bars: bars) }, then: listen(transition.start))
    }

    /// Whether edits can be made now: on the fixed version, with nothing being worked out and the
    /// replay in charge rather than the DJ.
    var canEdit: Bool {
        guard stage == .ready, !isUpdating, exporting == nil else { return false }
        if case .dj = hands { return false }
        if case .handingBack = hands { return false }
        return true
    }
    private var canEditItems: Bool {
        guard canEdit else { return false }
        if showsBefore { model.tell("Switch to After to change the set.", "info.circle") }
        return !showsBefore
    }

    private func listen(_ frame: UInt64) -> @MainActor () -> Void {
        { self.play(from: frame.saturatingSub((self.sampleRate * 4).framesOrZero)) }
    }

    /// Puts a Mix button transition in place of one that was played.
    func use(_ recipe: Recipe, for transition: SetTransition) {
        guard canEditItems else { return }
        let steps = 64
        let length = recipe.bars * 4
        // The voice goes over from the old singer to the new one as the Mix button does it live.
        let sung = session.transitionSinging(index: transition.index)
        let (outBefore, inBefore) = (sung?.outVoice ?? true, sung?.inVoice ?? true)
        var handover: Double?
        if let sung, model.preferences.oneSinger || recipe.solo != nil, let within = recipe.handover {
            handover = Singers.handover(
                out: outBefore ? sung.out.map { $0.start...$0.end } : [], in: inBefore ? sung.into.map { $0.start...$0.end } : [],
                length: length, within: within, canMuteOut: sung.outSeparated, canMuteIn: sung.inSeparated)
        }
        let moments = (0...steps).map { i -> MixMoment in
            let p = Double(i) / Double(steps)
            let s = recipe.settings(p)
            let voices = Singers.voices(at: p * length, handover: handover, out: outBefore, in: inBefore)
            let (outVoice, inVoice): (Float, Float) = (voices.out ? 1 : 0, voices.in ? 1 : 0)
            return MixMoment(
                outFader: s.out.fader, outLow: Deck.gain(s.out.low), outHigh: Deck.gain(s.out.high), outFilter: s.out.filter,
                outMusic: s.out.music ? 1 : 0, outVoice: outVoice, inFader: s.in.fader, inLow: Deck.gain(s.in.low), inHigh: Deck.gain(s.in.high),
                inFilter: s.in.filter, inMusic: s.in.music ? 1 : 0, inVoice: inVoice, echo: s.out.echo)
        }
        apply({ try $0.useMix(index: transition.index, name: recipe.rawValue, moments: moments, beats: recipe.bars * 4) }, then: listen(transition.start))
    }

    func undo() { apply(icon: "arrow.uturn.backward") { try $0.undo().map { "Undone: \($0)" } ?? "" } }
    func redo() { apply(icon: "arrow.uturn.forward") { try $0.redo().map { "Redone: \($0)" } ?? "" } }

    func revert() {
        apply {
            try $0.revert()
            return "Back to the set as you played it"
        }
    }

    private func apply(icon: String = "wand.and.stars", _ edit: @escaping (SetSession) throws -> String, then: (@MainActor () -> Void)? = nil) {
        guard stage == .ready, !isUpdating, exporting == nil else { return }
        let wasPlaying = isPlaying && hands == .replay
        if wasPlaying { model.player?.stopReplay(take: false) }
        do {
            let label = try edit(session)
            if !label.isEmpty { model.tell(label, icon) }
        } catch {
            model.tell(error.plain, "exclamationmark.triangle.fill", problem: true)
            // The replay goes on as it was.
            if wasPlaying { play(from: position) }
            return
        }
        showsBefore = false
        hasEdits = session.hasEdits()
        work = Task {
            await analyse()
            if let then { then() } else if wasPlaying { play(from: position) }
        }
    }

    // MARK: Saving

    /// Renders the set with its edits into the recordings folder, with a CUE sheet and a track list.
    func export() {
        guard stage == .ready, exporting == nil, !isUpdating, hands != .handingBack else { return }
        let stamp = Date(timeIntervalSince1970: TimeInterval(info.startedMs) / 1000).formatted(.verbatim(
            "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits)",
            timeZone: .current, calendar: .current))
        let folder = model.usableRecordings(for: "the set")
        var name = "Tsjoen DJ set \(stamp)\(hasEdits ? " (fixed)" : "")"
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appending(path: "\(name).wav").path) {
            name = "Tsjoen DJ set \(stamp)\(hasEdits ? " (fixed)" : "") \(n)"
            n += 1
        }
        let wav = folder.appending(path: "\(name).wav")
        let cue = folder.appending(path: "\(name).cue")
        exporting = 0
        let progress = Progress { [weak self] p in Task { @MainActor in if self?.exporting != nil { self?.exporting = p } } }
        let session = session
        Task {
            let result = await Task.detached(priority: .userInitiated) { Result { try session.export(wav: wav.path, cueSheet: cue.path, listener: progress) } }.value
            exporting = nil
            switch result {
            case .success(let done):
                let listed = (try? done.tracklist.write(to: folder.appending(path: "\(name).txt"), atomically: true, encoding: .utf8)) != nil
                model.tell("Saved “\(wav.lastPathComponent)”, \(clockText(done.seconds.wholeOrZero)) long\(listed ? ", with its track list" : "; its track list could not be written")", "waveform.circle.fill")
                NSWorkspace.shared.activateFileViewerSelecting([wav])
            case .failure(let e): model.tell(e.plain, "exclamationmark.triangle.fill", problem: true)
            }
        }
    }
}

extension UInt64 {
    func saturatingSub(_ other: UInt64) -> UInt64 { self > other ? self - other : 0 }
}

/// Progress from the core, on a background thread.
private final class Progress: SetProgress, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }
    func progress(done: Double) -> Bool {
        report(done)
        return true
    }
}
