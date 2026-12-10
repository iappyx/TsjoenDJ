import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

/// Replaying sets: the set logs and the files a replay needs.
extension AppModel {
    // MARK: Replaying sets

    /// The set logs of the engine, newest first. Never waits for the disk: returns what is known
    /// and looks for changes in the background; views update when something changed.
    var setLogs: [SetLogInfo] {
        _ = setLogsVersion
        logStore.refreshIfStale()
        return logStore.logs
    }

    /// Waits until the set logs have been read again, for the harness.
    func reloadSetLogs() async -> [SetLogInfo] {
        await logStore.reload()
        return logStore.logs
    }

    func openReplay(_ info: SetLogInfo) {
        replay?.close()
        do {
            replay = try Replay(info: info, model: self)
            if beforeReplay == nil { beforeReplay = (quantize, master) }
        } catch {
            tell("This set can't be opened: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
        }
    }

    /// Back to playing yourself. The decks keep the tracks of the replay.
    func closeReplay() {
        logStore.refresh()
        replay?.close()
        replay = nil
        replayFiles = [:]
        if let own = beforeReplay {
            beforeReplay = nil
            if quantize != own.quantize { quantize = own.quantize }
            if master != own.master { master = own.master }
        }
    }

    /// The working files of the set being replayed are ready.
    func useReplayFiles(_ files: [Int64: URL]) {
        replayFiles = files
        replayNames = Dictionary(
            uniqueKeysWithValues: files.keys.compactMap { id in
                (try? library?.track(id: id)).flatMap { $0 }.map { (id, $0.artist.isEmpty ? $0.title : "\($0.artist) – \($0.title)") }
            })
    }

    /// The replay is about to drive the decks: nothing else may.
    func prepareForReplay() {
        mixer.cancel()
        assistant.isAutomixing = false
    }

    /// The log in which a set of the history was played, if it is still there.
    func log(forSet id: Int64) -> SetLogInfo? {
        let logs = setLogs
        // Views ask on every redraw; the tracks of a set only change while it is being played.
        if let match = setLogMatches[id], Date.now.timeIntervalSince(match.at) < SetLogs.interval { return match.log }
        let found = log(forSet: id, in: logs)
        setLogMatches[id] = (.now, found)
        return found
    }

    private func log(forSet id: Int64, in logs: [SetLogInfo]) -> SetLogInfo? {
        guard let tracks = try? library?.setTracks(id: id), !tracks.isEmpty, let set = browser.sets.first(where: { $0.id == id }) else { return nil }
        let first = Double(set.started)
        let last = first + 6 * 3600
        let ids = Set(tracks.map(\.id))
        return logs
            .map { log -> (SetLogInfo, Int) in
                let start = Double(log.startedMs) / 1000
                let overlaps = start <= last && start + log.seconds >= first - 60
                return (log, overlaps ? log.tracks.filter(ids.contains).count : 0)
            }
            .filter { $0.1 > 0 }
            .max { $0.1 < $1.1 }?.0
    }

    func pauseAll() {
        for deck in allDecks where deck.isPlaying { player?.play(deck: UInt8(deck.index), on: false) }
    }

    /// A decoded working file for a track, made if needed. `nil` if the file is gone.
    func workingFile(for id: Int64) async -> URL? {
        if let found = working.find(id) { return found }
        guard let track = try? library?.track(id: id), FileManager.default.isReadableFile(atPath: track.path) else { return nil }
        let pcm = working.new(id)
        for await message in Worker.run(source: track.path, pcm: pcm, waveform: places.waveform(id), analyze: false, urgent: true) {
            switch message {
            case .decoded:
                working.markComplete(pcm)
                return pcm
            case .failed:
                working.remove(pcm)
                return nil
            default: break
            }
        }
        return working.isComplete(pcm) ? pcm : nil
    }

    /// The separated drums and bass of a working file, made if needed and the model is there.
    func drumsBassFiles(for pcm: URL) async -> (URL, URL)? {
        let (drums, bass) = (working.drums(of: pcm), working.bass(of: pcm))
        if working.isComplete(drums), working.isComplete(bass) { return (drums, bass) }
        guard drumsBass.isReady else { return nil }
        for await message in Worker.drumsBass(of: pcm, drums: drums, bass: bass, model: drumsBass.folder) {
            if case .decoded = message {
                working.markComplete(drums)
                working.markComplete(bass)
                return (drums, bass)
            }
        }
        return nil
    }

    /// The separated voice of a working file, made if needed.
    func voiceFile(for pcm: URL) async -> URL? {
        let target = working.voice(of: pcm)
        if working.isComplete(target) { return target }
        for await message in Worker.vocals(of: pcm, to: target) {
            if case .decoded = message {
                working.markComplete(target)
                return target
            }
        }
        return nil
    }
}
