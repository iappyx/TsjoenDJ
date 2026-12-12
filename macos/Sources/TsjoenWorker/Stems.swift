import Accelerate
import AVFoundation
import Foundation
import Metal
import MetalPerformanceShadersGraph
import TsjoenC

/// The weights of a TensorFlow checkpoint: an index (a sorted table of names) and one data file.
struct Checkpoint {
    private struct Entry {
        let shape: [Int]
        let offset: Int
        let size: Int
    }

    private let entries: [String: Entry]
    private let data: Data

    private static let broken = DecodeError(errorDescription: "The drums and bass model is damaged. Remove it in Settings › Mixing and download it again.")

    init(index: URL, data dataFile: URL) throws {
        let table = try Data(contentsOf: index)
        data = try Data(contentsOf: dataFile, options: .alwaysMapped)
        entries = try Self.read(table)
    }

    /// Little-endian float32 values of a tensor, checked against the shape the network expects.
    func floats(_ name: String, shape: [Int]) throws -> Data {
        guard let e = entries[name], e.shape == shape, e.size == shape.reduce(4, *), e.offset >= 0, e.offset + e.size <= data.count else {
            throw Self.broken
        }
        return data.subdata(in: e.offset..<e.offset + e.size)
    }

    // The index is a LevelDB table without compression; each value is a BundleEntryProto.
    private static func read(_ table: Data) throws -> [String: Entry] {
        let bytes = [UInt8](table)
        guard bytes.count >= 48 else { throw broken }
        let footer = Array(bytes[(bytes.count - 48)...])
        guard footer[40...].reversed().reduce(UInt64(0), { $0 << 8 | UInt64($1) }) == 0xdb47_7524_8b80_fb57 else { throw broken }
        var at = 0
        _ = try varint(footer, &at)  // metaindex
        _ = try varint(footer, &at)
        let indexOffset = try varint(footer, &at)
        let indexSize = try varint(footer, &at)
        var entries: [String: Entry] = [:]
        for (_, handle) in try block(bytes, indexOffset, indexSize) {
            var h = 0
            let offset = try varint(handle, &h)
            let size = try varint(handle, &h)
            for (key, value) in try block(bytes, offset, size) where !key.isEmpty {
                guard let name = String(bytes: key, encoding: .utf8) else { throw broken }
                entries[name] = try entry(value)
            }
        }
        return entries
    }

    private static func varint(_ b: [UInt8], _ at: inout Int) throws -> Int {
        var value = 0
        var shift = 0
        while true {
            guard at < b.count, shift < 63 else { throw broken }
            let byte = b[at]
            at += 1
            value |= Int(byte & 0x7f) << shift
            if byte < 0x80 { return value }
            shift += 7
        }
    }

    /// Keys and values of one table block.
    private static func block(_ b: [UInt8], _ offset: Int, _ size: Int) throws -> [([UInt8], [UInt8])] {
        guard size >= 4, offset >= 0, offset + size < b.count, b[offset + size] == 0 else { throw broken }
        let raw = Array(b[offset..<offset + size])
        let restarts = Int(raw[(size - 4)...].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard restarts <= (size - 4) / 4 else { throw broken }
        let end = size - 4 - restarts * 4
        var at = 0
        var key: [UInt8] = []
        var out: [([UInt8], [UInt8])] = []
        while at < end {
            let shared = try varint(raw, &at)
            let own = try varint(raw, &at)
            let length = try varint(raw, &at)
            guard shared <= key.count, at + own + length <= end else { throw broken }
            key = Array(key[..<shared]) + raw[at..<at + own]
            at += own
            out.append((key, Array(raw[at..<at + length])))
            at += length
        }
        return out
    }

    private static func entry(_ b: [UInt8]) throws -> Entry {
        var shape: [Int] = []
        var offset = 0
        var size = 0
        var at = 0
        while at < b.count {
            let tag = try varint(b, &at)
            switch (tag >> 3, tag & 7) {
            case (2, 2):
                let length = try varint(b, &at)
                guard at + length <= b.count else { throw broken }
                let proto = Array(b[at..<at + length])
                at += length
                var p = 0
                while p < proto.count {
                    let t = try varint(proto, &p)
                    guard t == (2 << 3 | 2) else { throw broken }
                    let n = try varint(proto, &p)
                    guard p + n <= proto.count else { throw broken }
                    var d = p
                    var dim = 0
                    while d < p + n {
                        let field = try varint(proto, &d)
                        let v = try varint(proto, &d)
                        if field == (1 << 3) { dim = v }
                    }
                    shape.append(dim)
                    p += n
                }
            case (4, 0): offset = try varint(b, &at)
            case (5, 0): size = try varint(b, &at)
            case (_, 0): _ = try varint(b, &at)
            case (_, 2):
                let length = try varint(b, &at)
                at += length
            case (_, 5): at += 4
            case (_, 1): at += 8
            default: throw broken
            }
        }
        return Entry(shape: shape, offset: offset, size: size)
    }
}

/// Deezer's four-stem network (vocals, drums, bass, other: one U-Net each) on the GPU.
///
/// A. Jansson et al., "Singing voice separation with deep U-Net convolutional networks",
/// ISMIR 2017; R. Hennequin et al., "Spleeter: a fast and efficient music source separation
/// tool with pre-trained models", JOSS 2020. It sees 512 frames of 1024 frequency bins at once.
final class StemNetwork {
    static let frames = 512
    static let bins = 1024

    private let device: MPSGraphDevice
    /// One for all pieces: without it every run makes its own, and their memory is never given back.
    private let queue: any MTLCommandQueue
    private let graph: MPSGraph
    private let input: MPSGraphTensor
    private let drums: MPSGraphTensor
    private let bass: MPSGraphTensor

    private static let noGPU = DecodeError(errorDescription: "This Mac’s graphics chip could not be used to separate drums and bass.")

    init(_ checkpoint: Checkpoint) throws {
        guard let metal = MTLCreateSystemDefaultDevice(), let queue = metal.makeCommandQueue() else { throw Self.noGPU }
        let g = MPSGraph()
        let input = g.placeholder(shape: Self.shape([1, Self.frames, Self.bins, 2]), dataType: .float32, name: nil)
        // Four networks for the four instruments; the masks share the energy between them.
        let outputs = try (0..<4).map { try Self.unet($0, input, g, checkpoint) }
        let powers = outputs.map { g.multiplication($0, $0, name: nil) }
        let tiny = 1e-10
        let total = g.addition(
            powers.dropFirst().reduce(powers[0]) { g.addition($0, $1, name: nil) }, g.constant(tiny, dataType: .float32), name: nil)
        func mask(_ i: Int) -> MPSGraphTensor {
            g.division(g.addition(powers[i], g.constant(tiny / 4, dataType: .float32), name: nil), total, name: nil)
        }
        (device, self.queue, graph, self.input, drums, bass) = (MPSGraphDevice(mtlDevice: metal), queue, g, input, mask(1), mask(2))
    }

    private static func shape(_ s: [Int]) -> [NSNumber] { s.map { NSNumber(value: $0) } }

    private static func name(_ base: String, _ n: Int) -> String { n == 0 ? base : "\(base)_\(n)" }

    private static func unet(_ i: Int, _ input: MPSGraphTensor, _ g: MPSGraph, _ ckpt: Checkpoint) throws -> MPSGraphTensor {
        let filters = [16, 32, 64, 128, 256, 512]
        func constant(_ name: String, _ shape: [Int]) throws -> MPSGraphTensor {
            g.constant(try ckpt.floats(name, shape: shape), shape: Self.shape(shape), dataType: .float32)
        }
        func conv(_ x: MPSGraphTensor, _ n: Int, _ k: Int, _ c: Int, _ o: Int, stride: Int, dilation: Int) throws -> MPSGraphTensor {
            guard
                let d = MPSGraphConvolution2DOpDescriptor(
                    strideInX: stride, strideInY: stride, dilationRateInX: dilation, dilationRateInY: dilation, groups: 1,
                    paddingStyle: .TF_SAME, dataLayout: .NHWC, weightsLayout: .HWIO)
            else { throw noGPU }
            let y = g.convolution2D(x, weights: try constant("\(name("conv2d", n))/kernel", [k, k, c, o]), descriptor: d, name: nil)
            return g.addition(y, try constant("\(name("conv2d", n))/bias", [o]), name: nil)
        }
        func up(_ x: MPSGraphTensor, _ n: Int, _ c: Int, _ o: Int, _ out: [Int]) throws -> MPSGraphTensor {
            guard
                let d = MPSGraphConvolution2DOpDescriptor(
                    strideInX: 2, strideInY: 2, dilationRateInX: 1, dilationRateInY: 1, groups: 1,
                    paddingStyle: .TF_SAME, dataLayout: .NHWC, weightsLayout: .HWIO)
            else { throw noGPU }
            let w = try constant("\(name("conv2d_transpose", n))/kernel", [5, 5, o, c])
            let y = g.convolutionTranspose2D(x, weights: w, outputShape: Self.shape(out), descriptor: d, name: nil)
            return g.addition(y, try constant("\(name("conv2d_transpose", n))/bias", [o]), name: nil)
        }
        // Batch normalisation with the stored statistics, as a scale and an offset.
        func normal(_ x: MPSGraphTensor, _ n: Int, _ c: Int) throws -> MPSGraphTensor {
            let base = name("batch_normalization", n)
            let read = { (part: String) throws -> [Float] in
                try ckpt.floats("\(base)/\(part)", shape: [c]).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            }
            let (gamma, beta, mean, variance) = (try read("gamma"), try read("beta"), try read("moving_mean"), try read("moving_variance"))
            let scale = (0..<c).map { gamma[$0] / (variance[$0] + 0.001).squareRoot() }
            let offset = (0..<c).map { beta[$0] - mean[$0] * scale[$0] }
            func t(_ v: [Float]) -> MPSGraphTensor {
                g.constant(v.withUnsafeBufferPointer { Data(buffer: $0) }, shape: Self.shape([c]), dataType: .float32)
            }
            return g.addition(g.multiplication(x, t(scale), name: nil), t(offset), name: nil)
        }
        func elu(_ x: MPSGraphTensor) -> MPSGraphTensor {
            let zero = g.constant(0, dataType: .float32)
            let below = g.subtraction(g.exponent(with: g.minimum(x, zero, name: nil), name: nil), g.constant(1, dataType: .float32), name: nil)
            return g.select(predicate: g.greaterThan(x, zero, name: nil), trueTensor: x, falseTensor: below, name: nil)
        }
        var x = input
        var skips: [MPSGraphTensor] = []
        var sizes: [(Int, Int)] = []
        var channels = 2
        var (h, w) = (frames, bins)
        for (l, f) in filters.enumerated() {
            let c = try conv(x, 7 * i + l, 5, channels, f, stride: 2, dilation: 1)
            (h, w) = (h / 2, w / 2)
            skips.append(c)
            sizes.append((h, w))
            x = elu(try normal(c, 12 * i + l, f))
            channels = f
        }
        // The decoder starts from the last convolution before its normalisation, as trained.
        var y = skips[5]
        channels = filters[5]
        for l in 0..<6 {
            let o = l < 5 ? filters[4 - l] : 1
            let size = l < 5 ? sizes[4 - l] : (frames, bins)
            let u = try normal(elu(try up(y, 6 * i + l, channels, o, [1, size.0, size.1, o])), 12 * i + 6 + l, o)
            if l < 5 {
                y = g.concatTensors([skips[4 - l], u], dimension: 3, name: nil)
                channels = filters[4 - l] * 2
            } else {
                y = u
            }
        }
        let mask = g.sigmoid(with: try conv(y, 7 * i + 6, 4, 1, 2, stride: 1, dilation: 2), name: nil)
        return g.multiplication(mask, input, name: nil)
    }

    /// Masks for drums and bass, 0 to 1, from magnitudes laid out as [frame][bin][channel].
    func masks(_ magnitudes: [Float]) throws -> (drums: [Float], bass: [Float]) {
        let feed = magnitudes.withUnsafeBufferPointer { Data(buffer: $0) }
        let data = MPSGraphTensorData(device: device, data: feed, shape: Self.shape([1, Self.frames, Self.bins, 2]), dataType: .float32)
        let results = graph.run(with: queue, feeds: [input: data], targetTensors: [drums, bass], targetOperations: nil)
        func read(_ t: MPSGraphTensor) throws -> [Float] {
            guard let r = results[t] else { throw Self.noGPU }
            var out = [Float](repeating: 0, count: magnitudes.count)
            try out.withUnsafeMutableBytes {
                guard let base = $0.baseAddress else { throw Self.noGPU }
                r.mpsndarray().readBytes(base, strideBytes: nil)
            }
            return out
        }
        return (try read(drums), try read(bass))
    }
}
