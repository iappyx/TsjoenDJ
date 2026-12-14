import Foundation
import Observation
import TsjoenCore

/// Sixteen pads with sounds, in four banks. What is on them is remembered.
@MainActor @Observable
final class SamplerModel {
    struct PadSound: Codable, Equatable {
        var name: String
        /// Decoded sound in the sampler folder.
        var pcm: String
        var mode = Mode.oneShot
        var gain: Float = 0
        /// Tempo of a loop, so it follows the music; grabs have one.
        var bpm: Double?

        enum Mode: String, Codable, CaseIterable, Identifiable {
            case oneShot = "Play Once"
            case hold = "Play While Held"
            case loop = "Loop"
            var id: String { rawValue }
        }
    }

    static let size = 16
    static let bankNames = ["A", "B", "C", "D"]
    private(set) var banks: [[PadSound?]] = Array(repeating: Array(repeating: nil, count: size), count: bankNames.count)
    /// The bank on the pads now.
    /// Remembered, because an engine that keeps running across an app restart still has this bank.
    var bank = 0 {
        didSet {
            guard bank != oldValue, banks.indices.contains(bank) else { return }
            try? Data("\(bank)".utf8).write(to: bankFile, options: .atomic)
            for i in 0..<Self.size {
                if banks[bank][i] == nil { player?.clearSample(slot: UInt8(i)) } else { send(i) }
            }
        }
    }
    var pads: [PadSound?] { banks[bank] }
    /// A grab on its way: the pad it is for stays reserved until the engine answers.
    struct Grab {
        var bank: Int
        var slot: Int
        var pcm: String
        var beats: Float
        var asked: Date
    }
    /// Grabs on their way, oldest first. The engine answers every one, also when it fails.
    @ObservationIgnored private(set) var grabbing: [Grab] = []
    /// Seconds after which a grab without an answer no longer holds its pad.
    static let grabTimeout: TimeInterval = 15
    /// Bit per pad that sounds.
    private(set) var playing: UInt64 = 0
    private(set) var isPreparing = false
    var level: Float = 0.8 { didSet { if level != oldValue { player?.samplerLevel(level: level) } } }
    @ObservationIgnored var player: Player?
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let report: (String) -> Void

    private var file: URL { folder.appending(path: "pads.json") }
    private var bankFile: URL { folder.appending(path: "bank.txt") }

    init(folder: URL, report: @escaping (String) -> Void) {
        self.folder = folder
        self.report = report
        // An engine that keeps running across an app restart still has the bank that was on the pads.
        if let text = try? String(contentsOf: bankFile, encoding: .utf8), let n = Int(text), banks.indices.contains(n) { bank = n }
        guard let data = try? Data(contentsOf: file) else { return }
        if let saved = try? JSONDecoder().decode([[PadSound?]].self, from: data) {
            for (b, pads) in saved.prefix(banks.count).enumerated() { for (i, p) in pads.prefix(Self.size).enumerated() { banks[b][i] = p } }
        } else if let old = try? JSONDecoder().decode([PadSound?].self, from: data) {
            // Saved by a version with eight pads: they go in bank A.
            for (i, p) in old.prefix(Self.size).enumerated() { banks[0][i] = p }
        }
    }

    /// Brings the engine up to date; on the very first start, makes the built-in sounds.
    func connect(engineHasSounds: Bool) {
        if !FileManager.default.fileExists(atPath: file.path) {
            fillWithBuiltIn()
        } else if !engineHasSounds {
            for i in pads.indices where pads[i] != nil { send(i) }
        }
    }

    func update(_ mask: UInt64) { if mask != playing { playing = mask } }

    /// Plays pad `i` (0–15) of the bank on the pads. Other numbers do nothing.
    func press(_ i: Int, _ down: Bool) {
        guard (0..<Self.size).contains(i) else { return }
        player?.sample(slot: UInt8(i), pressed: down)
    }
    func stopAll() { player?.stopSamples() }

    func set(_ i: Int, _ change: (inout PadSound) -> Void) {
        guard pads.indices.contains(i), var pad = pads[i] else { return }
        change(&pad)
        banks[bank][i] = pad
        send(i)
        save()
    }

    func clear(_ i: Int) {
        guard pads.indices.contains(i) else { return }
        let old = pads[i]
        banks[bank][i] = nil
        player?.clearSample(slot: UInt8(i))
        save()
        if let old { removeIfUnused(old.pcm) }
    }

    /// Deletes a decoded sound unless a pad or a grab on its way still uses it.
    private func removeIfUnused(_ pcm: String) {
        guard !banks.joined().contains(where: { $0?.pcm == pcm }), !grabbing.contains(where: { $0.pcm == pcm }) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: pcm))
    }

    /// Puts any audio file on a pad. It is decoded once and kept, so the original may move.
    func load(_ source: URL, on i: Int, bank target: Int? = nil, name: String? = nil) async {
        guard (0..<Self.size).contains(i) else { return }
        // The bank may change while the file is decoded; the sound goes where it was dropped.
        let b = target ?? bank
        let pcm = "\(UUID().uuidString.prefix(8)).pcm"
        let file = folder.appending(path: pcm)
        let wave = file.deletingPathExtension().appendingPathExtension("wave")
        var problem: String?
        for await message in Worker.run(source: source.path, pcm: file, waveform: wave, analyze: false, urgent: true) {
            if case .failed(let reason) = message { problem = reason }
        }
        try? FileManager.default.removeItem(at: wave)
        if let problem { return report(problem) }
        let old = banks[b][i]
        banks[b][i] = PadSound(name: name ?? source.deletingPathExtension().lastPathComponent, pcm: pcm, mode: old?.mode ?? .oneShot, gain: old?.gain ?? 0)
        if b == bank { send(i) }
        save()
        // The engine has its own hold on the old file until the new one is in place.
        if let old { removeIfUnused(old.pcm) }
    }

    /// Stack: where a sound caught from a deck is written, before it goes on a pad.
    func newCatchFile() -> (name: String, url: URL) {
        let pcm = "\(UUID().uuidString.prefix(8)).pcm"
        return (pcm, folder.appending(path: pcm))
    }

    /// Stack: puts a caught sound (`pcm` in the sampler folder) on the first empty pad of this bank
    /// that has a key, or else any empty pad. Returns the pad, or nil when the bank is full.
    @discardableResult
    func placeCaught(_ pcm: String, name: String, bpm: Double?) -> Int? {
        let order = Array(0..<8) + Array(8..<Self.size)
        guard let i = order.first(where: { i in pads[i] == nil && !grabbing.contains { $0.bank == bank && $0.slot == i } }) else {
            removeIfUnused(pcm)
            return nil
        }
        banks[bank][i] = PadSound(name: name, pcm: pcm, mode: .oneShot, gain: 0, bpm: bpm)
        send(i)
        save()
        return i
    }

    func fillWithBuiltIn() {
        guard !isPreparing else { return }
        isPreparing = true
        let sources = folder.appending(path: "Built-in", directoryHint: .isDirectory)
        Task {
            let made = await Task.detached { (try? writeSounds(folder: sources.path)) ?? [] }.value
            bank = 0
            for (i, sound) in made.prefix(8).enumerated() { await load(URL(fileURLWithPath: sound.file), on: i, bank: 0, name: sound.name) }
            isPreparing = false
        }
    }

    private func send(_ i: Int) {
        guard let pad = pads[i] else { return }
        let mode: PadSoundMode =
            switch pad.mode {
            case .oneShot: .oneShot
            case .hold: .hold
            case .loop: .loop
            }
        player?.setSample(slot: UInt8(i), pcm: folder.appending(path: pad.pcm).path, gainDb: pad.gain, mode: mode, bpm: pad.bpm)
    }

    /// Takes the last `beats` of the mix onto the first empty pad of this bank, as a loop. The pad
    /// is reserved right away, so a second grab before the first is in goes to the next pad.
    func grab(_ beats: Float) {
        grabbing.removeAll { Date.now.timeIntervalSince($0.asked) > Self.grabTimeout }
        let reserved = Set(grabbing.filter { $0.bank == bank }.map(\.slot))
        guard let i = pads.indices.first(where: { pads[$0] == nil && !reserved.contains($0) }) else {
            return report("All pads of bank \(Self.bankNames[bank]) are full. Empty one, or grab in another bank.")
        }
        let pcm = "\(UUID().uuidString.prefix(8)).pcm"
        grabbing.append(Grab(bank: bank, slot: i, pcm: pcm, beats: beats, asked: .now))
        player?.grab(slot: UInt8(i), beats: beats, pcm: folder.appending(path: pcm).path)
    }

    /// The engine's answer to the grab onto pad `slot` saved at `pcm`: on that pad of the pads it
    /// plays now, as a loop at `bpm`, or `nil` when it failed (the engine says why). Either way
    /// the pad is free again for the next grab.
    func grabbed(_ slot: Int, pcm: String, bpm: Double?) {
        let file = URL(fileURLWithPath: pcm).lastPathComponent
        guard let n = grabbing.firstIndex(where: { $0.slot == slot && $0.pcm == file }) else { return }
        let grab = grabbing.remove(at: n)
        guard let bpm else { return removeIfUnused(grab.pcm) }
        guard banks.indices.contains(grab.bank), (0..<Self.size).contains(slot) else { return }
        let length = grab.beats >= 1 ? "\(Int(grab.beats)) \(grab.beats == 1 ? "beat" : "beats")" : "1/\(Int(1 / max(grab.beats, 0.001))) beat"
        let old = banks[grab.bank][slot]
        banks[grab.bank][slot] = PadSound(name: "Grab, \(length)", pcm: grab.pcm, mode: .loop, gain: 0, bpm: bpm)
        if grab.bank != bank {
            // Another bank is on the pads now: give the engine back what this one has there.
            if pads[slot] == nil { player?.clearSample(slot: UInt8(slot)) } else { send(slot) }
        }
        save()
        if let old { removeIfUnused(old.pcm) }
    }

    private func save() { try? JSONEncoder().encode(banks).write(to: file, options: .atomic) }
}
