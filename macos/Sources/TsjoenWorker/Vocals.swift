import AudioToolbox
import AVFoundation
import TsjoenC

/// Separates the voice from a decoded track with the sound isolation built into macOS.
///
/// The result is written from front to back while it is made, about forty times faster than the
/// music plays, so it can be used long before it is finished.
struct VoiceSeparator {
    private static let block: AVAudioFrameCount = 4096

    let format: AVAudioFormat

    init?(sampleRate: Double) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else { return nil }
        self.format = format
    }

    /// Runs audio through the isolation unit. `input` fills a buffer and returns false at the
    /// end; `output` gets each block and returns false to stop.
    private func run(wet: Float, input: (AVAudioPCMBuffer) -> Bool, output: (AVAudioPCMBuffer) -> Bool) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let unit = AVAudioUnitEffect(
            audioComponentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        engine.attach(player)
        engine.attach(unit)
        engine.connect(player, to: unit, format: format)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
        AudioUnitSetParameter(unit.audioUnit, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0, 0, 0)  // high quality
        AudioUnitSetParameter(unit.audioUnit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0, wet, 0)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: Self.block)
        try engine.start()
        defer { engine.stop() }
        player.play()
        guard let rendered = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.block) else { throw DecodeError(errorDescription: "Out of memory.") }
        // Keep two pieces queued, so the player never runs dry between them.
        let piece: AVAudioFrameCount = 65_536
        var queued: AVAudioFramePosition = 0
        var done: AVAudioFramePosition = 0
        while true {
            while queued - done < Int64(piece) * 2 {
                guard let next = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: piece) else { throw DecodeError(errorDescription: "Out of memory.") }
                next.frameLength = piece
                for c in 0..<2 { next.floatChannelData?[c].update(repeating: 0, count: Int(piece)) }
                _ = input(next)
                player.scheduleBuffer(next, completionHandler: nil)
                queued += Int64(piece)
            }
            guard try engine.renderOffline(Self.block, to: rendered) == .success else { throw DecodeError(errorDescription: "macOS could not separate the voice.") }
            done += Int64(rendered.frameLength)
            if !output(rendered) { return }
        }
    }

    /// Frames by which the unit delays the sound. Measured with a click on its dry path, which
    /// has the same delay, because the unit does not report it and macOS may change it.
    func delay() throws -> Int? {
        var sent = false
        var loudest: (at: Int, level: Float) = (0, 0)
        var seen = 0
        try run(wet: 0) { buffer in
            if !sent { for c in 0..<2 { buffer.floatChannelData?[c][0] = 0.5 } }
            sent = true
            return true
        } output: { block in
            guard let x = block.floatChannelData?[0] else { return false }
            for i in 0..<Int(block.frameLength) where abs(x[i]) > loudest.level { loudest = (seen + i, abs(x[i])) }
            seen += Int(block.frameLength)
            return seen < Int(format.sampleRate)
        }
        return loudest.level > 0.05 ? loudest.at : nil
    }

    /// Writes the voice of `samples` (interleaved stereo) to `writer`, in step with the original.
    /// `started` is called when the first part can be used.
    func separate(_ samples: UnsafePointer<Float>, frames: Int, to writer: OpaquePointer, started: () -> Void) throws {
        guard let delay = try delay() else { throw DecodeError(errorDescription: "macOS could not separate the voice.") }
        var read = 0
        var skip = delay
        var written = 0
        var full = false
        var interleaved = [Float](repeating: 0, count: Int(Self.block) * 2)
        try run(wet: 100) { buffer in
            let n = min(Int(buffer.frameLength), frames - read)
            guard n > 0, let channels = buffer.floatChannelData else { return false }
            for i in 0..<n {
                channels[0][i] = samples[(read + i) * 2]
                channels[1][i] = samples[(read + i) * 2 + 1]
            }
            read += n
            return true
        } output: { block in
            guard let channels = block.floatChannelData else { return false }
            let length = Int(block.frameLength)
            let from = min(skip, length)
            skip -= from
            let n = min(length - from, frames - written)
            if n > 0 {
                for i in 0..<n {
                    interleaved[i * 2] = channels[0][from + i]
                    interleaved[i * 2 + 1] = channels[1][from + i]
                }
                guard tsj_pcm_write(writer, interleaved, UInt64(n)) else {
                    full = true
                    return false
                }
                if written == 0 { started() }
                written += n
            }
            return written < frames
        }
        if full { throw DecodeError.noRoom }
    }
}

/// `tsjoen-worker --vocals <working file> <voice file>`
func separateVocals(_ pcm: String, to target: String) throws {
    var rate: UInt32 = 0
    var frames: UInt64 = 0
    guard let reader = tsj_pcm_open(pcm, &rate, &frames) else {
        throw DecodeError(errorDescription: "This track is not ready for separating its voice.")
    }
    defer { tsj_pcm_close(reader) }
    guard let samples = tsj_pcm_samples(reader), let separator = VoiceSeparator(sampleRate: Double(rate)) else {
        throw DecodeError(errorDescription: "This track is not ready for separating its voice.")
    }
    guard let writer = tsj_pcm_create(target, rate, frames) else {
        throw DecodeError.noRoom
    }
    // Finishing would mark a half-made file as complete, so on failure it is left as it is.
    try separator.separate(samples, frames: Int(frames), to: writer) { report(.opened(sampleRate: Double(rate), frames: Int64(frames))) }
    guard tsj_pcm_finish(writer) else { throw DecodeError.noRoom }
    report(.decoded)
}
