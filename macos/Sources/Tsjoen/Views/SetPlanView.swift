import SwiftUI
import TsjoenCore
import TsjoenDesign

/// A crate as a set on a timeline: each track a block as long as the track, overlapping its
/// neighbour for the mix, with energy and tempo above and a dot for every change.
struct SetPlanView: View {
    let model: AppModel
    let plan: SetPlan
    /// Whether the list is below; else the planner can make way for it.
    let withList: Bool
    /// Points per minute.
    @State private var zoom = 24.0
    @State private var dragging: (id: Int64, by: Double)?
    @State private var dropAt: Int?
    @State private var height = 0.0
    @AppStorage("layout") private var layout = Layout.standard

    private static let zooms = [8.0, 14.0, 24.0, 40.0]
    private static let lane = 40.0
    private static let fullCurve = 46.0
    private static let ruler = 16.0
    /// Height with the curve of energy and tempo.
    static let height = 34 + fullCurve + 2 * lane + 10 + ruler + 8
    /// The curve shows when there is room for it.
    private var curve: Double { withList || height >= Self.height ? Self.fullCurve : 0 }
    /// Below this the timeline does not fit at all.
    private static let smallest = 34 + 2 * lane + 10 + ruler + 8

    private var scale: Double { zoom / 60 }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !withList, height < Self.smallest { tooSmall } else if plan.tracks.isEmpty { empty } else { timeline }
        }
        .frame(height: withList ? Self.height : nil)
        .frame(maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0 }
        .onChange(of: model.browser.crates.first { $0.id == plan.crate }?.count) { plan.reload() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.dim)
            Text(plan.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(summary).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.faint).lineLimit(1)
            problemsBadge
            Spacer(minLength: 6)
            zoomButtons
            if !withList {
                Button { plan.showsList = true } label: { Label("List", systemImage: "list.bullet") }
                    .buttonStyle(PanelButtonStyle())
                    .hint("Show the list of tracks, to find more for the set: drag them onto the crate. The planner comes back with Show the Plan.")
            }
            Button { plan.play() } label: { Label("Play This Set", systemImage: "play.fill") }
                .buttonStyle(PanelButtonStyle(tint: model.allDecks[0].ink.accent))
                .disabled(plan.tracks.isEmpty)
                .hint("Automix plays the set in order and mixes every change. If a track of the set plays, it goes on from there.")
            Button { plan.close() } label: { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).frame(width: 22, height: 22) }
                .buttonStyle(.plain).foregroundStyle(Ink.dim)
                .hint("Close the planner. The set stays as a crate.").accessibilityLabel("Close the planner")
        }
        .padding(.horizontal, 12).frame(height: 34)
    }

    private var summary: String {
        let n = plan.tracks.count
        let minutes = Int((plan.length / 60).rounded())
        let time = minutes >= 60 ? "\(minutes / 60) h \(String(format: "%02d", minutes % 60))" : "\(minutes) min"
        return "\(n) \(n == 1 ? "track" : "tracks") · \(time)"
    }

    @ViewBuilder private var problemsBadge: some View {
        let n = plan.problems
        if plan.tracks.count > 1 {
            let color = n == 0 ? FitInk.good : FitInk.clash
            let doable = plan.links.count { $0.fit == .fair }
            let fits = doable == 0 ? "every change fits" : "no clashes"
            Text(n == 0 ? fits : "\(n) \(n == 1 ? "change clashes" : "changes clash")")
                .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(color)
                .padding(.horizontal, 8).frame(height: 20)
                .background(color.opacity(0.14), in: .capsule)
                .hint(n == 0 ? "Every change in this set can be mixed. Orange dots need some care: click one to see why." : "Click a red dot on the timeline to see why, and to fill the gap")
        }
    }

    private var zoomButtons: some View {
        let i = Self.zooms.firstIndex(of: zoom) ?? 2
        return HStack(spacing: 0) {
            Button { withAnimation(Motion.move) { zoom = Self.zooms[max(i - 1, 0)] } } label: { Image(systemName: "minus.magnifyingglass").frame(width: 24, height: 22) }
                .disabled(i == 0).accessibilityLabel("Zoom out")
            Button { withAnimation(Motion.move) { zoom = Self.zooms[min(i + 1, Self.zooms.count - 1)] } } label: { Image(systemName: "plus.magnifyingglass").frame(width: 24, height: 22) }
                .disabled(i == Self.zooms.count - 1).accessibilityLabel("Zoom in")
        }
        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.dim)
        .padding(2).background(Ink.well, in: .capsule)
        .hint("Show more or less of the set at once")
    }

    private var tooSmall: some View {
        HStack(spacing: 10) {
            Text("The timeline needs more room.").font(Type.body).foregroundStyle(Ink.dim)
            if layout != .prep {
                Button("Use the Prep Layout") { layout = .prep }.buttonStyle(PanelButtonStyle())
                    .hint("Small decks and a big library, for preparing sets. The View menu switches back.")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var empty: some View {
        Text("Drag tracks from the list below to here, in the order you want to play them.")
            .font(Type.body).foregroundStyle(Ink.dim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Ink.well.opacity(dropAt == nil ? 0.5 : 0.9), in: .rect(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 8)
            .dropDestination(for: URL.self) { urls, _ in drop(urls, at: 0) } isTargeted: { dropAt = $0 ? 0 : nil }
    }

    // MARK: Timeline

    private var timeline: some View {
        let starts = plan.starts
        let width = max(plan.length * scale + 24, 200)
        return ScrollView(.horizontal) {
            ZStack(alignment: .topLeading) {
                if curve > 0 {
                    SetCurve(plan: plan, starts: starts, scale: scale)
                        .frame(width: width, height: curve)
                }
                ForEach(Array(plan.tracks.enumerated()), id: \.element.id) { i, track in
                    block(track, index: i, starts: starts)
                }
                ForEach(Array(plan.links.enumerated()), id: \.offset) { i, link in
                    if i + 1 < starts.count {
                        SetDot(plan: plan, link: link, index: i)
                            .position(x: 12 + (starts[i + 1] + plan.mix(after: i) / 2) * scale, y: curve + Self.lane)
                    }
                }
                SetRuler(length: plan.length, scale: scale, every: zoom >= 14 ? 5 : 15)
                    .frame(width: width, height: Self.ruler)
                    .offset(y: curve + 2 * Self.lane + 10)
            }
            .frame(width: width, alignment: .topLeading)
            .padding(.bottom, 8)
            .contentShape(.rect)
            .dropDestination(for: URL.self) { urls, location in
                drop(urls, at: index(atX: location.x, starts: starts))
            }
        }
        .scrollIndicators(.automatic)
    }

    /// The place in the order for something let go at `x`: before the first block whose middle is right of it.
    private func index(atX x: Double, starts: [Double]) -> Int {
        let middles = plan.tracks.indices.map { 12 + (starts[$0] + plan.tracks[$0].duration / 2) * scale }
        return middles.firstIndex { $0 > x } ?? plan.tracks.count
    }

    private func drop(_ urls: [URL], at index: Int) -> Bool {
        dropAt = nil
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty, let crate = plan.crate else { return false }
        let known = Dictionary((model.browser.tracks + plan.tracks).map { ($0.path, $0.id) }, uniquingKeysWith: { a, _ in a })
        let ids = files.compactMap { known[$0.path] }
        if ids.count == files.count {
            plan.insert(ids, at: index)
        } else {
            // Files the library does not know yet join it, and the set at its end.
            model.add(files, toCrate: crate)
        }
        return true
    }

    private func block(_ track: Track, index i: Int, starts: [Double]) -> some View {
        let lifted = dragging?.id == track.id
        let x = 12 + starts[i] * scale + (lifted ? dragging?.by ?? 0 : 0)
        let y = curve + Double(i % 2) * Self.lane
        return SetBlock(model: model, plan: plan, track: track, lifted: lifted)
            .frame(width: max(track.duration * scale, 24), height: Self.lane - 4)
            .offset(x: x, y: y + 2)
            .zIndex(lifted ? 2 : 1)
            .gesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { dragging = (track.id, $0.translation.width) }
                    .onEnded { value in
                        let middle = 12 + (starts[i] + track.duration / 2) * scale + value.translation.width
                        let others = plan.tracks.indices.filter { $0 != i }
                        let to = others.filter { 12 + (starts[$0] + plan.tracks[$0].duration / 2) * scale < middle }.count
                        dragging = nil
                        plan.move(track.id, to: to)
                    }
            )
    }
}

/// One track of the set: its title, tempo and key, coloured by key.
private struct SetBlock: View {
    let model: AppModel
    let plan: SetPlan
    let track: Track
    let lifted: Bool
    @State private var hovering = false

    private var deck: Deck? { model.decks.first { $0.track?.id == track.id } }
    private var played: Bool { model.playedTonight.contains(track.id) && deck?.isPlaying != true }

    var body: some View {
        let ink = KeyInk.color(track.keyCode)
        let edge = deck.map { $0.ink.accent } ?? ink.opacity(hovering || lifted ? 0.95 : 0.6)
        VStack(alignment: .leading, spacing: 1) {
            Text(track.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
            Text(details).font(.system(size: 10)).monospacedDigit().foregroundStyle(Ink.dim).lineLimit(1)
        }
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(ink.opacity(lifted ? 0.4 : 0.22), in: .rect(cornerRadius: 8, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(edge, lineWidth: deck == nil ? 1 : 2) }
        .opacity(played ? 0.45 : 1)
        .shadow(color: .black.opacity(lifted ? 0.5 : 0), radius: 8, y: 3)
        .scaleEffect(lifted ? 1.03 : 1)
        .onHover { hovering = $0 }
        .contentShape(.rect)
        .onTapGesture(count: 2) { model.load(track, on: model.freeDeck) }
        .hint("\(track.artist) – \(track.title). Drag to move it in the set; double-click to load it on deck \(model.freeDeck.ink.letter).")
        .contextMenu {
            ForEach(model.decks, id: \.index) { d in
                Button("Load on Deck \(d.ink.letter)") { model.load(track, on: d) }
            }
            Divider()
            Button("Remove from the Set") { plan.remove(track.id) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(track.title), \(details)")
        .accessibilityAction(named: "Remove from the Set") { plan.remove(track.id) }
    }

    private var details: String {
        let bpm = track.bpm.map { $0.formatted(.number.precision(.fractionLength(0...1))) } ?? "–"
        return "\(bpm) · \(track.keyCode ?? "–") · \(clockText(track.duration.wholeOrZero))"
    }
}

/// A change between two tracks: green fits, orange is doable, red clashes. Click for why, and
/// for tracks that fill the gap.
private struct SetDot: View {
    let plan: SetPlan
    let link: SetLink
    let index: Int
    @State private var open = false
    @State private var fillers: [[NextTrack]]?

    private var color: Color {
        switch link.fit {
        case .good: FitInk.good
        case .fair: FitInk.fair
        case .clash: FitInk.clash
        case .unknown: Ink.faint
        }
    }

    private var word: String {
        switch link.fit {
        case .good: "Fits"
        case .fair: "Doable"
        case .clash: "Clashes"
        case .unknown: "Not known yet"
        }
    }

    var body: some View {
        Button {
            open = true
            if link.fit == .fair || link.fit == .clash {
                fillers = nil
                Task { fillers = await plan.fillers(after: index) }
            }
        } label: {
            Circle().fill(color).frame(width: 12, height: 12)
                .overlay { Circle().strokeBorder(Ink.room, lineWidth: 2) }
                .frame(width: 22, height: 22).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .hint("\(word): \((link.problems.isEmpty ? link.reasons : link.problems).joined(separator: ", ")). Click for more.")
        .accessibilityLabel("Change \(index + 1): \(word)")
        .popover(isPresented: $open, arrowEdge: .bottom) { details.frame(width: 320).systemHints() }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(word).font(.system(size: 13, weight: .semibold))
            }
            ForEach(link.problems, id: \.self) { Text($0).font(Type.body).foregroundStyle(color) }
            if !link.reasons.isEmpty {
                Text(link.reasons.joined(separator: "  ·  ")).font(.system(size: 11)).foregroundStyle(Ink.dim)
            }
            if link.fit == .fair || link.fit == .clash { fill }
        }
        .padding(12)
    }

    @ViewBuilder private var fill: some View {
        Text("Fill the gap").font(Type.label).foregroundStyle(Ink.faint).padding(.top, 6)
        if let fillers {
            if fillers.isEmpty {
                Text("Nothing in your music bridges these two.").font(Type.body).foregroundStyle(Ink.dim)
            }
            ForEach(Array(fillers.enumerated()), id: \.offset) { _, option in
                Button {
                    plan.insert(option.map(\.track.id), at: index + 1)
                    open = false
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(option.map(\.track.title).joined(separator: " → ")).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                        Text(option.first?.reasons.joined(separator: "  ·  ") ?? "").font(.system(size: 10.5)).foregroundStyle(Ink.dim).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .hint("Put \(option.count == 1 ? "this track" : "these tracks") between the two")
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
    }
}

/// Energy and tempo through the set, a point in the middle of every track.
private struct SetCurve: View {
    let plan: SetPlan
    let starts: [Double]
    let scale: Double

    var body: some View {
        Canvas { context, size in
            let xs = plan.tracks.indices.map { 12 + (starts[$0] + plan.tracks[$0].duration / 2) * scale }
            let bpms = plan.tracks.map { $0.bpm ?? 0 }
            let known = bpms.filter { $0 > 0 }
            let low = (known.min() ?? 0) - 2
            let high = (known.max() ?? 0) + 2
            draw(xs, bpms.map { $0 > 0 ? ($0 - low) / max(high - low, 1) : nil }, size, context, FitInk.tempo)
            draw(xs, plan.tracks.map { $0.energy.map { (Double($0) - 1) / 9 } }, size, context, FitInk.energy)
        }
        .overlay(alignment: .topLeading) {
            HStack(spacing: 10) {
                label(FitInk.tempo, "tempo")
                label(FitInk.energy, "energy")
            }
            .padding(.leading, 12).padding(.top, 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Energy and tempo through the set")
    }

    private func label(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 10)).foregroundStyle(Ink.faint)
        }
    }

    /// A line through the known values, 0 at the bottom and 1 at the top.
    private func draw(_ xs: [Double], _ values: [Double?], _ size: CGSize, _ context: GraphicsContext, _ color: Color) {
        let points = zip(xs, values).compactMap { x, v in v.map { CGPoint(x: x, y: 16 + (size.height - 22) * (1 - $0)) } }
        guard points.count > 1 else { return }
        var line = Path()
        line.move(to: points[0])
        for p in points.dropFirst() { line.addLine(to: p) }
        context.stroke(line, with: .color(color.opacity(0.9)), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        for p in points { context.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)), with: .color(color)) }
    }
}

/// Minutes along the set: a label every `every` minutes, small marks in between.
private struct SetRuler: View {
    let length: Double
    let scale: Double
    /// Minutes between labels.
    let every: Int

    var body: some View {
        Canvas { context, size in
            var minute = 0
            while Double(minute) * 60 <= length + 60 {
                let x = 12 + Double(minute) * 60 * scale
                let major = minute % every == 0
                context.fill(Path(CGRect(x: x, y: 0, width: 1, height: major ? 6 : 3)), with: .color(Ink.faint))
                if major {
                    let text = Text("\(minute / 60):\(String(format: "%02d", minute % 60))").font(.system(size: 9.5)).foregroundStyle(Ink.faint)
                    context.draw(text, at: CGPoint(x: x + 3, y: size.height - 1), anchor: .bottomLeading)
                }
                minute += every == 5 ? 1 : 5
            }
        }
        .accessibilityHidden(true)
    }
}
