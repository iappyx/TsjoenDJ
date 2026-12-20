import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

struct Notice: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var icon: String
    var isProblem = false
}

/// Everything the app knows, on the main actor.
@MainActor @Observable
final class AppModel {
    let places = Places()
    let preferences = Preferences(store: Harness.isActive ? nil : .standard)
    var settingsTab = SettingsTab.general
    /// What is typed in the search field of Settings.
    var settingsQuery = ""
    /// Only views can open the Settings window, so the main window lends its way.
    @ObservationIgnored var openSettings: (() -> Void)?
    @ObservationIgnored var openReport: (() -> Void)?
    /// Answers "load on this playing deck?" in place of the window, for the harness.
    @ObservationIgnored var answersLoad: ((Track, Deck) -> Bool)?
    /// The moment the DJ asked to report a problem, kept until the note is saved.
    @ObservationIgnored var pendingReport: ProblemReport?
    /// The last messages shown, with their time, for a problem report.
    @ObservationIgnored private(set) var recentMessages: [String] = []
    @ObservationIgnored let clock = FrameClock()
    /// All decks of the engine. The interface shows the first two or all four.
    let allDecks = (0..<4).map { Deck(index: $0) }
    private(set) var showsFour = !Harness.isActive && UserDefaults.standard.bool(forKey: "fourDecks")
    var decks: [Deck] { showsFour ? allDecks : Array(allDecks.prefix(2)) }
    /// Decks that the left and right hand play on the keyboard.
    private(set) var hands = [0, 1]
    let browser = Browser()
    /// Help bubbles of the main window.
    let hints = HintCenter()
    let effects = (0..<2).map { unit in (0..<3).map { Effect(unit: unit, slot: $0) } }
    /// Decks per effect unit, as a bit mask.
    private(set) var effectDecks: [UInt8] = [0b01, 0b10]
    @ObservationIgnored private(set) lazy var mixer = Mixer(model: self)
    @ObservationIgnored private(set) lazy var assistant = Assistant(model: self)
    @ObservationIgnored private(set) lazy var setPlan = SetPlan(model: self)
    /// MIDI clock out, for drum machines and other gear.
    let midiClock = MIDIClock()
    @ObservationIgnored private(set) lazy var preview = Preview(model: self, silent: ProcessInfo.processInfo.environment["TSJOEN_SILENT"] != nil || Harness.isActive)
    @ObservationIgnored private(set) lazy var gig = GigMode(model: self)
    @ObservationIgnored private(set) lazy var stack = Stack(model: self, folder: places.cache.appending(path: "Stack", directoryHint: .isDirectory))  // Stack.
    @ObservationIgnored private(set) lazy var mic = Microphone(model: self, store: Harness.isActive ? nil : .standard)
    @ObservationIgnored private(set) lazy var controllers = Controllers(model: self, folder: places.support.appending(path: "Controllers", directoryHint: .isDirectory))
    @ObservationIgnored private(set) lazy var sampler = SamplerModel(folder: places.samples) { [weak self] in self?.tell($0, "exclamationmark.triangle.fill", problem: true) }
    @ObservationIgnored private(set) var library: Library?
    @ObservationIgnored private(set) var player: Player?
    /// A set being played again, if any.
    var replay: Replay?
    /// Output frames of the engine at the last frame on screen.
    @ObservationIgnored private(set) var engineFrames: UInt64 = 0
    /// Working files of the set being replayed, by track.
    @ObservationIgnored var replayFiles: [Int64: URL] = [:]
    /// Titles of the tracks of the set being replayed.
    var replayNames: [Int64: String] = [:]
    @ObservationIgnored let working: WorkingFiles
    /// The model that separates drums and bass, once somebody has downloaded it.
    let drumsBass: DrumsBassModel
    @ObservationIgnored var loads: [Int: Task<Void, Never>] = [:]
    /// Tracks being taken apart now, by the first file that comes out.
    @ObservationIgnored var partJobs: [URL: PartJob] = [:]
    @ObservationIgnored var background: [Task<Void, Never>] = []
    @ObservationIgnored private var waitingForBackup: Task<Void, Never>?
    /// Decks still reading their track from its file; the background analysis waits for them.
    @ObservationIgnored var decksReading = 0
    /// Which set of background lanes is current; an older lane that ends late leaves a newer set alone.
    @ObservationIgnored var backgroundGeneration = 0
    @ObservationIgnored var lanesRunning = 0
    /// Tracks being analysed in the background right now.
    @ObservationIgnored var claimed: Set<Int64> = []
    @ObservationIgnored private var engineListener: EngineListener?

    private(set) var isConnected = false
    private(set) var output: OutputStatus? {
        // A device with fewer outputs (the music moved to it) gets the mix; the right one, the decks again.
        didSet { if mixesOutside, output?.channels != oldValue?.channels { sendOutputs() } }
    }
    private(set) var devices: [DeviceInfo] = []
    private(set) var notices: [Notice] = []
    /// Tracks played since the app started, dimmed in the library.
    private(set) var playedTonight: Set<Int64> = []
    var analyzing = 0
    var importing: (done: Int, total: Int)?
    var recordingURL: URL?
    private(set) var recordedSeconds = 0
    /// Comes from the engine, which keeps recording even when the app restarts.
    private(set) var isRecording = false
    /// After an engine restart the recording goes on in a new part; until the new engine has written
    /// its first sound, Record stays lit instead of flickering off.
    @ObservationIgnored private var recordingResumesUntil: Date?
    /// Set by Restore Backup: quit without asking, and open again with the restored library.
    @ObservationIgnored var relaunchAfterQuit = false
    private(set) var load = 0.0
    private(set) var dropouts = 0
    var isPaletteOpen = false

    var crossfader: Float = 0.5 { didSet { if !adopting { player?.crossfader(position: crossfader) } } }
    var master: Float = 1 { didSet { if !adopting { player?.master(level: master) } } }
    var cueMix: Float = 0 { didSet { if !adopting { player?.cueMix(amount: cueMix) } } }
    var headphones: Float = 0.8 { didSet { if !adopting { player?.headphones(level: headphones) } } }
    var splitCue = false {
        didSet {
            guard !adopting else { return }
            sendSplitCue()
            preferences.splitCue = splitCue
        }
    }
    var quantize = true {
        didSet {
            guard !adopting else { return }
            player?.quantize(on: quantize)
            preferences.quantize = quantize
        }
    }
    var outputUid: String?
    /// Second device that plays the headphones.
    var phonesUid: String?
    var bufferFrames: UInt32 = 256
    /// The decks go to a mixer outside the app, each on outputs of its own; the app does not mix.
    var mixesOutside = false
    /// What each pair of outputs plays while mixing outside, from outputs 1–2 on.
    var outsideRoutes: [OutsideRoute] = []
    @ObservationIgnored private var adopting = false

    init() {
        working = WorkingFiles(folder: places.working)
        drumsBass = DrumsBassModel(places: places)
        // The switch that came before the list of styles.
        let layered = UserDefaults.standard.bool(forKey: "waveStems") ? WaveLook.layers : .moonlight
        DeckScene.look = UserDefaults.standard.string(forKey: "waveLook").flatMap(WaveLook.init) ?? layered
        working.removeSourceCopies()
        allDecks.forEach { $0.chosenRange = preferences.tempoRange }
        // A grid edited on a deck shows its new tempo in the library too.
        allDecks.forEach {
            $0.onEdited = { [weak self] track in self?.browser.refresh(track) }
            $0.onProblem = { [weak self] text in self?.tell(text, "exclamationmark.triangle.fill", problem: true) }
            $0.edits = browser.edits
            $0.onSync = { [weak self, unowned deck = $0] phrases in self?.sync(deck, phrases: phrases) }
            $0.onWait = { [weak self] deck, wait, action in self?.queue(wait, of: deck, action) ?? false }
            $0.onUnwait = { [weak self] deck, wait in self?.unqueue(wait, of: deck) }
        }
        drumsBass.installed = { [weak self] in self?.separateLoadedDrumsBass() }
        // Not the display link: mixing and Automix must go on when nothing is drawn.
        clock.drive(self) { [weak self] in self?.update($0) }
    }

    // MARK: Start and stop

    func start() {
        do {
            try places.prepare()
            // A backup chosen in Settings goes in before the library is opened.
            let restoring = restorePending(library: places.library.path)
            do {
                if let kept = try finishRestore(library: places.library.path, backups: places.backups.path) {
                    tell("The backup is back. The library you had is kept in Backups as “\(URL(fileURLWithPath: kept).lastPathComponent)”.", "clock.arrow.circlepath")
                }
            } catch {
                tell("The backup could not be restored: \(error.plain) Your library is as it was.", "exclamationmark.triangle.fill", problem: true)
            }
            // Waveforms and decoded tracks go by number, and the numbers are those of the backup now.
            if restoring, !restorePending(library: places.library.path) { places.forgetTracks() }
            library = try Library.open(path: places.library.path)
        } catch {
            tell("The library can’t be opened: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
        }
        browser.library = library
        browser.onProblem = { [weak self] text in self?.tell(text, "exclamationmark.triangle.fill", problem: true) }
        browser.onCrateRestored = { [weak self] crate in if self?.setPlan.crate == crate { self?.setPlan.reload() } }
        // A file that changed: its waveform and decoded copy go, unless a deck or the analysis uses them.
        browser.onStale = { [weak self] ids in
            guard let self, let library else { return }
            let busy = Set(allDecks.compactMap { $0.track?.id }).union(claimed)
            let done = ids.filter { !busy.contains($0) }
            for id in done {
                for file in [places.waveform(id), places.hints(id)] { try? FileManager.default.removeItem(at: file) }
                for _ in 0..<8 {
                    guard let pcm = working.find(id) else { break }
                    working.remove(pcm)
                }
            }
            try? library.clearStale(tracks: done)
            analyzeInBackground()
        }
        browser.reload()
        // A scripted run never reaches a speaker, however it was started: people may be asleep.
        let silent = ProcessInfo.processInfo.environment["TSJOEN_SILENT"] != nil || Harness.isActive
        let listener = EngineListener(model: self)
        engineListener = listener
        do {
            player = try Player.start(
                engine: Places.helper("tsjoen-engine").path, directory: places.engine.path, silent: silent, listener: listener)
        } catch {
            tell("The audio engine can’t start: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
        }
        allDecks.forEach { $0.player = player }
        effects.joined().forEach { $0.player = player }
        sampler.player = player
        mic.player = player
        analyzeInBackground()
        rescan()
        watchDrives()
        controllers.start()
        logStore.refresh()
        if !Harness.isActive { backUp() }
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.newDay() }
        }
    }

    /// Makes the backup of a day that began while the app was open, once the music has stopped.
    private func newDay() {
        waitingForBackup?.cancel()
        waitingForBackup = Task {
            while gig.isOn || allDecks.contains(where: \.isPlaying) {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
            }
            backUp()
        }
    }

    /// Makes today's backup of the library, unless there is one; says so when it fails.
    func backUp() {
        guard let library else { return }
        let folder = places.backups.path
        Task {
            let result = await Task.detached(priority: .background) { Result { try library.backUp(folder: folder) } }.value
            if case .failure(let error) = result {
                tell("Today’s backup of the library could not be made: \(error.plain) Check that the disk is not full.", "exclamationmark.triangle.fill", problem: true)
            }
        }
    }

    /// Picks up the work that gig mode held back.
    func resumeBackgroundWork() {
        analyzeInBackground()
        rescan()
    }

    /// With `keepsPlaying` the engine plays on without the app, until the app is opened again and
    /// takes over. Nobody could switch the microphone off in the meantime, so it goes off now.
    func quit(keepsPlaying: Bool = false) {
        background.forEach { $0.cancel() }
        if keepsPlaying {
            assistant.isAutomixing = false
            mixer.settle()
            mic.switchOff()
            player?.close()
        } else {
            player?.quit()
        }
        // One file again, without `-wal`: a backup copied over it later can't be mixed with old changes.
        try? library?.close()
    }

    /// What happens to the music when the app is closed and it plays on.
    var quitNote: String {
        var note = "The tracks on the decks can play to their end without the app. Open Tsjoen DJ again to take over."
        if mixer.active != nil { note += " The mix that is going on is finished at once." }
        if assistant.isAutomixing { note += " Automix stops, so no new track follows." }
        if isRecording { note += " The recording goes on." }
        return note
    }

    // MARK: Two or four decks

    func toggleFour() {
        if showsFour, allDecks.dropFirst(2).contains(where: \.isPlaying) {
            tell("Decks C and D are playing. Stop them before hiding them.", "hand.raised.fill")
            return
        }
        showsFour.toggle()
        hands = [0, 1]
        if !Harness.isActive { UserDefaults.standard.set(showsFour, forKey: "fourDecks") }
    }

    func hasKeys(_ deck: Deck) -> Bool { hands[deck.index % 2] == deck.index }
    func giveKeys(to deck: Deck) { hands[deck.index % 2] = deck.index }

    /// Moves each hand to the other deck on its side: A and C, B and D.
    func swapHands() { if showsFour { hands = hands.map { $0 < 2 ? $0 + 2 : $0 - 2 } } }

    // MARK: Effects

    /// Puts a deck on an effect unit or takes it off. The engine allows one unit per deck.
    func toggleEffects(_ unit: Int, deck: Int) {
        let bit = UInt8(1 << deck)
        effectDecks[unit] ^= bit
        if effectDecks[unit] & bit != 0 { effectDecks[1 - unit] &= ~bit }
        player?.fxAssign(unit: UInt8(unit), decks: effectDecks[unit])
    }

    // MARK: Engine events

    fileprivate func connected(_ s: MixerSettings, restored: Bool) {
        isConnected = true
        if restored {
            // A recording stops with the engine; it goes on in a new file next to the first.
            if let old = recordingURL {
                let url = Self.nextPart(of: old)
                player?.record(path: url.path)
                recordingURL = url
                recordingResumesUntil = .now + 3
                isRecording = true
                tell("The audio engine restarted. The recording goes on in “\(url.lastPathComponent)”", "bolt.heart.fill")
            } else {
                tell("The audio engine restarted and picked up where it was", "bolt.heart.fill")
            }
            return
        }
        // The engine switches it off when the app is gone.
        mic.switchOff()
        adopt(s)
        // Splitting goes on where the app was closed, and the waveforms show it again.
        for deck in allDecks {
            guard let track = deck.track else { continue }
            deck.pcm = deck.pcm ?? working.find(track.id)
            Task { await separateVoice(of: track, on: deck) }
            Task { await separateDrumsBass(of: track, on: deck) }
        }
        (cueMix, headphones) = (s.cueMix, s.headphones)
        adopting = true
        (splitCue, outputUid, bufferFrames) = (s.splitCue, s.outputUid, s.bufferFrames)
        phonesUid = s.phonesUid
        // The engine only has split cue while it can work; the DJ's wish stays for the next stereo device.
        if !canSplitCue, preferences.splitCue { splitCue = true }
        adopting = false
        sampler.connect(engineHasSounds: s.sampleCount > 0)
        if s.decks.allSatisfy({ $0.trackId == nil }) {
            restoreChoices()
            if quantize != preferences.quantize { quantize = preferences.quantize }
            if splitCue != preferences.splitCue { splitCue = preferences.splitCue }
            effects.joined().forEach { $0.prepare() }
        }
        if s.decks.dropFirst(2).contains(where: { $0.trackId != nil }) { showsFour = true }
    }

    /// Takes over what the engine plays: after an app restart, and while a set is replayed.
    private func adopt(_ s: MixerSettings) {
        adopting = true
        (crossfader, master, quantize) = (s.crossfader, s.master, s.quantize)
        adopting = false
        for (unit, settings) in zip(effects, s.fx) { for (e, f) in zip(unit, settings) { e.adopt(f) } }
        effectDecks = [UInt8](s.fxDecks)
        sampler.level = s.samplerLevel
        if replay != nil, s.decks.dropFirst(2).contains(where: { $0.trackId != nil }), !showsFour { showsFour = true }
        for (deck, settings) in zip(allDecks, s.decks) {
            if settings.trackId != deck.track?.id {
                if let id = settings.trackId, let track = try? library?.track(id: id), let details = try? library?.details(id: id) {
                    loads[deck.index]?.cancel()
                    (deck.isPreparing, deck.isAnalyzing) = (false, false)
                    deck.show(track, details)
                    deck.pcm = replayFiles[id] ?? deck.pcm
                    showPictures(of: track, on: deck)
                } else if settings.trackId == nil, replay != nil {
                    deck.clear()
                }
            }
            deck.adopt(settings)
        }
    }

    fileprivate func replayed(_ s: MixerSettings) {
        guard replay != nil else { return }
        adopt(s)
    }

    // MARK: State of the parts in other files

    /// Changes whenever the set logs change, so that views showing them are drawn again.
    private(set) var setLogsVersion = 0
    @ObservationIgnored lazy var logStore: SetLogs = {
        let store = SetLogs(folder: places.engine.appending(path: "sessions", directoryHint: .isDirectory))
        store.changed = { [weak self] in
            self?.setLogsVersion += 1
            self?.setLogMatches = [:]
        }
        return store
    }()
    /// `log(forSet:)` by set, until the logs change.
    @ObservationIgnored var setLogMatches: [Int64: (at: Date, log: SetLogInfo?)] = [:]

    /// The DJ's own settings that a replay takes over, to give back afterwards.
    @ObservationIgnored var beforeReplay: (quantize: Bool, master: Float)?

    @ObservationIgnored var toldAnalysisNotSaved = false

    fileprivate func lost() { isConnected = false }

    fileprivate func recordingContinues(_ url: URL) {
        recordingURL = url
        recordingResumesUntil = .now + 3
        isRecording = true
        tell("The audio device changed. The recording goes on in “\(url.lastPathComponent)”", "waveform.circle.fill")
    }

    fileprivate func outputChanged(_ new: OutputStatus) {
        if new.fallback, output?.fallback != true {
            let text = new.name.isEmpty ? "No audio output. Connect a device to hear the set." : "Your audio device is gone. Playing through \(new.name)."
            tell(text, "speaker.slash.fill", problem: true)
        } else if output?.fallback == true, !new.fallback {
            tell("Back on \(new.name)", "hifispeaker.fill")
        }
        output = new
    }

    /// For screenshots: a silent run has no device, and "No output" looks like a fault.
    func pretendOutput(_ name: String) {
        guard Harness.isActive, var pretend = output else { return }
        (pretend.name, pretend.fallback) = (name, false)
        output = pretend
    }

    fileprivate func devicesChanged(_ new: [DeviceInfo]) { devices = new }

    func tell(_ text: String, _ icon: String, problem: Bool = false) {
        let notice = Notice(text: text, icon: icon, isProblem: problem)
        recentMessages = Array((recentMessages + ["\(Date.now.formatted(date: .omitted, time: .standard))  \(problem ? "problem" : "note"): \(text)"]).suffix(100))
        #if !TSJOEN_NO_HARNESS
        if Harness.isActive { Checks.heard(text, problem: problem) }
        #endif
        withAnimation(Motion.move) { notices = Array((notices + [notice]).suffix(3)) }
        Task {
            try? await Task.sleep(for: .seconds(problem ? 8 : 4))
            dismiss(notice)
        }
    }

    // MARK: MIDI clock

    private func updateClock(beat: Double, bpm: Double, hostTime: UInt64) {
        midiClock.setSending(preferences.sendsClock)
        guard midiClock.isSending else { return }
        midiClock.outputs = preferences.clockOutput.isEmpty ? nil : [preferences.clockOutput]
        // The setting is in milliseconds, -50 to 200.
        midiClock.delay = max(-50, min(preferences.clockDelay, 200)) / 1000
        // The engine's tempo: the leading deck's, or the stack's (it is the one clock of the engine).
        midiClock.update(beat: beat, bpm: bpm, hostTime: hostTime)
    }

    /// The CLOCK button: starts the gear on the next phrase of the leading deck (or at once with
    /// `now`, or without a deck that plays), or stops it.
    func pressClock(now: Bool = false) {
        if midiClock.isRunning || midiClock.startsAt != nil { return midiClock.stop() }
        let leader = decks.first { $0.isLeader && $0.isPlaying }
        midiClock.start(on: now ? nil : leader?.nextPhraseBeat)
    }

    // MARK: Phrases

    /// The deck the others follow: the leading one, or else another one that plays.
    private func phraseLeader(for deck: Deck) -> Deck? {
        let others = decks.filter { $0 !== deck && $0.isPlaying && $0.phraseBeat != nil }
        return others.first { $0.isLeader } ?? others.first
    }

    /// Beats `deck` must jump to be at the same place in its phrase as `leader`, -16 to 16.
    nonisolated static func phraseJump(from deck: Double, to leader: Double) -> Double {
        let n = Deck.phraseBeats
        var d = (leader - deck).rounded().truncatingRemainder(dividingBy: n)
        if d > n / 2 { d -= n }
        if d <= -n / 2 { d += n }
        return d
    }

    /// An action waiting for beat `beat` of deck `watch`.
    private struct Waiting {
        let id: UInt32
        let deck: Deck
        let what: Deck.Wait
        let watch: Deck
        let beat: Double
        /// The beat of `watch` at the last frame.
        var last: Double?
    }
    @ObservationIgnored private var waits: [Waiting] = []
    @ObservationIgnored private var lastWait: UInt32 = 0

    /// Waits for the next phrase of the deck itself while it plays, or else of the deck it would
    /// follow. False when neither plays: then there is nothing to wait for.
    private func queue(_ what: Deck.Wait, of deck: Deck, _ action: WaitingAction) -> Bool {
        guard let watch = deck.isPlaying ? deck : phraseLeader(for: deck), let beat = watch.nextPhraseBeat else { return false }
        unqueue(what, of: deck)
        lastWait &+= 1
        player?.queue(id: lastWait, watch: UInt8(watch.index), beat: beat, action: action)
        waits.append(Waiting(id: lastWait, deck: deck, what: what, watch: watch, beat: beat))
        updateWaits()
        return true
    }

    private func unqueue(_ what: Deck.Wait, of deck: Deck) {
        for w in waits where w.deck === deck && w.what == what { player?.unqueue(id: w.id) }
        waits.removeAll { $0.deck === deck && $0.what == what }
        deck.setWaiting(what, bars: nil)
    }

    /// Calls off everything that waits (Esc), or what involves `deck` (a new track on it).
    @discardableResult
    func cancelWaits(of deck: Deck? = nil) -> Bool {
        let gone = waits.filter { deck == nil || $0.deck === deck || $0.watch === deck }
        for w in gone { unqueue(w.what, of: w.deck) }
        return !gone.isEmpty
    }

    /// The bars left for what waits; what the engine did leaves the list. The engine did it when
    /// the deck it watched reached the beat, or jumped right there (a cue, a jump or a loop of
    /// its own deck moves it away from that beat at once).
    private func updateWaits() {
        for i in waits.indices.reversed() {
            let w = waits[i]
            guard let now = w.watch.currentBeat else { continue }
            let jumped = w.last.map { abs(now - $0) > 1 && $0 >= w.beat - 1 } ?? false
            if now >= w.beat - 0.02 || jumped {
                waits.remove(at: i)
                w.deck.waited(w.what)
            } else {
                waits[i].last = now
                w.deck.setWaiting(w.what, bars: max(1, Int(((w.beat - now) / 4).rounded(.up))))
            }
        }
    }

    private func updatePhrases() {
        updateWaits()
        for deck in allDecks where deck.placesCues != preferences.placesCues { deck.placesCues = preferences.placesCues }
        for deck in decks {
            // Within half a beat of the same place in the phrase.
            guard deck.isPlaying, let own = deck.phraseBeat, let to = phraseLeader(for: deck)?.phraseBeat else {
                deck.setInPhrase(false)
                continue
            }
            deck.setInPhrase(Self.phraseJump(from: own, to: to) == 0)
        }
    }

    /// Sync, or with `phrases` (⇧, or the setting) also a jump of whole beats to the same place in
    /// the phrase as the deck it follows. A deck that is synced already only lines up its phrase.
    func sync(_ deck: Deck, phrases: Bool = false) {
        let lineUp = phrases || (preferences.syncsPhrases && !deck.isSynced)
        guard lineUp else { return deck.toggleSync() }
        if !deck.isSynced { deck.toggleSync() }
        guard deck.isPlaying, let own = deck.phraseBeat, let to = phraseLeader(for: deck)?.phraseBeat else { return }
        let beats = Self.phraseJump(from: own, to: to)
        if beats != 0 { deck.jump(beats) }
    }

    func dismiss(_ notice: Notice) { withAnimation(Motion.move) { notices.removeAll { $0.id == notice.id } } }

    // MARK: Every frame

    private func update(_ frame: Frame) {
        for deck in allDecks {
            deck.update(frame)
            // Half a minute of playing counts as played.
            // A replay is not a new set.
            if replay == nil, deck.playedSeconds > 30, let id = deck.track?.id, !playedTonight.contains(id) {
                playedTonight.insert(id)
                try? library?.markPlayed(id: id)
                browser.reloadSets()
            }
        }
        updatePhrases()
        let snap = frame.snapshot
        updateClock(beat: snap.beat, bpm: snap.stack_bpm, hostTime: snap.host_time)
        engineFrames = frame.snapshot.frames
        mic.update(level: frame.snapshot.mic_level, ducking: frame.snapshot.talkover_db)
        controllers.update(frame.time)
        if let replay {
            replay.update(frame.snapshot)
        } else {
            mixer.update()
            assistant.update(frame.time)
            gig.update(frame.time)
        }
        preview.update()
        stack.update(frame.snapshot)  // Stack.
        let s = frame.snapshot
        sampler.update(s.samples)
        let seconds = s.sample_rate > 0 ? (Double(s.recorded) / s.sample_rate).wholeOrZero : 0
        if seconds != recordedSeconds { recordedSeconds = seconds }
        // Not cleared by the first frames: a last reading of the old engine can still come in.
        let resuming = recordingURL != nil && recordingResumesUntil.map { Date.now < $0 } == true
        let recording = s.recorded > 0 || resuming
        if isRecording != recording { isRecording = recording }
        let percent = (s.load * 100).rounded() / 100
        if abs(percent - load) >= 0.02 { load = percent }
        if Int(s.xruns) != dropouts { dropouts = Int(s.xruns) }
        keepRunning(allDecks.contains(where: \.isPlaying) || assistant.isAutomixing || mixer.active != nil)
    }

    /// While music plays or a mix runs, App Nap must not slow down the clock that drives transitions
    /// and Automix. Idle sleep stays allowed: playing audio keeps the Mac awake by itself, and gig
    /// mode asks for more when it counts.
    private func keepRunning(_ busy: Bool) {
        // Nothing to mix while all is quiet: the model may then run a few times a second.
        if clock.isBusy != busy { clock.isBusy = busy }
        guard busy != (runningActivity != nil) else { return }
        if busy {
            runningActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Playing music")
        } else if let runningActivity {
            ProcessInfo.processInfo.endActivity(runningActivity)
            self.runningActivity = nil
        }
    }
    @ObservationIgnored private var runningActivity: (any NSObjectProtocol)?

    fileprivate func problem(_ message: String) {
        if recordingURL != nil, message.contains("ecording") { recordingURL = nil }
        // The engine could not open the microphone: the button must not stay on air.
        if mic.isOn, message.contains("icrophone") { mic.couldNotOpen() }
        tell(message, "exclamationmark.triangle.fill", problem: true)
    }
}

/// Carries engine events from their background thread to the model.
/// A run that takes parts out of a working file.
struct PartJob {
    let id: UUID
    let pcm: URL
    let task: Task<Bool, Never>
    /// The first part is there, so it can be switched.
    var isUsable = false
    /// A replay waits for it, so it goes on when the track leaves the decks.
    var isForReplay = false
}

private final class EngineListener: PlayerListener, @unchecked Sendable {
    private weak let model: AppModel?
    init(model: AppModel) { self.model = model }

    private func main(_ body: @escaping @MainActor (AppModel) -> Void) {
        let model = model
        DispatchQueue.main.async { if let model { MainActor.assumeIsolated { body(model) } } }
    }
    func connected(settings: MixerSettings, restored: Bool) { main { $0.connected(settings, restored: restored) } }
    func lost() { main { $0.lost() } }
    func recordingContinues(path: String) { main { $0.recordingContinues(URL(fileURLWithPath: path)) } }
    func replayStopped() { main { $0.replay?.interrupted() } }
    func outputChanged(output: OutputStatus) { main { $0.outputChanged(output) } }
    func devicesChanged(devices: [DeviceInfo]) { main { $0.devicesChanged(devices) } }
    func problem(message: String) { main { $0.problem(message) } }
    func replaying(base: UInt64) { main { $0.replay?.replaying(base: base) } }
    func replayed(settings: MixerSettings) { main { $0.replayed(settings) } }
    func takenOver() { main { $0.replay?.takenOver() } }
    func take(take: Take) { main { $0.replay?.received(take) } }
    func grabbed(slot: UInt8, pcm: String, bpm: Double?) { main { $0.sampler.grabbed(Int(slot), pcm: pcm, bpm: bpm) } }
}

final class ScanProgress: ScanListener, Sendable {
    private let report: @MainActor @Sendable (Int, Int) -> Void
    init(_ report: @escaping @MainActor @Sendable (Int, Int) -> Void) { self.report = report }
    func progress(done: UInt32, total: UInt32) {
        DispatchQueue.main.async { [report] in MainActor.assumeIsolated { report(Int(done), Int(total)) } }
    }
}
