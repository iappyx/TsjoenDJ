import Foundation
import TsjoenCore

/// Messages from `tsjoen-worker`, one JSON object per line. Must match the worker.
enum WorkerMessage: Codable, Sendable {
    case opened(sampleRate: Double, frames: Int64)
    case decoded
    case waveform
    case analysis(Analysis)
    case failed(String)
}

/// Runs one worker process and streams what it reports.
enum Worker {
    /// How the worker's message starts when a network drive does not answer. Must match the worker.
    static let driveAsleep = "The music drive does not answer"
    /// How it starts when the disk is full. Must match the worker.
    static let diskFull = "There is no room on the disk"

    /// Whether a failure says something about the file itself, not about the drive or the disk.
    static func isBroken(_ reason: String) -> Bool {
        !reason.hasPrefix(driveAsleep) && !reason.hasPrefix(diskFull) && !reason.contains("No space left")
    }

    /// `urgent` is for a track somebody is waiting for, such as one loaded on a deck. Background
    /// analysis must never compete with the music.
    static func run(source: String, pcm: URL, waveform: URL, analyze: Bool, urgent: Bool) -> AsyncStream<WorkerMessage> {
        stream([source, pcm.path, waveform.path] + (analyze ? ["--analyze"] : []), quality: urgent ? .userInitiated : .utility)
    }

    /// Separates the voice of a decoded track. `opened` means the first part can be used.
    static func vocals(of pcm: URL, to target: URL) -> AsyncStream<WorkerMessage> { stream(["--vocals", pcm.path, target.path], quality: .utility) }

    /// Separates the drums and the bass of a decoded track with the model in `model`.
    static func drumsBass(of pcm: URL, drums: URL, bass: URL, model: URL) -> AsyncStream<WorkerMessage> {
        stream(["--stems", pcm.path, drums.path, bass.path, model.path], quality: .utility)
    }

    private static func stream(_ arguments: [String], quality: QualityOfService) -> AsyncStream<WorkerMessage> {
        AsyncStream { continuation in
            let process = Process()
            let pipe = Pipe()
            process.executableURL = Places.helper("tsjoen-worker")
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.qualityOfService = quality
            let reader = Thread {
                var rest = Data()
                var failed = false
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    rest += data
                    while let end = rest.firstIndex(of: 0x0A) {
                        if let message = try? JSONDecoder().decode(WorkerMessage.self, from: rest[rest.startIndex..<end]) {
                            if case .failed = message { failed = true }
                            continuation.yield(message)
                        }
                        rest = Data(rest[rest.index(after: end)...])
                    }
                }
                process.waitUntilExit()
                // The worker's local copy of a file on a network drive, also when it was stopped.
                if arguments.count > 2, !arguments[0].hasPrefix("--") { WorkingFiles.removeSourceCopy(of: arguments[1], source: arguments[0]) }
                if process.terminationStatus != 0, !failed {
                    continuation.yield(.failed("This track could not be read. The file may be damaged."))
                }
                continuation.finish()
            }
            do {
                try process.run()
                reader.start()
                continuation.onTermination = { reason in
                    if case .cancelled = reason, process.isRunning { process.terminate() }
                }
            } catch {
                continuation.yield(.failed("Tsjoen DJ is incomplete: its worker is missing. Please reinstall it."))
                continuation.finish()
            }
        }
    }
}

/// Decoded audio on disk, reused while there is room.
struct WorkingFiles: Sendable {
    let folder: URL

    /// A complete working file for this track, if there is one. The `.ok` file marks it as such.
    func find(_ id: Int64) -> URL? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard let ok = names.first(where: { $0.hasPrefix("\(id)-") && $0.hasSuffix(".pcm.ok") }) else { return nil }
        let pcm = folder.appending(path: String(ok.dropLast(3)))
        guard Self.isSound(pcm) else {
            remove(pcm)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: pcm.path)
        return pcm
    }

    /// Whether a working file has its header and is as long as that says. One that a full disk
    /// cut short does not, and is decoded again. Must match `tsjoen-media`.
    static func isSound(_ pcm: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: pcm), let head = try? file.read(upToCount: 24), head.count == 24,
            let size = try? file.seekToEnd()
        else { return false }
        try? file.close()
        let word = { (i: Int) in head.dropFirst(i * 8).prefix(8).reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        let (magic, frames) = (word(0), word(2))
        return magic == 0x3130_4D43_504A_4E00 && frames < UInt64.max / 16 && size == 16_384 + frames * 8
    }

    /// A new name every time: the engine may still play an older file of the same track, and a
    /// file in use must never be overwritten.
    func new(_ id: Int64) -> URL { folder.appending(path: "\(id)-\(UUID().uuidString.prefix(8)).pcm") }

    /// Where the worker copies a track from a network drive, next to its working file. Must match the worker.
    static func removeSourceCopy(of pcm: String, source: String) {
        try? FileManager.default.removeItem(atPath: "\(pcm).source.\(URL(fileURLWithPath: source).pathExtension)")
    }

    /// Copies and analysis files left behind when the app itself was stopped while a worker ran.
    /// Only called at start, before any worker runs.
    func removeSourceCopies() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.contains(".pcm.source.") || name.hasPrefix("analysis-") {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    func markComplete(_ pcm: URL) { try? Data().write(to: pcm.appendingPathExtension("ok")) }

    /// The separated voice that belongs to a working file.
    func voice(of pcm: URL) -> URL { pcm.deletingPathExtension().appendingPathExtension("voice") }

    /// The separated drums and bass that belong to a working file.
    func drums(of pcm: URL) -> URL { pcm.deletingPathExtension().appendingPathExtension("drums") }
    func bass(of pcm: URL) -> URL { pcm.deletingPathExtension().appendingPathExtension("bass") }

    /// The waveform of the separated parts that belongs to a working file.
    func partsWaveform(of pcm: URL) -> URL { pcm.deletingPathExtension().appendingPathExtension("partswave") }

    /// The voice, drums, bass and their waveform that belong to a working file.
    private func parts(of pcm: URL) -> [URL] { [voice(of: pcm), drums(of: pcm), bass(of: pcm), partsWaveform(of: pcm)] }

    func isComplete(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.appendingPathExtension("ok").path) }

    func remove(_ pcm: URL) {
        for part in parts(of: pcm) {
            for url in [part, part.appendingPathExtension("ok")] { try? FileManager.default.removeItem(at: url) }
        }
        try? FileManager.default.removeItem(at: pcm.appendingPathExtension("ok"))
        try? FileManager.default.removeItem(at: pcm)
    }

    /// Deletes everything that is complete and not in use. Other files are still being written.
    func empty(keeping: Set<URL>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let keep = Set(keeping.map(\.lastPathComponent))
        for url in files where url.pathExtension == "pcm" && isComplete(url) && !keep.contains(url.lastPathComponent) { remove(url) }
    }

    /// Bytes on disk.
    func used() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    /// Deletes the files that were not used for longest. Files that are playing stay readable
    /// for the engine, but are kept anyway for a restart.
    func prune(keeping: Set<URL>, limit: Int64) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        let keep = Set(keeping.map(\.lastPathComponent))
        var total: Int64 = 0
        let sorted = files.filter { $0.pathExtension == "pcm" }.compactMap { url -> (URL, Date, Int64)? in
            guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
            let parts = self.parts(of: url).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            return (url, v.contentModificationDate ?? .distantPast, Int64((v.fileSize ?? 0) + parts))
        }.sorted { $0.1 > $1.1 }
        for (url, _, size) in sorted {
            total += size
            if total > limit, !keep.contains(url.lastPathComponent) { remove(url) }
        }
    }
}
