import Accelerate
import AVFoundation
import Foundation
import TsjoenC

/// Audio at the network's 44.1 kHz, read from a decoded track at its own rate, in order.
private final class Feed {
    private let samples: UnsafePointer<Float>
    private let frames: Int
    private var read = 0
    private let converter: AVAudioConverter?
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private var buffer: AVAudioPCMBuffer?

    init(_ samples: UnsafePointer<Float>, frames: Int, rate: Double) throws {
        (self.samples, self.frames) = (samples, frames)
        guard let input = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
            let output = AVAudioFormat(standardFormatWithSampleRate: StemSplitter.rate, channels: 2)
        else { throw StemSplitter.failed }
        (self.input, self.output) = (input, output)
        if rate == StemSplitter.rate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: input, to: output) else { throw StemSplitter.failed }
            c.sampleRateConverterQuality = .max
            c.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter = c
        }
    }

    /// Fills `into` with the next `count` frames, interleaved stereo; silence after the end.
    func next(_ count: Int, into: UnsafeMutablePointer<Float>) throws {
        into.update(repeating: 0, count: count * 2)
        guard let converter else {
            let n = max(0, min(count, frames - read))
            into.update(from: samples + read * 2, count: n * 2)
            read += n
            return
        }
        var done = 0
        while done < count {
            let want = AVAudioFrameCount(min(count - done, 65_536))
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: want) else { throw StemSplitter.failed }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { [self] n, state in
                let m = min(Int(n), frames - read)
                guard m > 0 else {
                    state.pointee = .endOfStream
                    return nil
                }
                if buffer == nil || buffer?.frameCapacity ?? 0 < AVAudioFrameCount(m) {
                    buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(m))
                }
                guard let b = buffer, let ch = b.floatChannelData else {
                    state.pointee = .endOfStream
                    return nil
                }
                b.frameLength = AVAudioFrameCount(m)
                for i in 0..<m {
                    ch[0][i] = samples[(read + i) * 2]
                    ch[1][i] = samples[(read + i) * 2 + 1]
                }
                read += m
                state.pointee = .haveData
                return b
            }
            guard status != .error, let ch = out.floatChannelData else { throw StemSplitter.failed }
            let n = Int(out.frameLength)
            for i in 0..<n {
                into[(done + i) * 2] = ch[0][i]
                into[(done + i) * 2 + 1] = ch[1][i]
            }
            done += n
            if status == .endOfStream || n == 0 { return }
        }
    }
}

/// Writes one separated instrument at the track's own rate, exactly as long as the track.
private final class Sink {
    private let writer: OpaquePointer
    private let frames: Int
    private var written = 0
    private let converter: AVAudioConverter?
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private var interleaved: [Float] = []

    init(_ writer: OpaquePointer, frames: Int, rate: Double) throws {
        (self.writer, self.frames) = (writer, frames)
        guard let input = AVAudioFormat(standardFormatWithSampleRate: StemSplitter.rate, channels: 2),
            let output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)
        else { throw StemSplitter.failed }
        (self.input, self.output) = (input, output)
        if rate == StemSplitter.rate {
            converter = nil
        } else {
            guard let c = AVAudioConverter(from: input, to: output) else { throw StemSplitter.failed }
            c.sampleRateConverterQuality = .max
            c.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            converter = c
        }
    }

    var isFull: Bool { written >= frames }

    private func write(_ samples: UnsafePointer<Float>, _ count: Int) throws {
        let n = min(count, frames - written)
        guard n > 0 else { return }
        guard tsj_pcm_write(writer, samples, UInt64(n)) else { throw DecodeError.noRoom }
        written += n
    }

    /// Takes `count` frames at 44.1 kHz, interleaved stereo; `nil` at the end.
    func take(_ samples: UnsafePointer<Float>?, _ count: Int) throws {
        guard let converter else {
            if let samples { try write(samples, count) }
            return
        }
        var given = samples == nil
        var piece: AVAudioPCMBuffer?
        if let samples {
            guard let b = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(max(count, 1))), let ch = b.floatChannelData else {
                throw StemSplitter.failed
            }
            b.frameLength = AVAudioFrameCount(count)
            for i in 0..<count {
                ch[0][i] = samples[i * 2]
                ch[1][i] = samples[i * 2 + 1]
            }
            piece = b
        }
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 65_536) else { throw StemSplitter.failed }
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, state in
                if given {
                    state.pointee = samples == nil ? .endOfStream : .noDataNow
                    return nil
                }
                given = true
                state.pointee = .haveData
                return piece
            }
            guard status != .error, let ch = out.floatChannelData else { throw StemSplitter.failed }
            let n = Int(out.frameLength)
            if interleaved.count < n * 2 { interleaved = [Float](repeating: 0, count: n * 2) }
            for i in 0..<n {
                interleaved[i * 2] = ch[0][i]
                interleaved[i * 2 + 1] = ch[1][i]
            }
            try write(interleaved, n)
            if status != .haveData || n == 0 { break }
        }
    }

    /// Pads with silence where rate conversion came out a frame short.
    func finish() throws {
        let zeros = [Float](repeating: 0, count: 8192)
        while written < frames { try write(zeros, min(4096, frames - written)) }
    }
}

/// Splits drums and bass from a track with `StemNetwork`, in pieces of about twelve seconds
/// from front to back, so the start can be used long before the end is done.
///
/// The spectrum is made as Deezer made it for training: 4096-sample Hann frames every 1024
/// samples at 44.1 kHz, after a frame of silence. The network sees up to 11 kHz; above that the
/// drums keep the share they have just below it (cymbals), and the bass gets nothing.
struct StemSplitter {
    static let rate = 44_100.0
    static let failed = DecodeError(errorDescription: "Drums and bass could not be separated from this track.")

    private static let size = 4096
    private static let hop = 1024
    private static let half = size / 2
    /// Frames the network sees at once, and the samples they move forward.
    private static let frames = StemNetwork.frames
    private static let step = frames * hop
    /// Samples a piece reaches past the next one's start.
    private static let tail = size - hop

    let network: StemNetwork

    func split(_ samples: UnsafePointer<Float>, frames total: Int, rate: Double, drums: OpaquePointer, bass: OpaquePointer, started: () -> Void) throws {
        let size = Self.size, hop = Self.hop, half = Self.half, bins = StemNetwork.bins
        let feed = try Feed(samples, frames: total, rate: rate)
        let sinks = [try Sink(drums, frames: total, rate: rate), try Sink(bass, frames: total, rate: rate)]
        let length = Int((Double(total) * Self.rate / rate).rounded(.up))
        // The frame of silence in front, then the track, then the last frame's overhang.
        let pieces = (length + size + Self.step - 1) / Self.step
        guard let forward = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD),
            let inverse = vDSP_DFT_zrop_CreateSetup(forward, vDSP_Length(size), .INVERSE)
        else { throw Self.failed }
        defer {
            vDSP_DFT_DestroySetup(inverse)
            vDSP_DFT_DestroySetup(forward)
        }
        let window = (0..<size).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size))) }
        // Overlap-add of Hann frames squared every quarter frame adds up to 1.5.
        let synthesis = window.map { $0 / 1.5 / Float(2 * size) }
        let span = Self.step + Self.tail
        let signal = UnsafeMutablePointer<Float>.allocate(capacity: span * 2)
        let sums = [UnsafeMutablePointer<Float>.allocate(capacity: span * 2), UnsafeMutablePointer<Float>.allocate(capacity: span * 2)]
        defer {
            signal.deallocate()
            sums.forEach { $0.deallocate() }
        }
        for buffer in [signal] + sums { buffer.initialize(repeating: 0, count: span * 2) }
        // Spectra as vDSP packs them, per frame and channel: real and imaginary halves.
        var real = [Float](repeating: 0, count: Self.frames * 2 * half)
        var imag = real
        var magnitudes = [Float](repeating: 0, count: Self.frames * bins * 2)
        var even = [Float](repeating: 0, count: half), odd = even, re = even, im = even
        var skip = size
        var opened = false
        for piece in 0..<pieces {
            if piece == 0 {
                try feed.next(span - size, into: signal + size * 2)
            } else {
                signal.update(from: signal + Self.step * 2, count: Self.tail * 2)
                try feed.next(Self.step, into: signal + Self.tail * 2)
            }
            for f in 0..<Self.frames {
                for c in 0..<2 {
                    for t in 0..<half {
                        even[t] = signal[(f * hop + 2 * t) * 2 + c] * window[2 * t]
                        odd[t] = signal[(f * hop + 2 * t + 1) * 2 + c] * window[2 * t + 1]
                    }
                    let at = (f * 2 + c) * half
                    vDSP_DFT_Execute(forward, even, odd, &re, &im)
                    real.replaceSubrange(at..<at + half, with: re)
                    imag.replaceSubrange(at..<at + half, with: im)
                    // vDSP gives twice the spectrum; the network was trained on the plain one.
                    magnitudes[(f * bins) * 2 + c] = abs(re[0]) / 2
                    for k in 1..<bins { magnitudes[(f * bins + k) * 2 + c] = (re[k] * re[k] + im[k] * im[k]).squareRoot() / 2 }
                }
            }
            // The GPU's buffers of a piece go before the next one; a long mix has hundreds of pieces.
            let masks = try autoreleasepool { try network.masks(magnitudes) }
            for (s, mask) in [masks.drums, masks.bass].enumerated() {
                for f in 0..<Self.frames {
                    for c in 0..<2 {
                        var above: Float = 0
                        if s == 0 {
                            for k in bins * 3 / 4..<bins { above += mask[(f * bins + k) * 2 + c] }
                            above /= Float(bins / 4)
                        }
                        let at = (f * 2 + c) * half
                        re[0] = real[at] * mask[(f * bins) * 2 + c]
                        im[0] = imag[at] * above
                        for k in 1..<half {
                            let m = k < bins ? mask[(f * bins + k) * 2 + c] : above
                            re[k] = real[at + k] * m
                            im[k] = imag[at + k] * m
                        }
                        vDSP_DFT_Execute(inverse, re, im, &even, &odd)
                        for t in 0..<half {
                            sums[s][(f * hop + 2 * t) * 2 + c] += even[t] * synthesis[2 * t]
                            sums[s][(f * hop + 2 * t + 1) * 2 + c] += odd[t] * synthesis[2 * t + 1]
                        }
                    }
                }
            }
            // What lies before the next piece's first frame is complete.
            let from = min(skip, Self.step)
            skip -= from
            for (sum, sink) in zip(sums, sinks) {
                try sink.take(sum + from * 2, Self.step - from)
                sum.update(from: sum + Self.step * 2, count: Self.tail * 2)
                (sum + Self.tail * 2).update(repeating: 0, count: Self.step * 2)
            }
            if !opened {
                opened = true
                started()
            }
            if sinks.allSatisfy(\.isFull) { break }
        }
        for sink in sinks {
            try sink.take(nil, 0)
            try sink.finish()
        }
    }
}

/// `tsjoen-worker --stems <working file> <drums file> <bass file> <model folder>`
func separateStems(_ pcm: String, drums: String, bass: String, model: String) throws {
    var rate: UInt32 = 0
    var frames: UInt64 = 0
    guard let reader = tsj_pcm_open(pcm, &rate, &frames) else {
        throw DecodeError(errorDescription: "This track is not ready for separating drums and bass.")
    }
    defer { tsj_pcm_close(reader) }
    guard let samples = tsj_pcm_samples(reader), frames > 0 else {
        throw DecodeError(errorDescription: "This track is not ready for separating drums and bass.")
    }
    let folder = URL(fileURLWithPath: model)
    let checkpoint = try Checkpoint(index: folder.appending(path: "model.index"), data: folder.appending(path: "model.data-00000-of-00001"))
    let splitter = StemSplitter(network: try StemNetwork(checkpoint))
    guard let d = tsj_pcm_create(drums, rate, frames), let b = tsj_pcm_create(bass, rate, frames) else {
        throw DecodeError.noRoom
    }
    // Finishing would mark a half-made file as complete, so on failure they are left as they are.
    try splitter.split(samples, frames: Int(frames), rate: Double(rate), drums: d, bass: b) {
        report(.opened(sampleRate: Double(rate), frames: Int64(frames)))
    }
    guard tsj_pcm_finish(d), tsj_pcm_finish(b) else { throw DecodeError.noRoom }
    report(.decoded)
}
