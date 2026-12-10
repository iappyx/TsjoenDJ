import AppKit
import QuartzCore
import TsjoenC

/// The engine state as it is heard at the moment a frame appears on screen.
public struct Frame {
    public var snapshot = TsjSnapshot()
    /// Seconds on the display's clock.
    public var time: CFTimeInterval = 0
    public var delta: CFTimeInterval = 0

    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    public func deck(_ i: Int) -> TsjDeck {
        withUnsafeBytes(of: snapshot.decks) { $0.bindMemory(to: TsjDeck.self)[i] }
    }

    /// Playhead of a deck in source samples, predicted for this frame.
    public func position(_ i: Int) -> Double {
        let d = deck(i)
        guard d.track_id != 0 else { return 0 }
        // After an engine crash the last snapshot goes stale; stop predicting after a moment.
        let ahead = time - Double(snapshot.host_time) * Self.secondsPerTick
        var p = d.position + d.velocity * min(max(ahead, -0.25), 0.25)
        if d.flags & UInt64(TSJ_LOOPING) != 0, d.velocity > 0, p >= d.loop_end, d.loop_end > d.loop_start {
            p = d.loop_start + (p - d.loop_start).truncatingRemainder(dividingBy: d.loop_end - d.loop_start)
        }
        return min(max(p, 0), d.length)
    }
}

/// Calls every listener once per screen refresh, with one shared snapshot.
///
/// Drawing follows the display. The model must not: a display link stops when the display
/// sleeps or the window is minimised or covered, and a transition or Automix would then freeze
/// half-way. So drivers (`drive`) also run from a heartbeat timer that does not depend on drawing.
/// While the display link ticks, the heartbeat stays out of the way and drivers run once per frame,
/// just before drawing, so drawing always sees the same fresh snapshot as the model.
@MainActor
public final class FrameClock: NSObject {
    private var link: CADisplayLink?
    private var timer: Timer?
    private var heartbeat: Timer?
    private var listeners: [ObjectIdentifier: (Frame) -> Void] = [:]
    private var drivers: [ObjectIdentifier: (Frame) -> Void] = [:]
    /// `CACurrentMediaTime` of the last drawn frame.
    private var lastDrawn: CFTimeInterval = 0
    /// The view the display link belongs to. A view's link stops when the view leaves its window.
    private weak var host: NSView?
    /// Views that could carry the link instead.
    private let views = NSHashTable<NSView>.weakObjects()
    private var frame = Frame()
    /// Recent times between frames, in seconds, for the frame-time overlay.
    public private(set) var intervals: [Double] = []
    /// Main-thread time spent per frame, in seconds.
    public private(set) var costs: [Double] = []

    /// Seconds without a drawn frame after which the heartbeat drives the model.
    static let heartbeatTakesOver: CFTimeInterval = 0.05
    /// Heartbeats per second while something happens, and while all is quiet.
    static let busyRate = 60.0, quietRate = 4.0

    /// Whether music plays or a mix runs. While quiet the heartbeat slows down to save power; the
    /// first beat after something starts speeds it up again.
    public var isBusy = true {
        didSet { if isBusy != oldValue, heartbeat != nil { startHeartbeat() } }
    }

    public override init() {}

    /// A plain timer instead of the display, for windows that are not on screen.
    public func runOnTimer() {
        link?.invalidate()
        link = nil
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step(at: CACurrentMediaTime()) }
        }
    }

    public func attach(to view: NSView) {
        views.add(view)
        guard timer == nil, link == nil || host?.window == nil else { return }
        link?.invalidate()
        let link = view.displayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
        host = view
    }

    /// A view left its window. If it carried the link, another view in a window takes over, so
    /// that drawing never stops when the window rebuilds its views (a new theme or layout).
    public func detach(_ view: NSView) {
        views.remove(view)
        guard host === view, timer == nil else { return }
        link?.invalidate()
        link = nil
        host = nil
        if let next = views.allObjects.first(where: { $0.window != nil }) { attach(to: next) }
    }

    /// Calls `body` once per drawn frame, for drawing.
    public func listen(_ owner: AnyObject, _ body: @escaping (Frame) -> Void) {
        listeners[ObjectIdentifier(owner)] = body
    }

    /// Calls `body` about 60 times a second whether or not anything is drawn, before drawing
    /// listeners when a frame is drawn. For the model: mixing, Automix and the like.
    public func drive(_ owner: AnyObject, _ body: @escaping (Frame) -> Void) {
        drivers[ObjectIdentifier(owner)] = body
        if heartbeat == nil { startHeartbeat() }
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        let interval = 1 / (isBusy ? Self.busyRate : Self.quietRate)
        let beat = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.beat() }
        }
        beat.tolerance = interval / 8
        // Common modes: keeps going while a menu is open or a slider is dragged.
        RunLoop.main.add(beat, forMode: .common)
        heartbeat = beat
    }

    /// Seconds between heartbeats now.
    public var heartbeatInterval: TimeInterval? { heartbeat?.timeInterval }

    public func forget(_ owner: ObjectIdentifier) {
        listeners[owner] = nil
        drivers[owner] = nil
    }

    /// Draws one frame right now, for screenshots and tests.
    public func step(at time: CFTimeInterval) {
        lastDrawn = CACurrentMediaTime()
        advance(to: time)
        for body in listeners.values { body(frame) }
    }

    private func beat() {
        guard CACurrentMediaTime() - lastDrawn > Self.heartbeatTakesOver else { return }
        advance(to: CACurrentMediaTime())
    }

    /// Reads a new snapshot and runs the drivers.
    private func advance(to time: CFTimeInterval) {
        var s = TsjSnapshot()
        if tsj_snapshot(&s) { frame.snapshot = s }
        // Display time is slightly ahead of the heartbeat's; never step back.
        let time = max(time, frame.time)
        frame.delta = min(max(time - frame.time, 0), 0.1)
        frame.time = time
        for body in drivers.values { body(frame) }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let started = CACurrentMediaTime()
        if frame.time > 0 { push(link.targetTimestamp - frame.time, to: &intervals) }
        step(at: link.targetTimestamp)
        push(CACurrentMediaTime() - started, to: &costs)
    }

    private func push(_ value: Double, to list: inout [Double]) {
        if list.count >= 600 { list.removeFirst(60) }
        list.append(value)
    }
}

/// A transparent view that draws with Metal once per frame.
@MainActor
open class MetalView: NSView {
    public let clock: FrameClock
    private let metal = CAMetalLayer()
    /// Pixels per point. Lower than the screen's for soft content.
    var scaleLimit: CGFloat = 4
    public private(set) var pixelSize = SIMD2<Float>(1, 1)
    public private(set) var scale: Float = 2
    public private(set) var headroom: Float = 1
    /// Colour behind the drawing, for views that sit in a dark well.
    public var backing = MTLClearColor()
    private var lastFrame = Frame()
    public var cornerRadius: CGFloat = 0 {
        didSet {
            metal.cornerRadius = cornerRadius
            metal.cornerCurve = .continuous
            metal.masksToBounds = cornerRadius > 0
        }
    }

    public init(clock: FrameClock) {
        self.clock = clock
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        clock.listen(self) { [weak self] in self?.render($0) }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { nil }

    isolated deinit { clock.forget(ObjectIdentifier(self)) }

    open override func makeBackingLayer() -> CALayer {
        metal.device = Gpu.shared?.device
        metal.pixelFormat = Gpu.format
        metal.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        metal.wantsExtendedDynamicRangeContent = true
        metal.isOpaque = false
        metal.framebufferOnly = true
        metal.allowsNextDrawableTimeout = true
        return metal
    }

    open override var isFlipped: Bool { true }
    open override var mouseDownCanMoveWindow: Bool { false }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { clock.attach(to: self) } else { clock.detach(self) }
        resize()
    }

    open override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resize()
    }

    open override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        resize()
    }

    private func resize() {
        let s = min(window?.backingScaleFactor ?? 2, scaleLimit)
        metal.contentsScale = s
        let size = CGSize(width: max(1, (bounds.width * s).rounded()), height: max(1, (bounds.height * s).rounded()))
        if metal.drawableSize != size { metal.drawableSize = size }
        pixelSize = [Float(size.width), Float(size.height)]
        scale = Float(s)
    }

    private func render(_ frame: Frame) {
        lastFrame = frame
        guard let window, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor, bounds.width > 1, bounds.height > 1
        else {
            if Self.advancesWhenHidden { _ = image() }
            return
        }
        headroom = Float(window.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)
        guard let gpu = Gpu.shared, let drawable = metal.nextDrawable(), let commands = gpu.queue.makeCommandBuffer()
        else { return }
        encode(gpu, commands, drawable.texture, frame)
        commands.present(drawable)
        commands.commit()
    }

    private func encode(_ gpu: Gpu, _ commands: any MTLCommandBuffer, _ texture: any MTLTexture, _ frame: Frame) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = backing
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        draw(Canvas(gpu: gpu, encoder: encoder, size: pixelSize), frame)
        encoder.endEncoding()
    }

    /// Set by the test harness, whose windows are not on screen.
    public static var advancesWhenHidden = false

    /// Draws the current frame into an image, for screenshots.
    public func image() -> CGImage? {
        guard bounds.width > 1, bounds.height > 1, let gpu = Gpu.shared, let commands = gpu.queue.makeCommandBuffer() else { return nil }
        let (w, h) = (Int(pixelSize.x), Int(pixelSize.y))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: Gpu.format, width: w, height: h, mipmapped: false)
        d.usage = .renderTarget
        d.storageMode = .shared
        guard let texture = gpu.device.makeTexture(descriptor: d) else { return nil }
        encode(gpu, commands, texture, lastFrame)
        commands.commit()
        commands.waitUntilCompleted()
        var pixels = [Float16](repeating: 0, count: w * h * 4)
        texture.getBytes(&pixels, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
            let data = pixels.withUnsafeBytes({ CGDataProvider(data: Data($0) as CFData) })
        else { return nil }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
        return CGImage(
            width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8, space: space, bitmapInfo: info, provider: data,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Draws one frame. Coordinates are pixels from the top left.
    open func draw(_ canvas: Canvas, _ frame: Frame) {}
}

/// Drawing commands for one frame.
@MainActor
public struct Canvas {
    let gpu: Gpu
    let encoder: any MTLRenderCommandEncoder
    public let size: SIMD2<Float>

    public func quads(_ quads: [Quad]) {
        guard !quads.isEmpty, let buffer = gpu.device.makeBuffer(bytes: quads, length: quads.count * MemoryLayout<Quad>.stride)
        else { return }
        var size = size
        encoder.setRenderPipelineState(gpu.quad)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&size, length: 8, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: quads.count)
    }

    func fill<U: BitwiseCopyable>(_ pipeline: any MTLRenderPipelineState, _ uniforms: U, buffer: (any MTLBuffer)? = nil, texture: (any MTLTexture)? = nil) {
        var u = uniforms
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 0)
        if let buffer { encoder.setFragmentBuffer(buffer, offset: 0, index: 1) }
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    /// Limits drawing to a horizontal strip; coordinates then start at its top.
    func strip(y: Float, height: Float, _ body: (Canvas) -> Void) {
        func viewport(_ y: Float, _ height: Float) {
            encoder.setViewport(
                MTLViewport(originX: 0, originY: Double(y), width: Double(size.x), height: Double(height), znear: 0, zfar: 1))
        }
        viewport(y, height)
        body(Canvas(gpu: gpu, encoder: encoder, size: [size.x, height]))
        viewport(0, size.y)
    }
}
