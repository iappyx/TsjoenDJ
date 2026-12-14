import AppKit
import TsjoenC

/// Beats and samples for drawing. Mirrors `Beatgrid` in the Rust core.
public struct BeatMap: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        public var sample: Double
        public var beat: Double
        public init(sample: Double, beat: Double) {
            self.sample = sample
            self.beat = beat
        }
    }
    public let points: [Point]
    /// Samples per beat after each point.
    private let spacing: [Double]

    public init?(sampleRate: Double, points: [Point], lastBpm: Double) {
        guard !points.isEmpty, lastBpm > 0 else { return nil }
        self.points = points
        spacing = points.indices.map { i in
            guard i + 1 < points.count else { return sampleRate * 60 / lastBpm }
            return (points[i + 1].sample - points[i].sample) / (points[i + 1].beat - points[i].beat)
        }
    }

    private func index(_ before: (Point) -> Bool) -> Int {
        var (low, high) = (0, points.count)
        while low < high {
            let mid = (low + high) / 2
            if before(points[mid]) { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }

    public func beat(at sample: Double) -> Double {
        let i = index { $0.sample <= sample }
        return points[i].beat + (sample - points[i].sample) / spacing[i]
    }

    public func sample(at beat: Double) -> Double {
        let i = index { $0.beat <= beat }
        return points[i].sample + (beat - points[i].beat) * spacing[i]
    }
}

/// How the scrolling waveforms are drawn.
public enum WaveLook: String, CaseIterable, Identifiable, Sendable {
    /// The bands, mirrored, with fading tips and soft light.
    case moonlight
    /// Moonlight with the drums, bass and voice drawn apart, once a track is split.
    case layers
    /// Drums, bass, voice and the rest in rows of their own, once a track is split.
    case lanes
    /// Bass grows down from the middle, mids and highs grow up.
    case split
    /// A block per sixteenth of a beat, on the beatgrid.
    case blocks
    /// The average loudness as a body, the peaks as a line around it.
    case body
    /// Each band as a thin glowing line.
    case neon

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .moonlight: "Moonlight"
        case .layers: "Moonlight with Stems"
        case .lanes: "Stem Lanes"
        case .split: "Bass Below"
        case .blocks: "Beat Blocks"
        case .body: "Body and Peaks"
        case .neon: "Neon Lines"
        }
    }

    var code: UInt32 {
        switch self {
        case .moonlight, .layers: 0
        case .lanes: 1
        case .split: 2
        case .blocks: 3
        case .body: 4
        case .neon: 5
        }
    }
}

/// What the views need to know about a loaded track.
@MainActor
public final class DeckScene {
    public struct Section {
        public var start, end: Double
        public var color: LinearColor
        public init(start: Double, end: Double, color: LinearColor) {
            self.start = start
            self.end = end
            self.color = color
        }
    }
    public struct Palette {
        public var low, mid, high, accent: LinearColor
        public init(low: LinearColor, mid: LinearColor, high: LinearColor, accent: LinearColor) {
            self.low = low
            self.mid = mid
            self.high = high
            self.accent = accent
        }
    }
    public let index: Int
    public var palette: Palette
    /// Light this deck throws on the room; comes from the artwork.
    public var glow: LinearColor
    public var waveform: WaveformData? {
        didSet { if waveform !== oldValue { revealed = 0 } }
    }
    /// Bass, rest of the music, drums and voice, once the track is separated.
    public var stems: WaveformData?
    /// Music, voice, drums and bass: 1 on, 0 off. Shown with a short fade.
    public var parts = SIMD4<Float>(repeating: 1)
    var shownParts = SIMD4<Float>(repeating: 1)
    public static var look = WaveLook.moonlight
    public var artwork: (any MTLTexture)?
    /// The artwork is a drawn label, as small as on a real record. A picture gets more room.
    public var hasPlainLabel = false
    public var beats: BeatMap?
    public var sections: [Section] = []
    /// The section under the mouse, drawn brighter.
    public var highlight: Int?
    public var hotCues: [(sample: Double, color: LinearColor)] = []
    /// 0 to 1 while the waveform draws itself after loading.
    var revealed: Float = 0
    var shownGlow: LinearColor = .zero
    var level: Float = 0
    var bass: Float = 0

    public init(index: Int, palette: Palette) {
        self.index = index
        self.palette = palette
        glow = palette.accent
    }

    /// Moves animations along; called once per frame.
    public func advance(_ frame: Frame) {
        let d = frame.deck(index)
        let dt = Float(frame.delta)
        let playing = d.flags & UInt64(TSJ_PLAYING) != 0
        revealed = waveform == nil ? 0 : min(1, revealed + dt * 1.3)
        let loud = min(Float(d.peak), 1)
        let target: Float = d.track_id == 0 ? 0 : playing ? 0.35 + 0.65 * loud : 0.14
        level += (target - level) * min(1, dt * 3)
        let hit = playing ? min(Float(d.bass) * 1.5, 1) : 0
        // Up at once, down gently: light follows the kick without flickering.
        bass = max(hit * hit, bass - dt * 3.5)
        shownGlow += (glow - shownGlow) * min(1, dt * 2.5)
        shownParts += (parts - shownParts) * min(1, dt * 12)
    }
}

/// The light in the room.
public final class BackdropView: MetalView {
    let decks: [DeckScene]
    public var base: LinearColor
    public var reactsToBeat = true
    public var strength: Float = 1

    public init(clock: FrameClock, decks: [DeckScene], base: LinearColor) {
        self.decks = decks
        self.base = base
        super.init(clock: clock)
        scaleLimit = 1
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func draw(_ canvas: Canvas, _ frame: Frame) {
        // Each side of the room takes the light of its liveliest deck.
        func side(_ i: Int) -> DeckScene { stride(from: i, to: decks.count, by: 2).map { decks[$0] }.max { $0.level < $1.level } ?? decks[i] }
        let (a, b) = (side(0), side(1))
        func light(_ d: DeckScene) -> Float { d.level * (0.75 + (reactsToBeat ? 0.55 * d.bass : 0.2)) }
        canvas.fill(
            canvas.gpu.backdrop,
            BackdropUniforms(
                base: base, a: a.shownGlow, b: b.shownGlow, size: canvas.size, level: [light(a), light(b)],
                time: Float(frame.time.truncatingRemainder(dividingBy: 3600)), strength: 0.11 * strength))
    }
}

/// Lets a pointer take hold of a deck. It only reports how far the hand moved; the engine makes
/// the record follow, because what is on screen lags behind with Bluetooth headphones.
@MainActor
public final class Grip {
    /// Distance since taking hold in source samples, or `nil` when the hand lets go.
    public var onScratch: ((Double?) -> Void)?
    private var moved: Double?

    func take() {
        moved = 0
        onScratch?(0)
    }

    func move(by samples: Double) {
        guard let total = moved.map({ $0 + samples }) else { return }
        moved = total
        onScratch?(total)
    }

    func release() {
        guard moved != nil else { return }
        moved = nil
        onScratch?(nil)
    }
}

/// The scrolling waveforms of two or four decks around one playhead.
public final class StageView: MetalView {
    let decks: [DeckScene]
    public let grips: [Grip]
    /// Decks from top to bottom.
    public var lanes = [0, 1]
    /// Seconds visible from edge to edge.
    public var span: Double = 9
    private var held: Int?
    private var shownSpan: Double = 9

    public init(clock: FrameClock, decks: [DeckScene]) {
        self.decks = decks
        grips = decks.map { _ in Grip() }
        super.init(clock: clock)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Waveforms")
    }

    private func lane(_ event: NSEvent) -> Int {
        let i = Int(convert(event.locationInWindow, from: nil).y / bounds.height * CGFloat(lanes.count))
        return lanes[min(max(i, 0), lanes.count - 1)]
    }

    private var lastFrame = Frame()

    public override func mouseDown(with event: NSEvent) {
        let i = lane(event)
        guard lastFrame.deck(decks[i].index).track_id != 0 else { return }
        held = i
        grips[i].take()
        NSCursor.closedHand.push()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let held else { return }
        let d = lastFrame.deck(decks[held].index)
        grips[held].move(by: -event.deltaX / bounds.width * span * max(d.rate, 0.1) * d.sample_rate)
    }

    public override func mouseUp(with event: NSEvent) {
        guard let i = held else { return }
        grips[i].release()
        held = nil
        NSCursor.pop()
    }

    public override func scrollWheel(with event: NSEvent) {
        zoom(by: exp(-event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.05)))
    }

    public override func magnify(with event: NSEvent) {
        zoom(by: 1 / (1 + event.magnification))
    }

    public func zoom(by factor: Double) { span = min(max(span * factor, 2), 40) }

    public override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    public override func draw(_ canvas: Canvas, _ frame: Frame) {
        lastFrame = frame
        shownSpan += (span - shownSpan) * min(1, frame.delta * 14)
        let gap = 3 * scale
        let count = Float(lanes.count)
        let height = (canvas.size.y - gap * (count - 1)) / count
        for (lane, index) in lanes.enumerated() {
            canvas.strip(y: Float(lane) * (height + gap), height: height) { draw(decks[index], $0, frame, top: lane < lanes.count / 2) }
        }
        guard lanes.contains(where: { frame.deck($0).track_id != 0 }) else { return }
        let x = canvas.size.x / 2
        let white = LinearColor(1, 1, 1, 1) * min(headroom, 1.6)
        canvas.quads([
            Quad(x - scale, 0, scale * 2, canvas.size.y, white.faded(0.10), soft: 16 * scale),
            Quad(x - scale * 0.75, 0, scale * 1.5, canvas.size.y, white, radius: scale),
        ])
    }

    private func draw(_ deck: DeckScene, _ canvas: Canvas, _ frame: Frame, top: Bool) {
        let d = frame.deck(deck.index)
        guard d.track_id != 0, d.sample_rate > 0 else { return }
        let position = frame.position(deck.index)
        let (w, h) = (canvas.size.x, canvas.size.y)
        // One second is equally wide on both decks as it is heard, so synced beats line up.
        let samplesPerPixel = shownSpan * max(d.rate, 0.1) * d.sample_rate / Double(w)
        func x(_ sample: Double) -> Float { w / 2 + Float((sample - position) / samplesPerPixel) }
        let (first, last) = (position - Double(w) / 2 * samplesPerPixel, position + Double(w) / 2 * samplesPerPixel)
        func edge(_ x: Float) -> Float { min(1, max(0, min(x, w - x) / (w * 0.1))) }

        var under: [Quad] = []
        if d.flags & UInt64(TSJ_LOOPING) != 0 {
            let (a, b) = (x(d.loop_start), x(d.loop_end))
            under.append(Quad(a, 0, b - a, h, deck.palette.accent.faded(0.16), radius: 4 * scale))
            for e in [a, b] { under.append(Quad(e - scale, 0, 2 * scale, h, deck.palette.accent, radius: scale)) }
        }
        if let beats = deck.beats {
            let visible = beats.beat(at: last) - beats.beat(at: first)
            let step: Double = visible > 90 ? 4 : 1
            var b = (beats.beat(at: max(first, 0)) / step).rounded(.up) * step
            let end = beats.beat(at: min(last, d.length))
            while b <= end {
                let px = x(beats.sample(at: b))
                let bar = b.truncatingRemainder(dividingBy: 4) == 0
                let phrase = b.truncatingRemainder(dividingBy: 32) == 0
                let strength: Float = (phrase ? 0.30 : bar ? 0.085 : 0.018) * edge(px)
                under.append(Quad(px - scale / 2, 0, scale * (phrase ? 1.5 : 1), h, LinearColor(1, 1, 1, 1).faded(strength)))
                b += step
            }
        }
        canvas.quads(under)

        if let wave = deck.waveform {
            let ratio = WaveformData.rate / d.sample_rate
            let ease = 1 - pow(1 - deck.revealed, 3)
            let look = DeckScene.look
            // Both need the parts; without them a track is drawn in moonlight until it is split.
            let stems = look == .lanes || look == .layers ? deck.stems : nil
            var beat: (bin: Float, span: Float) = (0, 0)
            if let beats = deck.beats {
                let b = beats.beat(at: position).rounded(.down)
                let (from, to) = (beats.sample(at: b), beats.sample(at: b + 1))
                if to > from { beat = (Float(from * ratio), Float((to - from) * ratio)) }
            }
            canvas.wave(
                stems ?? wave, deck.palette, centre: position * ratio, perPixel: samplesPerPixel * ratio, playhead: w / 2, past: 0.5,
                headroom: headroom, reveal: ease * w * 0.62, pulse: deck.bass, style: 0, parts: stems == nil ? nil : deck.shownParts,
                gain: wave.gain, look: stems == nil && look == .lanes ? .moonlight : look, beat: beat)
        }

        var over: [Quad] = []
        for s in deck.sections where s.end > first && s.start < last {
            let (a, b) = (max(x(s.start), 0), min(x(s.end), w))
            let y = top ? 0 : h - 3 * scale
            over.append(Quad(a + scale, y, max(b - a - 2 * scale, 0), 3 * scale, s.color.faded(0.7), radius: 1.5 * scale))
        }
        func marker(_ sample: Double, _ color: LinearColor) {
            let px = x(sample)
            guard px > -20, px < w + 20 else { return }
            over.append(Quad(px - scale, 0, 2 * scale, h, color.faded(0.22), soft: 9 * scale))
            over.append(Quad(px - scale * 0.75, 0, 1.5 * scale, h, color, radius: scale))
            let size = 9 * scale
            over.append(Quad(px - scale * 0.75, top ? 6 * scale : h - 6 * scale - size, size, size, color, radius: 2.5 * scale))
        }
        marker(d.cue_point, LinearColor(1, 1, 1, 1).faded(0.8))
        for cue in deck.hotCues { marker(cue.sample, cue.color) }
        canvas.quads(over)
    }
}

extension Canvas {
    func wave(
        _ data: WaveformData, _ palette: DeckScene.Palette, centre: Double, perPixel: Double, playhead: Float, past: Float,
        headroom: Float, reveal: Float, pulse: Float, style: UInt32, parts: SIMD4<Float>? = nil, gain: Float? = nil,
        look: WaveLook = .moonlight, beat: (bin: Float, span: Float) = (0, 0)
    ) {
        var u = WaveUniforms(
            low: palette.low, mid: palette.mid, high: palette.high, parts: parts ?? SIMD4(repeating: 1), size: size, centre: Float(centre),
            perPixel: Float(perPixel), playhead: playhead, past: past, headroom: headroom, reveal: reveal, pulse: pulse, gain: gain ?? data.gain,
            beatBin: beat.bin, binsPerBeat: beat.span, count: UInt32(data.count), levels: UInt32(data.offsets.count), style: style,
            separated: parts == nil ? 0 : 1, look: look.code,
            offsets: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        withUnsafeMutableBytes(of: &u.offsets) { raw in
            let list = raw.bindMemory(to: UInt32.self)
            for (i, o) in data.offsets.enumerated() { list[i] = o }
        }
        fill(gpu.wave, u, buffer: data.buffer)
    }
}

/// The whole track at a glance. Click or drag to go somewhere.
public final class OverviewView: MetalView {
    let deck: DeckScene
    public var onSeek: ((Double) -> Void)?
    /// An Option-click, in source samples: jump to the part that was clicked.
    public var onPick: ((Double) -> Void)?
    private var length = 0.0

    public init(clock: FrameClock, deck: DeckScene) {
        self.deck = deck
        super.init(clock: clock)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Track overview")
    }

    public override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.option), length > 0 {
            let x = convert(event.locationInWindow, from: nil).x / bounds.width
            onPick?(min(max(x, 0), 0.999) * length)
            return
        }
        seek(event)
    }
    public override func mouseDragged(with event: NSEvent) { seek(event) }
    public override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    private func seek(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x / bounds.width
        if length > 0 { onSeek?(min(max(x, 0), 0.999) * length) }
    }

    public override func draw(_ canvas: Canvas, _ frame: Frame) {
        let d = frame.deck(deck.index)
        length = d.length
        guard d.track_id != 0, d.length > 0 else { return }
        let w = canvas.size.x
        let bar = 4 * scale
        let h = canvas.size.y - bar - 3 * scale
        func x(_ sample: Double) -> Float { Float(sample / d.length) * w }
        let head = x(frame.position(deck.index))
        if let wave = deck.waveform {
            canvas.strip(y: 0, height: h) {
                $0.wave(
                    wave, deck.palette, centre: frame.position(deck.index) / d.sample_rate * WaveformData.rate,
                    perPixel: d.length / d.sample_rate * WaveformData.rate / Double(w), playhead: head, past: 0.32, headroom: 1,
                    reveal: deck.revealed * w * 1.1, pulse: 0, style: 1)
            }
        }
        var quads: [Quad] = []
        for (i, s) in deck.sections.enumerated() {
            let (a, b) = (x(s.start), x(s.end))
            if deck.highlight == i {
                // The part under the mouse stands out, with a soft wash over its stretch of the track.
                quads.append(Quad(a, 0, max(b - a, 0), h, s.color.faded(0.16)))
                quads.append(Quad(a, canvas.size.y - bar * 1.6, max(b - a - 1.5 * scale, 0), bar * 1.6, s.color, radius: bar * 0.8))
            } else {
                quads.append(Quad(a, canvas.size.y - bar, max(b - a - 1.5 * scale, 0), bar, s.color.faded(b < head ? 0.35 : 0.9), radius: bar / 2))
            }
        }
        if d.flags & UInt64(TSJ_LOOPING) != 0 {
            quads.append(Quad(x(d.loop_start), 0, max(x(d.loop_end) - x(d.loop_start), 2 * scale), h, deck.palette.accent.faded(0.4)))
        }
        for cue in deck.hotCues {
            quads.append(Quad(x(cue.sample) - scale, 0, 2 * scale, h, cue.color, radius: scale))
        }
        let white = LinearColor(1, 1, 1, 1)
        quads.append(Quad(head - scale, 0, 2 * scale, canvas.size.y, white.faded(0.14), soft: 8 * scale))
        quads.append(Quad(head - scale, 0, 2 * scale, canvas.size.y, white, radius: scale))
        canvas.quads(quads)
    }
}

/// The record. Turn it by hand to scratch or nudge.
public final class PlatterView: MetalView {
    let deck: DeckScene
    public let grip = Grip()
    private var lastFrame = Frame()
    private var lastAngle: Double?
    /// 33⅓ turns per minute.
    private static let secondsPerTurn = 1.8

    public init(clock: FrameClock, deck: DeckScene) {
        self.deck = deck
        super.init(clock: clock)
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Record")
    }

    private func angle(_ event: NSEvent) -> Double {
        let p = convert(event.locationInWindow, from: nil)
        return atan2(p.y - bounds.midY, p.x - bounds.midX)
    }

    public override func mouseDown(with event: NSEvent) {
        guard lastFrame.deck(deck.index).track_id != 0 else { return }
        lastAngle = angle(event)
        grip.take()
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let last = lastAngle else { return }
        let now = angle(event)
        var turn = now - last
        if turn > .pi { turn -= 2 * .pi }
        if turn < -.pi { turn += 2 * .pi }
        lastAngle = now
        grip.move(by: turn / (2 * .pi) * Self.secondsPerTurn * lastFrame.deck(deck.index).sample_rate)
    }

    public override func mouseUp(with event: NSEvent) {
        lastAngle = nil
        grip.release()
    }

    public override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    public override func draw(_ canvas: Canvas, _ frame: Frame) {
        lastFrame = frame
        let d = frame.deck(deck.index)
        let position = frame.position(deck.index)
        let seconds = d.sample_rate > 0 ? position / d.sample_rate : 0
        let beat = deck.beats.map { $0.beat(at: position) } ?? 0
        canvas.fill(
            canvas.gpu.platter,
            PlatterUniforms(
                tint: deck.palette.accent, size: min(canvas.size.x, canvas.size.y),
                angle: Float((seconds / Self.secondsPerTurn).truncatingRemainder(dividingBy: 1) * 2 * .pi),
                progress: d.length > 0 ? Float(position / d.length) : 0, beat: Float(beat - beat.rounded(.down)),
                pulse: deck.bass, playing: d.flags & UInt64(TSJ_PLAYING) != 0 ? 1 : 0, hasArt: deck.artwork == nil ? 0 : deck.hasPlainLabel ? 2 : 1,
                headroom: headroom),
            texture: deck.artwork)
    }
}

/// Segmented level meters.
public final class MeterView: MetalView {
    public enum Source {
        case deck(Int)
        case master
        /// The microphone, drawn across in a fixed number of segments.
        case mic(segments: Int)
    }
    let source: Source
    private var colors: (normal: LinearColor, hot: LinearColor, clip: LinearColor)
    /// The colour below the hot part, such as the deck's own; it can change, as the deck's colour can.
    public var normal: LinearColor {
        get { colors.normal }
        set { colors.normal = newValue }
    }
    private var held: [Float] = [0, 0]
    /// The level last told to accessibility, in whole dB.
    private var spoken: Int?

    public init(clock: FrameClock, source: Source, normal: LinearColor, hot: LinearColor, clip: LinearColor) {
        self.source = source
        colors = (normal, hot, clip)
        super.init(clock: clock)
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
    }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Where a level sits on the scale: -48 dB at the bottom, 0 dB at the top.
    private func height(_ level: Float) -> Float {
        guard level.isFinite else { return 0 }
        return min(max(1 + 20 * log10(max(level, 1e-6)) / 48, 0), 1)
    }

    public override func draw(_ canvas: Canvas, _ frame: Frame) {
        let levels: [Float]
        switch source {
        case .deck(let i): levels = [Float(frame.deck(i).pre_peak)]
        case .master: levels = [Float(frame.snapshot.master_left), Float(frame.snapshot.master_right)]
        case .mic(let segments): return across(canvas, Float(frame.snapshot.mic_level), segments: max(segments, 1))
        }
        let gap = 2 * scale
        let width = (canvas.size.x - gap * Float(levels.count - 1)) / Float(levels.count)
        let pitch = 5 * scale
        let count = max(Int(canvas.size.y / pitch), 0)
        var quads: [Quad] = []
        for (c, level) in levels.enumerated() {
            let top = height(level)
            held[c] = max(top, held[c] - Float(frame.delta) * 0.35)
            for i in 0..<count {
                let t = (Float(i) + 0.5) / Float(count)
                let color = t > 0.96 ? colors.clip : t > 0.83 ? colors.hot : colors.normal
                let lit = t <= top || (abs(t - held[c]) < 0.5 / Float(count) && held[c] > 0.02)
                let y = canvas.size.y - Float(i + 1) * pitch + scale
                quads.append(
                    Quad(Float(c) * (width + gap), y, width, pitch - 2 * scale, lit ? color : LinearColor(1, 1, 1, 1).faded(0.016), radius: scale))
            }
        }
        canvas.quads(quads)
    }

    /// Segments from left to right; the last two are for too loud, the two before for loud.
    private func across(_ canvas: Canvas, _ level: Float, segments: Int) {
        let top = height(level)
        let lit = Int((top * Float(segments)).rounded(.down))
        let gap = 2 * scale
        let width = (canvas.size.x - gap * Float(segments - 1)) / Float(segments)
        var quads: [Quad] = []
        for i in 0..<segments {
            let color = i >= segments - 2 ? colors.clip : i >= segments - 4 ? colors.hot : colors.normal
            quads.append(Quad(Float(i) * (width + gap), 0, width, canvas.size.y, i < lit ? color : LinearColor(1, 1, 1, 1).faded(0.016), radius: 1.5 * scale))
        }
        canvas.quads(quads)
        let db = level > 1e-5 && level.isFinite ? Int((20 * log10(level)).rounded()) : -100
        if db != spoken {
            spoken = db
            setAccessibilityValue(db <= -48 ? "Silent" : "\(db) dB")
        }
    }
}
