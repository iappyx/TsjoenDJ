import Metal
import QuartzCore
import simd

/// A colour in linear Display P3 with premultiplied alpha, as the shaders expect it.
public typealias LinearColor = SIMD4<Float>

extension LinearColor {
    /// Scales brightness and alpha together, which fades the colour out.
    public func faded(_ amount: Float) -> LinearColor { self * amount }
}

public struct Quad {
    var rect: SIMD4<Float>
    var color: LinearColor
    var color2: LinearColor
    var radius: Float
    var soft: Float
    var pad = SIMD2<Float>()

    /// `rect` is in pixels from the top left. `to` makes a vertical gradient. `soft` blurs the
    /// edge over that many pixels.
    public init(
        _ x: Float, _ y: Float, _ width: Float, _ height: Float,
        _ color: LinearColor, to color2: LinearColor? = nil, radius: Float = 0, soft: Float = 0
    ) {
        rect = [x, y, width, height]
        self.color = color
        self.color2 = color2 ?? color
        self.radius = min(radius, min(width, height) / 2)
        self.soft = soft
    }
}

struct BackdropUniforms {
    var base, a, b: LinearColor
    var size, level: SIMD2<Float>
    var time, strength: Float
}

struct WaveUniforms {
    var low, mid, high: LinearColor
    /// Levels of music, voice, drums and bass, 0 to 1, for the drawing of separated parts.
    var parts: SIMD4<Float>
    var size: SIMD2<Float>
    var centre, perPixel, playhead, past, headroom, reveal, pulse, gain, beatBin, binsPerBeat: Float
    var count, levels, style, separated, look: UInt32
    var offsets:
        (
            UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
            UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32
        )
}

struct PlatterUniforms {
    var tint: LinearColor
    var size, angle, progress, beat, pulse, playing, hasArt, headroom: Float
}

/// Device, queue and pipelines, shared by all views.
@MainActor
public final class Gpu {
    /// `nil` only on a Mac without Metal, which does not run macOS 27.
    public static let shared = Gpu()

    public let device: any MTLDevice
    let queue: any MTLCommandQueue
    let backdrop, wave, quad, platter: any MTLRenderPipelineState
    static let format = MTLPixelFormat.rgba16Float

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
            let library = try? device.makeLibrary(source: shaderSource, options: nil)
        else { return nil }
        self.device = device
        self.queue = queue
        func pipeline(_ vertex: String, _ fragment: String) -> (any MTLRenderPipelineState)? {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            guard let target = d.colorAttachments[0] else { return nil }
            target.pixelFormat = Gpu.format
            target.isBlendingEnabled = true
            target.sourceRGBBlendFactor = .one
            target.sourceAlphaBlendFactor = .one
            target.destinationRGBBlendFactor = .oneMinusSourceAlpha
            target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        guard let backdrop = pipeline("full_vertex", "backdrop_fragment"),
            let wave = pipeline("full_vertex", "wave_fragment"),
            let quad = pipeline("quad_vertex", "quad_fragment"),
            let platter = pipeline("full_vertex", "platter_fragment")
        else { return nil }
        self.backdrop = backdrop
        self.wave = wave
        self.quad = quad
        self.platter = platter
    }

    /// Uploads artwork as a texture with mipmaps. Drawn by hand into the display's primaries,
    /// so the colours match the rest of the interface.
    public func texture(from image: CGImage) -> (any MTLTexture)? {
        let side = 512
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: side, height: side, mipmapped: true)
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
            let context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let texture = device.makeTexture(descriptor: d)
        else { return nil }
        // Fill the square and crop what sticks out.
        let scale = CGFloat(side) / CGFloat(min(image.width, image.height))
        let (w, h) = (CGFloat(image.width) * scale, CGFloat(image.height) * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        guard let pixels = context.data, let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: pixels, bytesPerRow: side * 4)
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        commands.commit()
        return texture
    }
}

/// Waveform bins on the GPU, with smaller and smaller versions for zooming out.
@MainActor
public final class WaveformData {
    let buffer: any MTLBuffer
    let count: Int
    let offsets: [UInt32]
    /// Brings the loudest bass to full height; at most double.
    let gain: Float
    /// Bins per second of audio.
    public static let rate = 150.0

    /// `bytes` is the file the worker writes: four bytes per bin.
    public init?(bytes: Data) {
        guard let gpu = Gpu.shared, bytes.count >= 4 else { return nil }
        var level = [UInt32](repeating: 0, count: bytes.count / 4)
        let size = level.count * 4
        _ = level.withUnsafeMutableBytes { bytes.copyBytes(to: $0, count: size) }
        count = level.count
        // The 99th percentile, so one click does not shrink a whole track.
        let bass = level.map { $0 & 0xFF }.sorted()
        gain = min(max(255 / Float(max(bass[bass.count * 99 / 100], 1)), 1), 2)
        var all: [UInt32] = []
        var offsets: [UInt32] = []
        while offsets.count < 20 {
            offsets.append(UInt32(all.count))
            all += level
            if level.count < 2 { break }
            let finer = level
            level = (0..<finer.count / 2).map { i in
                let (a, b) = (finer[i * 2], finer[i * 2 + 1])
                var out: UInt32 = 0
                for shift in stride(from: UInt32(0), to: 32, by: 8) {
                    out |= max(a >> shift & 0xFF, b >> shift & 0xFF) << shift
                }
                return out
            }
        }
        self.offsets = offsets
        guard let buffer = gpu.device.makeBuffer(bytes: all, length: all.count * 4) else { return nil }
        self.buffer = buffer
    }
}
