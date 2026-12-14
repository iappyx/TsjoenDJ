import SwiftUI
import TsjoenCore
import TsjoenDesign

/// Next Up while a route is followed: the way to the target, step by step.
struct RoutePanel: View {
    let model: AppModel
    let route: Route
    @State private var height = 0.0
    private var assistant: Assistant { model.assistant }
    /// The steps come first: the curve shows when two of them still fit below it.
    private var showsCurve: Bool { height >= 48 + 74 + 2 * 48 }

    var body: some View {
        VStack(spacing: 0) {
            header
            if showsCurve {
                RouteCurve(start: route.start, steps: route.steps.map(\.track))
                    .frame(height: 68).padding(.horizontal, 14).padding(.bottom, 6)
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(route.steps.enumerated()), id: \.element.track.id) { i, step in
                        RouteRow(model: model, step: step, index: i, isTarget: i == route.steps.count - 1)
                    }
                }
                .padding(.horizontal, 6)
            }
            .scrollIndicators(.never)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0 }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(route.set == nil ? "Route to" : "Playing the set").font(Type.label).foregroundStyle(Ink.faint)
                Text(route.set ?? route.target.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            }
            Spacer(minLength: 4)
            if assistant.isPlanning { ProgressView().controlSize(.mini) }
            if route.set == nil {
                stepper
                saveButton
            }
            Button { assistant.stopRoute() } label: { Image(systemName: "xmark").font(.system(size: 12, weight: .bold)) }
                .buttonStyle(.plain).foregroundStyle(Ink.dim).frame(width: 24, height: 24)
                .hint(route.set == nil ? "Stop the route: Next Up suggests tracks again" : "Stop following the set: Next Up suggests tracks again")
                .accessibilityLabel(route.set == nil ? "Stop Route" : "Stop Following the Set")
        }
        .padding(.horizontal, 14).frame(height: 48)
    }

    private var saveButton: some View {
        Button { assistant.saveRoute() } label: { Image(systemName: "shippingbox").font(.system(size: 12, weight: .semibold)) }
            .buttonStyle(.plain).foregroundStyle(Ink.dim).frame(width: 24, height: 24)
            .hint("Save the route as a crate, in this order").accessibilityLabel("Save as Crate")
    }

    /// Tracks in between: fewer makes bigger steps, more makes smaller ones.
    private var stepper: some View {
        HStack(spacing: 0) {
            Button { assistant.changeRoute(by: -1) } label: { Image(systemName: "minus").frame(width: 22, height: 22) }
                .disabled(route.between == 0 || assistant.isPlanning)
                .accessibilityLabel("Fewer tracks in between")
            Text("\(route.between)").font(Type.number).frame(minWidth: 16)
            Button { assistant.changeRoute(by: 1) } label: { Image(systemName: "plus").frame(width: 22, height: 22) }
                .disabled(route.between >= Assistant.longestRoute || assistant.isPlanning)
                .accessibilityLabel("More tracks in between")
        }
        .buttonStyle(.plain).font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.dim)
        .padding(2).background(Ink.well, in: .capsule)
        .hint("\(route.between) \(route.between == 1 ? "track" : "tracks") in between. Fewer makes bigger steps in tempo and key, more makes smaller ones.")
    }
}

/// One step: click to load it, or swap it for another that fits in the same place.
private struct RouteRow: View {
    let model: AppModel
    let step: NextTrack
    let index: Int
    let isTarget: Bool
    @State private var hovering = false
    @State private var swapping = false
    @State private var others: [NextTrack]?

    private var deck: Deck? { model.decks.first { $0.track?.id == step.track.id } }

    var body: some View {
        HStack(spacing: 8) {
            Button { model.load(step.track, on: model.freeDeck) } label: {
                HStack(spacing: 10) {
                    Text(isTarget ? "" : "\(index + 1)")
                        .font(.system(size: 11, weight: .heavy, design: .rounded)).foregroundStyle(Ink.dim)
                        .frame(width: 22, height: 22)
                        .background(Ink.well, in: .circle)
                        .overlay { if isTarget { Image(systemName: "flag.checkered").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.text) } }
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(step.track.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                            if let deck { Text(deck.ink.letter).font(.system(size: 9, weight: .heavy)).foregroundStyle(deck.ink.accent) }
                        }
                        Text(step.reasons.joined(separator: "  ·  ")).font(.system(size: 10.5)).foregroundStyle(Ink.dim).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .draggable(URL(fileURLWithPath: step.track.path, isDirectory: false))
            .hint("\(step.track.artist). \(step.reasons.joined(separator: ", ")). Click to load on deck \(model.freeDeck.ink.letter), or drag it to a deck.")
            if !isTarget {
                Button {
                    swapping = true
                    others = nil
                    Task { others = await model.assistant.alternatives(at: index) }
                } label: { Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24) }
                    .buttonStyle(.plain).foregroundStyle(Ink.dim).opacity(hovering || swapping ? 1 : 0.35)
                    .hint("Swap this track for another that fits in the same place")
                    .accessibilityLabel("Swap \(step.track.title)")
                    .popover(isPresented: $swapping, arrowEdge: .leading) { choices.frame(width: 300).systemHints() }
            }
        }
        .padding(.horizontal, 8).frame(height: 46)
        .background(Color.white.opacity(hovering ? 0.08 : 0), in: .rect(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var choices: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Fits in the same place").font(Type.label).foregroundStyle(Ink.faint).padding(.horizontal, 8).padding(.bottom, 4)
            if let others {
                if others.isEmpty {
                    Text("Nothing else fits between the tracks before and after it.").font(Type.body).foregroundStyle(Ink.dim).padding(8)
                }
                ForEach(others, id: \.track.id) { other in
                    Button {
                        model.assistant.swap(at: index, with: other)
                        swapping = false
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(other.track.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                            Text(other.reasons.joined(separator: "  ·  ")).font(.system(size: 10.5)).foregroundStyle(Ink.dim).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.vertical, 5).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(8)
            }
        }
        .padding(10)
    }
}

/// Tempo and energy along the route, from the start to the target.
private struct RouteCurve: View {
    let start: Track
    let steps: [Track]

    private var points: [Track] { [start] + steps }
    private static let tempo = FitInk.tempo
    private static let energy = FitInk.energy

    var body: some View {
        let bpms = points.map { $0.bpm ?? 0 }
        let energies = points.map { Double($0.energy ?? 0) }
        VStack(spacing: 3) {
            Canvas { context, size in
                draw(bpms, in: size, context, Self.tempo)
                draw(energies, in: size, context, Self.energy, range: 1...10)
            }
            HStack {
                label(Self.tempo, "\(Self.number(bpms.first)) → \(Self.number(bpms.last)) BPM")
                Spacer()
                label(Self.energy, "energy \(Self.number(energies.first)) → \(Self.number(energies.last))")
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tempo from \(Self.number(bpms.first)) to \(Self.number(bpms.last)) BPM, energy from \(Self.number(energies.first)) to \(Self.number(energies.last))")
    }

    private static func number(_ v: Double?) -> String { (v ?? 0).formatted(.number.precision(.fractionLength(0...1))) }

    private func label(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(Ink.dim)
        }
    }

    /// A line through the values, each step an equal width; `range` fixes the scale, else it fits the values.
    private func draw(_ values: [Double], in size: CGSize, _ context: GraphicsContext, _ color: Color, range: ClosedRange<Double>? = nil) {
        guard values.count > 1 else { return }
        let low = range?.lowerBound ?? (values.min() ?? 0) - 1
        let high = range?.upperBound ?? (values.max() ?? 0) + 1
        let span = max(high - low, 0.001)
        let at = { (i: Int) in
            CGPoint(x: 4 + (size.width - 8) * Double(i) / Double(values.count - 1), y: 4 + (size.height - 8) * (1 - (values[i] - low) / span))
        }
        var line = Path()
        line.move(to: at(0))
        for i in 1..<values.count { line.addLine(to: at(i)) }
        context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        for i in values.indices {
            let p = at(i)
            context.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)), with: .color(color))
        }
    }
}
