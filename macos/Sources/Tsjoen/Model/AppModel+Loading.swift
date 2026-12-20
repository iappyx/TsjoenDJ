import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

/// Loading tracks onto decks: the working file, the waveform, the voice and the analysis.
extension AppModel {
    // MARK: Loading tracks

    /// The deck for the next track: an empty one, else the one that is not playing.
    var freeDeck: Deck { decks.first { !$0.isLoaded && !$0.isPreparing } ?? decks.first { !$0.isPlaying } ?? decks[1] }

    /// Loads `track` on `deck`. A playing deck asks first, unless decks are locked or the load is
    /// not the DJ's own (`byHand` false): then it keeps playing.
    func load(_ track: Track, on deck: Deck, byHand: Bool = true) {
        guard library != nil else { return }
        if deck.isPlaying {
            guard byHand, !preferences.locksPlayingDecks else {
                tell("Deck \(deck.ink.letter) is playing. Stop it before loading another track.", "hand.raised.fill")
                return
            }
            guard answersLoad?(track, deck) ?? Self.alertToLoad(track, on: deck, heard: isHeard(deck)) else { return }
            if let run = mixer.active, run.from === deck || run.to === deck { mixer.cancel() }
            player?.play(deck: UInt8(deck.index), on: false)
        }
        cancelWaits(of: deck)
        guard let library else { return }
        let details: TrackDetails
        do { details = try library.details(id: track.id) } catch {
            tell("“\(track.title)” can’t be loaded: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
            return
        }
        // The file changed since: nothing made from the old one is of use.
        if (try? library.stale())?.contains(track.id) == true { browser.onStale?([track.id]) }
        loads[deck.index]?.cancel()
        // The working file of the track before is not this one's.
        deck.pcm = nil
        deck.show(track, details)
        deck.isPreparing = true
        deck.isAnalyzing = !track.analyzed
        // The deck comes first: analyses in the background stop, so they do not hold up the disk.
        stopBackgroundAnalysis()
        decksReading += 1
        loads[deck.index] = Task {
            await prepare(track, details, on: deck)
            decksReading -= 1
            analyzeInBackground()
            // A newer load on this deck has its own state.
            guard !Task.isCancelled else { return }
            deck.isPreparing = false
            deck.isAnalyzing = false
            async let voice: Void = separateVoice(of: track, on: deck)
            async let drumsBass: Void = separateDrumsBass(of: track, on: deck)
            _ = await (voice, drumsBass)
        }
        Task {
            let image = await Artwork.shared.image(for: track.path)
            let label = Artwork.shared.isDrawn(track.path) ? Cover.label(for: track.path) : nil
            if deck.track?.id == track.id { deck.show(artwork: image, label: label) }
        }
    }

    private func prepare(_ track: Track, _ details: TrackDetails, on deck: Deck) async {
        let wave = places.waveform(track.id)
        // Park on the first downbeat, or at the start without a grid.
        let start = max(details.grid?.points.first?.sample ?? 0, 0)
        func send(_ pcm: URL) {
            deck.pcm = pcm
            dropUnusedJobs()
            // Hot cues set while the track was on its way are in the deck's details by now.
            let latest = deck.track?.id == track.id ? deck.details ?? details : details
            player?.load(deck: UInt8(deck.index), trackId: track.id, pcm: pcm.path, details: deck.forEngine(latest), start: start)
            deck.isPreparing = false
            // Play pressed while the track was on its way.
            if deck.track?.id == track.id, deck.playsWhenReady {
                deck.playsWhenReady = false
                player?.play(deck: UInt8(deck.index), on: true)
            }
        }
        let cached = working.find(track.id)
        if let cached, track.analyzed, FileManager.default.fileExists(atPath: wave.path) {
            send(cached)
            showWaveform(of: track, on: deck)
            return await pruneCache()
        }
        let pcm = working.new(track.id)
        var decoded = false
        for await message in Worker.run(source: track.path, pcm: pcm, waveform: wave, analyze: !track.analyzed, urgent: true) {
            guard !Task.isCancelled else { return }
            switch message {
            case .opened: send(pcm)
            case .decoded:
                decoded = true
                working.markComplete(pcm)
            case .waveform: showWaveform(of: track, on: deck)
            case .analysis(let analysis): store(analysis, for: track.id)
            case .failed(let reason) where decoded:
                // All of the audio is there, so the music goes on; only the analysis is missing.
                tell("“\(track.title)” plays, but could not be analysed: \(reason)", "exclamationmark.triangle.fill", problem: true)
            case .failed(let reason):
                working.remove(pcm)
                tell(reason, "exclamationmark.triangle.fill", problem: true)
                assistant.couldNotLoad(track.id)
                remember(reason, of: track, wasPlayable: deck.pcm == pcm)
                // What was read so far plays to its end.
                if deck.pcm == pcm, deck.isPlaying { break }
                // Otherwise the engine would still hold the track before, or wait for audio that
                // never comes.
                player?.eject(deck: UInt8(deck.index))
                deck.clear()
                dropUnusedJobs()
            }
        }
        await pruneCache()
    }

    /// Marks a track that could not be loaded as missing or damaged.
    private func remember(_ reason: String, of track: Track, wasPlayable: Bool) {
        // A drive that does not answer would not answer this either.
        guard !reason.hasPrefix(Worker.driveAsleep) else { return }
        Task {
            if !(await Self.isReadable(track.path)) {
                try? library?.markMissing(id: track.id)
            } else if !wasPlayable, Worker.isBroken(reason) {
                try? library?.markFailed(id: track.id)
            }
            if let now = try? library?.track(id: track.id) { browser.refresh(now) }
        }
    }

    /// Off the main thread: a network drive may take long to answer.
    static func isReadable(_ path: String) async -> Bool {
        await Task.detached { FileManager.default.isReadableFile(atPath: path) }.value
    }

    /// Takes the voice out of a loaded track in the background. It can be used as soon as the
    /// part under the playhead is done, and is kept as long as the decoded track.
    func separateVoice(of track: Track, on deck: Deck) async {
        guard let pcm = deck.pcm, deck.track?.id == track.id, working.isComplete(pcm) else { return }
        let target = working.voice(of: pcm)
        if !working.isComplete(target) {
            guard preferences.separatesVoices || partJobs[target] != nil else { return }
            deck.isSeparating = true
            if partJobs[target]?.isUsable == true { sendVoice(to: deck) }
            _ = await voiceJob(of: pcm).value
            guard deck.pcm == pcm, deck.track?.id == track.id else { return }
            deck.isSeparating = false
            guard working.isComplete(target) else { return }
        } else {
            sendVoice(to: deck)
        }
        await listenForSinging(target, track: track, on: deck)
        await drawParts(of: track, on: deck)
    }

    /// Takes the drums and the bass out of a loaded track in the background, once the model for
    /// it is downloaded. Like the voice, they can be used as soon as the part under the playhead
    /// is done.
    func separateDrumsBass(of track: Track, on deck: Deck) async {
        guard let pcm = deck.pcm, deck.track?.id == track.id, working.isComplete(pcm) else { return }
        let target = working.drums(of: pcm)
        if !(working.isComplete(target) && working.isComplete(working.bass(of: pcm))) {
            guard preferences.separatesDrumsBass && drumsBass.isReady || partJobs[target] != nil else { return }
            deck.isSplittingDrumsBass = true
            if partJobs[target]?.isUsable == true { sendDrumsBass(to: deck) }
            _ = await drumsBassJob(of: pcm).value
            guard deck.pcm == pcm, deck.track?.id == track.id else { return }
            deck.isSplittingDrumsBass = false
            guard working.isComplete(target) else { return }
        } else {
            sendDrumsBass(to: deck)
        }
        await drawParts(of: track, on: deck)
    }

    private func sendVoice(to deck: Deck) {
        guard let pcm = deck.pcm, let track = deck.track else { return }
        player?.setVocals(deck: UInt8(deck.index), trackId: track.id, pcm: working.voice(of: pcm).path)
    }

    private func sendDrumsBass(to deck: Deck) {
        guard let pcm = deck.pcm, let track = deck.track else { return }
        player?.setDrumsBass(deck: UInt8(deck.index), trackId: track.id, drums: working.drums(of: pcm).path, bass: working.bass(of: pcm).path)
    }

    /// The run that takes the voice out of a working file, for every deck that plays it and for
    /// replays. True when it is complete.
    func voiceJob(of pcm: URL) -> Task<Bool, Never> {
        let target = working.voice(of: pcm)
        return partJob(of: pcm, files: [target], run: { Worker.vocals(of: pcm, to: target) }, usable: { [weak self] in self?.sendVoice(to: $0) })
    }

    /// The same for the drums and the bass.
    func drumsBassJob(of pcm: URL) -> Task<Bool, Never> {
        let (drums, bass, model) = (working.drums(of: pcm), working.bass(of: pcm), drumsBass.folder)
        return partJob(
            of: pcm, files: [drums, bass], run: { Worker.drumsBass(of: pcm, drums: drums, bass: bass, model: model) },
            usable: { [weak self] in self?.sendDrumsBass(to: $0) }, failed: { [weak self] in self?.tell($0, "exclamationmark.triangle.fill") })
    }

    /// One run at a time writes these files: two would spoil each other's.
    private func partJob(
        of pcm: URL, files: [URL], run: () -> AsyncStream<WorkerMessage>, usable: @escaping (Deck) -> Void,
        failed: @escaping (String) -> Void = { _ in }
    ) -> Task<Bool, Never> {
        let key = files[0]
        if let job = partJobs[key] { return job.task }
        let id = UUID()
        let messages = run()
        let task = Task { [weak self] in
            var done = false
            for await message in messages {
                guard let self, !Task.isCancelled else { return false }
                switch message {
                case .opened:
                    partJobs[key]?.isUsable = true
                    for deck in allDecks where deck.pcm == pcm { usable(deck) }
                case .decoded: done = true
                case .failed(let reason):
                    done = false
                    for file in files { try? FileManager.default.removeItem(at: file) }
                    failed(reason)
                default: break
                }
            }
            // Nobody wanted it any more, and another run may have taken over the files.
            guard let self, !Task.isCancelled, partJobs[key]?.id == id else { return false }
            if done { files.forEach(working.markComplete) }
            partJobs[key] = nil
            await pruneCache()
            return done
        }
        partJobs[key] = PartJob(id: id, pcm: pcm, task: task)
        return task
    }

    /// Stops taking apart tracks that are on no deck any more.
    private func dropUnusedJobs() {
        for (key, job) in partJobs where !job.isForReplay && !allDecks.contains(where: { $0.pcm == job.pcm }) {
            job.task.cancel()
            partJobs[key] = nil
        }
    }

    /// Draws the separated parts on the deck's waveform, once drums and bass are done; again when
    /// the voice comes later.
    func drawParts(of track: Track, on deck: Deck) async {
        guard let pcm = deck.pcm, deck.track?.id == track.id else { return }
        let (voice, drums, bass, target) = (working.voice(of: pcm), working.drums(of: pcm), working.bass(of: pcm), working.partsWaveform(of: pcm))
        guard working.isComplete(drums), working.isComplete(bass) else { return }
        let withVoice = working.isComplete(voice)
        let paths = (pcm.path, withVoice ? voice.path : nil, drums.path, bass.path, target.path)
        let made = await Task.detached(priority: .utility) {
            (try? writeStemWaveform(pcm: paths.0, voice: paths.1, drums: paths.2, bass: paths.3, to: paths.4)) != nil
        }.value
        guard made, deck.track?.id == track.id, let data = try? Data(contentsOf: target) else { return }
        deck.scene.stems = WaveformData(bytes: data)
    }

    /// Separates drums and bass of the tracks that are on the decks now, after the model arrived.
    func separateLoadedDrumsBass() {
        for deck in allDecks {
            guard let track = deck.track, !deck.isPreparing else { continue }
            Task { await separateDrumsBass(of: track, on: deck) }
        }
    }

    /// Measures where somebody sings on the separated voice, for the Mix button's voice handover.
    private func listenForSinging(_ voice: URL, track: Track, on deck: Deck) async {
        let path = voice.path
        guard let ranges = await Task.detached(priority: .utility, operation: { try? voiceActivity(pcm: path) }).value else { return }
        if deck.track?.id == track.id { deck.heardVocals = (track.id, ranges) }
    }

    private func showWaveform(of track: Track, on deck: Deck) {
        guard deck.track?.id == track.id, let data = try? Data(contentsOf: places.waveform(track.id)) else { return }
        deck.scene.waveform = WaveformData(bytes: data)
    }

    func showPictures(of track: Track, on deck: Deck) {
        showWaveform(of: track, on: deck)
        Task {
            let image = await Artwork.shared.image(for: track.path)
            let label = Artwork.shared.isDrawn(track.path) ? Cover.label(for: track.path) : nil
            if deck.track?.id == track.id { deck.show(artwork: image, label: label) }
        }
    }

    func store(_ analysis: Analysis, for id: Int64) {
        guard let library else { return }
        do { try library.saveAnalysis(id: id, analysis: analysis) } catch {
            // Said once: in the background every track after it would fail the same way.
            if !toldAnalysisNotSaved {
                toldAnalysisNotSaved = true
                tell("Analyses can’t be saved: \(error.plain) Check that the disk is not full.", "exclamationmark.triangle.fill", problem: true)
            }
            return
        }
        toldAnalysisNotSaved = false
        guard let track = try? library.track(id: id), let details = try? library.details(id: id) else { return }
        browser.refresh(track)
        for deck in allDecks where deck.track?.id == id {
            deck.refresh(track)
            deck.apply(details)
            player?.setGrid(deck: UInt8(deck.index), trackId: id, grid: details.grid, autoGainDb: details.autoGainDb)
        }
    }
}

extension AppModel {
    /// Whether the audience hears `deck`: its fader is up and the crossfader lets it through
    /// (decks A and C on the left, B and D on the right), or a mixer outside the app mixes.
    func isHeard(_ deck: Deck) -> Bool {
        guard deck.fader > 0.05 else { return false }
        return mixesOutside || (deck.index % 2 == 0 ? crossfader < 0.97 : crossfader > 0.03)
    }

    /// Asks whether the track playing on `deck` may make way for `track`.
    static func alertToLoad(_ track: Track, on deck: Deck, heard: Bool) -> Bool {
        loadAlert(track, on: deck, heard: heard).runModal() == .alertSecondButtonReturn
    }

    static func loadAlert(_ track: Track, on deck: Deck, heard: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Load “\(track.title)” on deck \(deck.ink.letter)?"
        let playing = deck.track.map { "“\($0.title)”" } ?? "The track"
        alert.informativeText = "\(playing) on deck \(deck.ink.letter) stops." + (heard ? " The audience hears this deck." : "")
        alert.alertStyle = heard ? .critical : .warning
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\r"
        alert.addButton(withTitle: "Load").keyEquivalent = ""
        return alert
    }
}
