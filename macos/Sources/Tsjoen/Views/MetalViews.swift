import AppKit
import Metal
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

struct Backdrop: NSViewRepresentable {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("beatLight") private var beatLight = true

    func makeNSView(context: Context) -> BackdropView {
        BackdropView(clock: model.clock, decks: model.allDecks.map(\.scene), base: Ink.room.linear)
    }
    func updateNSView(_ view: BackdropView, context: Context) {
        view.reactsToBeat = beatLight && !reduceMotion
        view.base = Ink.room.linear
        // The light of the artwork fills the room; at midnight only a glimmer, in daylight less.
        let theme = Theme.current
        view.strength = theme == .midnight ? 0.18 : theme == .daylight ? 0.45 : 1
    }
}

struct Stage: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> StageView {
        let view = StageView(clock: model.clock, decks: model.allDecks.map(\.scene))
        view.backing = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0.42)
        for (grip, deck) in zip(view.grips, model.allDecks) { grip.onScratch = { deck.scratch($0) } }
        return view
    }
    func updateNSView(_ view: StageView, context: Context) { view.lanes = model.lanes }
}

extension AppModel {
    /// Waveforms from top to bottom, in deck order.
    var lanes: [Int] { showsFour ? [0, 1, 2, 3] : [0, 1] }
}

struct Overview: NSViewRepresentable {
    let model: AppModel
    let deck: Deck

    func makeNSView(context: Context) -> OverviewView {
        let view = OverviewView(clock: model.clock, deck: deck.scene)
        view.backing = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0.38)
        view.cornerRadius = 8
        view.onSeek = { deck.seek($0) }
        view.onPick = { sample in
            // To the start of the part, on the beat.
            if let part = deck.details?.sections.first(where: { $0.start <= sample && sample < $0.end }) { deck.seek(part.start) }
        }
        return view
    }
    func updateNSView(_ view: OverviewView, context: Context) {}
}

/// The overview with the name of the part under the mouse, so the colours explain themselves.
struct ExplainedOverview: View {
    let model: AppModel
    let deck: Deck

    var body: some View {
        GeometryReader { g in
            Overview(model: model, deck: deck)
                .onContinuousHover { phase in
                    guard case .active(let p) = phase, let part = part(at: p.x / max(g.size.width, 1)) else {
                        deck.hoveredPart = nil
                        return
                    }
                    deck.hoveredPart = (p.x / max(g.size.width, 1), part)
                }
                .overlay(alignment: .topLeading) {
                    if let hover = deck.hoveredPart.map({ (x: $0.at * g.size.width, part: $0.part) }) {
                        let label = text(hover.part)
                        Text(label)
                            .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .padding(.horizontal, 7).frame(height: 18)
                            .background(.black.opacity(0.78), in: .capsule)
                            .overlay(alignment: .leading) { Circle().fill(hover.part.kind.color).frame(width: 7, height: 7).padding(.leading, -11) }
                            .padding(.leading, 11)
                            .fixedSize()
                            .offset(x: min(max(hover.x - 40, 2), g.size.width - CGFloat(label.count) * 6.4 - 30), y: 3)
                            .allowsHitTesting(false)
                    }
                }
        }
        .hint(deck.isLoaded ? "The whole track. Click or drag to go there; Option-click a part to jump to its start." : nil)
    }

    private func part(at fraction: CGFloat) -> TrackSection? {
        let length = deck.length
        guard length > 0 else { return nil }
        let sample = Double(fraction) * length
        return deck.details?.sections.first { $0.start <= sample && sample < $0.end }
    }

    private func text(_ part: TrackSection) -> String {
        let rate = deck.sampleRate
        let time = "\(clockText((part.start / rate).wholeOrZero)) to \(clockText((part.end / rate).wholeOrZero))"
        guard let beats = deck.scene.beats else { return "\(part.kind.title) · \(time)" }
        let bars = ((beats.beat(at: part.end) - beats.beat(at: part.start)) / 4).rounded().wholeOrZero
        return "\(part.kind.title) · \(time) · \(bars) \(bars == 1 ? "bar" : "bars")"
    }
}

struct Platter: NSViewRepresentable {
    let model: AppModel
    let deck: Deck

    func makeNSView(context: Context) -> PlatterView {
        let view = PlatterView(clock: model.clock, deck: deck.scene)
        view.grip.onScratch = { deck.scratch($0) }
        return view
    }
    func updateNSView(_ view: PlatterView, context: Context) {}
}

struct Meter: NSViewRepresentable {
    let model: AppModel
    let source: MeterView.Source
    var tint: Color

    func makeNSView(context: Context) -> MeterView {
        MeterView(clock: model.clock, source: source, normal: tint.linear, hot: Ink.warning.linear, clip: Ink.record.linear)
    }
    /// A deck that gets another colour gets a meter in that colour too.
    func updateNSView(_ view: MeterView, context: Context) { view.normal = tint.linear }
}
