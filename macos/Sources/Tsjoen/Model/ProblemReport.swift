import Foundation
import TsjoenC

/// Help ▸ Report a Problem: keeps the moment something went wrong, so it can be found and
/// played again later. The report stays on this Mac, in a folder of its own: the DJ's note, the
/// state of the app and the engine at that moment, the last messages shown, and the set log of the
/// engine, which holds every move of the set and replays it exactly.
@MainActor
struct ProblemReport {
    /// When the DJ asked for the report: the state is taken then, not after typing the note.
    let taken: Date
    let state: String

    init(_ model: AppModel) {
        taken = .now
        state = Self.state(model)
    }

    /// Writes the report and returns its folder.
    func save(note: String, model: AppModel) throws -> URL {
        // "Problem 2026-12-10 at 21.04.37": sorts by time, and reads as one.
        var c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: taken)
        c.nanosecond = nil
        let name = String(format: "Problem %04d-%02d-%02d at %02d.%02d.%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let folder = model.places.reports.appending(path: name, directoryHint: .isDirectory)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try Data(((text.isEmpty ? "(no note)" : text) + "\n").utf8).write(to: folder.appending(path: "note.txt"))
        try Data(state.utf8).write(to: folder.appending(path: "state.txt"))
        try Data((model.recentMessages.joined(separator: "\n") + "\n").utf8).write(to: folder.appending(path: "messages.txt"))
        // The set logs of the last hours: the one that runs now, and the one before an engine restart.
        let sessions = model.places.engine.appending(path: "sessions", directoryHint: .isDirectory)
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        let logs = (try? files.contentsOfDirectory(at: sessions, includingPropertiesForKeys: Array(keys))) ?? []
        for log in logs where log.pathExtension == "tsjlog" {
            let changed = (try? log.resourceValues(forKeys: keys))?.contentModificationDate ?? .distantPast
            if taken.timeIntervalSince(changed) < 3 * 3600 { try? files.copyItem(at: log, to: folder.appending(path: log.lastPathComponent)) }
        }
        return folder
    }

    /// What the app and the engine were doing, in plain lines.
    private static func state(_ model: AppModel) -> String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "Tsjoen DJ \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "taken \(Date.now.formatted(.iso8601))",
            "engine connected=\(model.isConnected) load=\(String(format: "%.2f", model.load)) dropouts=\(model.dropouts) output=\(model.output?.name ?? "-") fallback=\(model.output?.fallback ?? false)",
            "library tracks=\(model.browser.tracks.count) waiting=\(model.analyzing) importing=\(model.importing.map { "\($0.done)/\($0.total)" } ?? "no")",
            "mixer crossfader=\(model.crossfader) master=\(model.master) quantize=\(model.quantize) splitCue=\(model.splitCue) recording=\(model.isRecording) gig=\(model.gig.isOn) automix=\(model.assistant.isAutomixing) mix=\(model.mixer.active.map { $0.recipe.rawValue } ?? "none") replay=\(model.replay.map { "\($0.stage)" } ?? "none")",
        ]
        var snapshot = TsjSnapshot()
        let engine = tsj_snapshot(&snapshot)
        let raw: [TsjDeck] = engine ? withUnsafeBytes(of: snapshot.decks) { Array($0.bindMemory(to: TsjDeck.self).prefix(4)) } : []
        for deck in model.allDecks {
            var line = "deck \(deck.ink.letter): track=\(deck.track.map { "\($0.id) “\($0.title)” bpm \($0.bpm ?? 0) analysed \($0.analyzed)" } ?? "none")"
            line += " preparing=\(deck.isPreparing) analysing=\(deck.isAnalyzing) playsWhenReady=\(deck.playsWhenReady) playing=\(deck.isPlaying) synced=\(deck.isSynced) leader=\(deck.isLeader)"
            line += " bpm=\(String(format: "%.2f", deck.bpm)) tempo=\(deck.tempo)±\(deck.tempoRange) keylock=\(deck.keylock) loop=\(deck.loopBeats.map { "\($0)" } ?? "off") slip=\(deck.slip)"
            line += " fader=\(deck.fader) eq=\(deck.low)/\(deck.mid)/\(deck.high) filter=\(deck.filter) pfl=\(deck.pfl) cues=\(deck.hotCues.compactMap { $0 }.count) grid=\(deck.details?.grid?.points.count ?? 0)"
            if raw.indices.contains(deck.index) {
                let d = raw[deck.index]
                let rate = d.sample_rate > 0 ? d.sample_rate : 1
                line += String(
                    format: " | engine track=%lld pos=%.3f s of %.3f s speed=%.4f rate=%.4f bpm=%.2f phase=%.3f loop=%.0f..%.0f flags=%llu",
                    d.track_id, d.position / rate, d.length / rate, d.velocity / rate, d.rate, d.bpm, d.phase_error, d.loop_start, d.loop_end, d.flags)
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
