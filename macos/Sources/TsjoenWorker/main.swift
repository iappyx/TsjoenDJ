// The worker: one process per track, so a damaged file can never hurt the app or the music.
//
// Usage: tsjoen-worker <audio file> <working file> <waveform file> [--analyze]
//        tsjoen-worker --vocals <working file> <voice file>
//        tsjoen-worker --stems <working file> <drums file> <bass file> <model folder>
// Reports on standard output, one JSON object per line (see WorkerMessage).
import AVFoundation
import Foundation
import MusicUnderstanding
import TsjoenC
import TsjoenCore

enum WorkerMessage: Codable {
    /// The working file exists and fills up; the track can be loaded.
    case opened(sampleRate: Double, frames: Int64)
    case decoded
    case waveform
    case analysis(Analysis)
    case failed(String)
}

func report(_ message: WorkerMessage) {
    guard var line = try? JSONEncoder().encode(message) else { return }
    line.append(0x0A)
    FileHandle.standardOutput.write(line)
}

struct DecodeError: LocalizedError {
    let errorDescription: String?
    /// How it starts must match `Worker.diskFull` in the app.
    static let noRoom = DecodeError(errorDescription: "There is no room on the disk. Make some room and load the track again.")
}

extension Error {
    /// What went wrong in words, without the type names the bridge adds.
    var words: String {
        if let core = self as? CoreError, case .Message(let message) = core { return message }
        return localizedDescription
    }
}

/// How far a copy has come, shared between the copying thread and the one that watches it.
final class CopyProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    private var result: Bool?
    func add(_ n: Int) { lock.withLock { bytes += n } }
    func end(_ ok: Bool) { lock.withLock { result = ok } }
    var state: (bytes: Int, result: Bool?) { lock.withLock { (bytes, result) } }
}

/// For journeys only: the music acts as if it is on a network drive (`asleep`: one that stopped
/// answering). Not in published builds.
let testDrive: String? = {
    #if TSJOEN_NO_HARNESS
    nil
    #else
    ProcessInfo.processInfo.environment["TSJOEN_TEST_DRIVE"]
    #endif
}()

/// Copies a file with reads of 4 MB, which a network drive serves at full speed.
func copyInLargePieces(_ from: URL, to: URL, progress: CopyProgress) -> Bool {
    guard let input = try? FileHandle(forReadingFrom: from), FileManager.default.createFile(atPath: to.path, contents: nil),
        let output = try? FileHandle(forWritingTo: to)
    else { return false }
    defer {
        try? input.close()
        try? output.close()
    }
    // For journeys: a network drive that went to sleep before the first byte.
    while testDrive == "asleep" { Thread.sleep(forTimeInterval: 60) }
    while true {
        guard let piece = try? input.read(upToCount: 4 << 20) else { return false }
        if piece.isEmpty { return true }
        guard (try? output.write(contentsOf: piece)) != nil else { return false }
        progress.add(piece.count)
    }
}

/// Copies on a thread of its own and gives up when nothing arrives for `patience` seconds, as
/// when a network drive went to sleep. Returns nil when it gave up.
func copyWatched(_ from: URL, to: URL, patience: TimeInterval = 20) -> Bool? {
    let progress = CopyProgress()
    Thread { progress.end(copyInLargePieces(from, to: to, progress: progress)) }.start()
    var last = (bytes: -1, at: Date())
    while true {
        let now = progress.state
        if let result = now.result { return result }
        if now.bytes != last.bytes {
            last = (now.bytes, Date())
        } else if Date().timeIntervalSince(last.at) > patience {
            return nil
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

/// Opens a file for decoding. Opening an MP3 reads through all of it, which over a network drive
/// takes seconds, so each file is opened once.
func openAudio(_ url: URL) -> AVAudioFile? {
    try? AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
}

/// Decodes to interleaved stereo at the file's own sample rate.
func decode(_ opened: AVAudioFile?, from source: URL, to pcm: String) throws {
    guard let file = opened else {
        throw DecodeError(
            errorDescription: "“\(URL(fileURLWithPath: CommandLine.arguments[1]).lastPathComponent)” can’t be played. It may be damaged or copy-protected.")
    }
    let format = file.processingFormat
    guard (8000...384_000).contains(format.sampleRate) else {
        throw DecodeError(
            errorDescription: "“\(URL(fileURLWithPath: CommandLine.arguments[1]).lastPathComponent)” has a sample rate Tsjoen DJ can’t play.")
    }
    // A damaged or crafted file can announce far more audio than it holds. Decode at most eight
    // hours, and no more than 256 frames per byte of the file, which is far beyond what any real
    // codec packs into a byte; the working file ends where the audio really ends.
    let bytes = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    let rate = Int64(format.sampleRate)
    let perBytes = bytes > Int64.max / 256 ? Int64.max : bytes * 256
    let limit = min(rate * 8 * 3600, max(perBytes, rate * 60))
    let length = min(file.length, limit)
    let chunk: AVAudioFrameCount = 65_536
    guard length > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
        throw DecodeError(errorDescription: "This file contains no audio.")
    }
    guard let writer = tsj_pcm_create(pcm, UInt32(format.sampleRate), UInt64(length)) else {
        throw DecodeError.noRoom
    }
    var interleaved = [Float](repeating: 0, count: Int(chunk) * 2)
    var announced = false
    while file.framePosition < length {
        do {
            try file.read(into: buffer, frameCount: chunk)
        } catch {
            // A damaged end should not make the rest unplayable.
            if announced { break }
            throw error
        }
        let n = Int(buffer.frameLength)
        guard n > 0, let channels = buffer.floatChannelData else { break }
        let left = channels[0]
        let right = format.channelCount > 1 ? channels[1] : channels[0]
        // A damaged sample that is not a number becomes silence.
        for i in 0..<n {
            interleaved[i * 2] = left[i].isFinite ? left[i] : 0
            interleaved[i * 2 + 1] = right[i].isFinite ? right[i] : 0
        }
        guard tsj_pcm_write(writer, interleaved, UInt64(n)) else { throw DecodeError.noRoom }
        if !announced {
            announced = true
            report(.opened(sampleRate: format.sampleRate, frames: length))
        }
    }
    // Not after an error above: that would mark a broken file as complete.
    guard tsj_pcm_finish(writer) else { throw DecodeError.noRoom }
}

/// Asks macOS what it hears. Without an answer our own beat tracker takes over.
func listen(to source: URL) async -> Hints {
    var hints = Hints(
        beats: [], bars: [], sections: [], drums: [], bass: [], vocals: [], tonic: nil, minor: false)
    guard
        let session = try? await MusicUnderstandingSession(asset: AVURLAsset(url: source)),
        let result = try? await session.analyze(for: [.rhythm, .key, .structure, .instrumentActivity])
    else { return hints }
    hints.beats = result.rhythm?.beats.map(\.seconds) ?? []
    hints.bars = result.rhythm?.bars.map(\.seconds) ?? []
    hints.sections = result.structure?.sections.map(\.start.seconds) ?? []
    func ranges(_ instrument: InstrumentActivityResult.Instrument) -> [TimeRange] {
        (result.instrumentActivity?.ranges[instrument] ?? []).map {
            TimeRange(start: $0.start.seconds, end: $0.end.seconds)
        }
    }
    hints.drums = ranges(.drum)
    hints.bass = ranges(.bass)
    hints.vocals = ranges(.vocal)
    // The key that lasts longest is the key of the track.
    var totals: [KeyResult.KeySignature: Double] = [:]
    for r in result.key?.ranges ?? [] { totals[r.value, default: 0] += r.range.duration.seconds }
    if let key = totals.max(by: { $0.value < $1.value })?.key {
        hints.tonic = pitchClass(key.tonic)
        hints.minor = key.mode == .minor
    }
    return hints
}

func pitchClass(_ tonic: KeyResult.Tonic) -> UInt8 {
    switch tonic {
    case .c: 0
    case .cSharp, .dFlat: 1
    case .d: 2
    case .dSharp, .eFlat: 3
    case .e: 4
    case .f: 5
    case .fSharp, .gFlat: 6
    case .g: 7
    case .gSharp, .aFlat: 8
    case .a: 9
    case .aSharp, .bFlat: 10
    case .b: 11
    }
}

let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    FileHandle.standardError.write(Data("usage: tsjoen-worker <audio> <pcm> <waveform> [--analyze]\n".utf8))
    exit(2)
}
if arguments[1] == "--vocals" {
    do {
        try separateVocals(arguments[2], to: arguments[3])
        exit(0)
    } catch {
        report(.failed(error.localizedDescription))
        exit(1)
    }
}
if arguments[1] == "--stems", arguments.count >= 6 {
    do {
        try separateStems(arguments[2], drums: arguments[3], bass: arguments[4], model: arguments[5])
        exit(0)
    } catch {
        report(.failed(error.localizedDescription))
        exit(1)
    }
}
var source = URL(fileURLWithPath: arguments[1])
var copy: URL?
// Over a network drive the decoder's many small reads each wait for the network, and a track
// can take a minute. Reading the file in large pieces to a local copy takes a second or two.
let onNetwork = (try? source.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == false
if onNetwork || testDrive != nil {
    // Next to the working file, where the app removes it also when this worker is stopped.
    let local = URL(fileURLWithPath: "\(arguments[2]).source.\(source.pathExtension)")
    switch copyWatched(source, to: local) {
    case true?: (source, copy) = (local, local)
    case false?: try? FileManager.default.removeItem(at: local)
    case nil:
        try? FileManager.default.removeItem(at: local)
        report(.failed("The music drive does not answer, so “\(source.lastPathComponent)” can’t be read. Check that the drive is connected and awake, then try again."))
        exit(1)
    }
}
var opened = openAudio(source)
if opened == nil, let cleaned = Mp3Repair.cleaned(source) {
    if let copy { try? FileManager.default.removeItem(at: copy) }
    (source, copy) = (cleaned, cleaned)
    opened = openAudio(cleaned)
}
let (pcm, waveform) = (arguments[2], arguments[3])
/// Ends the worker and removes the cleaned copy, if there is one.
@MainActor func finish(_ status: Int32) -> Never {
    if let copy { try? FileManager.default.removeItem(at: copy) }
    exit(status)
}
do {
    try decode(opened, from: source, to: pcm)
    report(.decoded)
    if !FileManager.default.fileExists(atPath: waveform) {
        try writeWaveform(pcm: pcm, to: waveform)
    }
    report(.waveform)
    if arguments.contains("--analyze") {
        // Apple's part takes longest and does not change when ours improves, so it is kept.
        let store = URL(fileURLWithPath: waveform).deletingPathExtension().appendingPathExtension("hints")
        let hints: Hints
        if let data = try? Data(contentsOf: store), let known = try? JSONDecoder().decode(Hints.self, from: data) {
            hints = known
        } else {
            hints = await listen(to: source)
            if !hints.beats.isEmpty { try? JSONEncoder().encode(hints).write(to: store, options: .atomic) }
        }
        report(.analysis(try analyze(pcm: pcm, waveform: waveform, hints: hints)))
    }
} catch {
    report(.failed(error.words))
    finish(1)
}
finish(0)
