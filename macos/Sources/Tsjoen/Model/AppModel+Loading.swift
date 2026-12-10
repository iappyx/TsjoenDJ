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

    func load(_ track: Track, on deck: Deck) {
        guard let library else { return }
        if deck.isPlaying {
            tell("Deck \(deck.ink.letter) is playing. Stop it before loading another track.", "hand.raised.fill")
            return
        }
        let details: TrackDetails
        do { details = try library.details(id: track.id) } catch {
            tell("“\(track.title)” can’t be loaded: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
            return
        }
        loads[deck.index]?.cancel()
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
            // Hot cues set while the track was on its way are in the deck's details by now.
            let latest = deck.track?.id == track.id ? deck.details ?? details : details
            player?.load(deck: UInt8(deck.index), trackId: track.id, pcm: pcm.path, details: latest, start: start)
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
            return
        }
        let pcm = working.new(track.id)
        for await message in Worker.run(source: track.path, pcm: pcm, waveform: wave, analyze: !track.analyzed, urgent: true) {
            guard !Task.isCancelled else { return }
            switch message {
            case .opened: send(pcm)
            case .decoded: working.markComplete(pcm)
            case .waveform: showWaveform(of: track, on: deck)
            case .analysis(let analysis): store(analysis, for: track.id)
            case .failed(let reason):
                working.remove(pcm)
                tell(reason, "exclamationmark.triangle.fill", problem: true)
                if deck.pcm != pcm {
                    // A drive that does not answer is not a broken file (the worker says so in these words).
                    if !reason.hasPrefix(Worker.driveAsleep) { try? library?.markFailed(id: track.id) }
                    deck.clear()
                } else {
                    // The engine would wait for audio that never comes, playing nothing.
                    player?.eject(deck: UInt8(deck.index))
                    deck.clear()
                }
            }
        }
        await pruneCache()
    }

    /// Takes the voice out of a loaded track in the background. It can be used as soon as the
    /// part under the playhead is done, and is kept as long as the decoded track.
    private func separateVoice(of track: Track, on deck: Deck) async {
        guard let pcm = deck.pcm, deck.track?.id == track.id, working.isComplete(pcm) else { return }
        let target = working.voice(of: pcm)
        func send() { player?.setVocals(deck: UInt8(deck.index), trackId: track.id, pcm: target.path) }
        if working.isComplete(target) {
            send()
            return await listenForSinging(target, track: track, on: deck)
        }
        // The parts' waveform was drawn without the voice; it gets it when the voice is done.
        defer { if working.isComplete(target) { Task { await drawParts(of: track, on: deck) } } }
        guard preferences.separatesVoices else { return }
        // The same track on another deck is already busy with this file.
        guard !allDecks.contains(where: { $0 !== deck && $0.pcm == pcm && $0.isSeparating }) else { return }
        deck.isSeparating = true
        defer { if deck.track?.id == track.id { deck.isSeparating = false } }
        for await message in Worker.vocals(of: pcm, to: target) {
            guard !Task.isCancelled else { return }
            switch message {
            case .opened: send()
            case .decoded:
                working.markComplete(target)
                await listenForSinging(target, track: track, on: deck)
            // The deck works without it, so this is no reason to alarm anyone in the middle of a set.
            case .failed: try? FileManager.default.removeItem(at: target)
            default: break
            }
        }
    }

    /// Takes the drums and the bass out of a loaded track in the background, once the model for
    /// it is downloaded. Like the voice, they can be used as soon as the part under the playhead
    /// is done.
    func separateDrumsBass(of track: Track, on deck: Deck) async {
        guard let pcm = deck.pcm, deck.track?.id == track.id, working.isComplete(pcm) else { return }
        let (drums, bass) = (working.drums(of: pcm), working.bass(of: pcm))
        func send() { player?.setDrumsBass(deck: UInt8(deck.index), trackId: track.id, drums: drums.path, bass: bass.path) }
        if working.isComplete(drums), working.isComplete(bass) {
            send()
            return await drawParts(of: track, on: deck)
        }
        guard preferences.separatesDrumsBass, drumsBass.isReady else { return }
        guard !allDecks.contains(where: { $0 !== deck && $0.pcm == pcm && $0.isSplittingDrumsBass }) else { return }
        deck.isSplittingDrumsBass = true
        defer { if deck.track?.id == track.id { deck.isSplittingDrumsBass = false } }
        for await message in Worker.drumsBass(of: pcm, drums: drums, bass: bass, model: drumsBass.folder) {
            guard !Task.isCancelled else { return }
            switch message {
            case .opened: send()
            case .decoded:
                working.markComplete(drums)
                working.markComplete(bass)
                await drawParts(of: track, on: deck)
            case .failed(let reason):
                for file in [drums, bass] { try? FileManager.default.removeItem(at: file) }
                tell(reason, "exclamationmark.triangle.fill")
            default: break
            }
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
