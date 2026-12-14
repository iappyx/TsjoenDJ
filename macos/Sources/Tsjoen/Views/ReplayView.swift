import SwiftUI
import TsjoenCore
import TsjoenDesign

/// Takes the place of the library while a set is played again.
struct ReplayPanel: View {
    let model: AppModel
    @Bindable var replay: Replay
    @State private var tab = Tab.tips

    enum Tab: String, CaseIterable { case tips = "Tips", actions = "Actions" }

    var body: some View {
        Card(tint: DeckInk.decks[0].accent) {
            VStack(spacing: 0) {
                header
                Ink.hairline.frame(height: 1)
                switch replay.stage {
                case .ready:
                    if let story = replay.story {
                        HStack(spacing: 0) {
                            VStack(spacing: 0) {
                                transport(story)
                                SetTimeline(replay: replay, story: story, names: model.replayNames)
                                    .padding([.horizontal, .bottom], Space.medium)
                            }
                            Ink.hairline.frame(width: 1)
                            side(story).frame(width: 372)
                        }
                    }
                case .gathering(let done, let total):
                    waiting(total == 0 ? "Looking at the set" : "Getting the tracks ready, \(done) of \(total)", total == 0 ? nil : Double(done) / Double(max(total, 1)))
                case .listening(let p):
                    waiting("Listening to the set", p)
                case .failed(let message):
                    waiting(message, nil, problem: true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Replay")
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Button { model.closeReplay() } label: {
                Label("Back to Live", systemImage: "chevron.left").font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(PanelButtonStyle())
            .hint("Stop the replay and go back to playing live yourself")
            VStack(alignment: .leading, spacing: 1) {
                Text("Replay").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                Text(replay.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            }
            Spacer(minLength: 8)
            if replay.isUpdating { ProgressView().controlSize(.small).hint("Working out the set again after your change") }
            if replay.hasEdits {
                Picker("Version", selection: $replay.showsBefore) {
                    Text("Before").tag(true)
                    Text("After").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 140)
                .hint("Before: the set as you played it. After: with your fixes. Changes are made in After.")
            }
            HStack(spacing: 4) {
                Button { replay.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .disabled(replay.undoLabel == nil || !replay.canEdit)
                    .hint(replay.undoLabel.map { "Undo \($0)" } ?? "Nothing to undo yet")
                    .accessibilityLabel("Undo")
                Button { replay.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .disabled(replay.redoLabel == nil || !replay.canEdit)
                    .hint(replay.redoLabel.map { "Redo \($0)" } ?? "Nothing to redo")
                    .accessibilityLabel("Redo")
            }
            .buttonStyle(PanelButtonStyle())
            Button { replay.export() } label: {
                HStack(spacing: 6) {
                    if let p = replay.exporting {
                        ProgressView(value: p).progressViewStyle(.circular).controlSize(.mini)
                        Text("Saving \(Int(p * 100)) %").monospacedDigit()
                    } else {
                        Image(systemName: "square.and.arrow.down")
                        Text("Save as Recording")
                    }
                }
            }
            .buttonStyle(PanelButtonStyle(tint: replay.hasEdits ? DeckInk.decks[0].accent : nil))
            .disabled(replay.stage != .ready || replay.exporting != nil || replay.isUpdating)
            .hint(replay.exporting != nil
                ? "Saving the set as a sound file; you can keep listening meanwhile"
                : "Save the set\(replay.hasEdits ? " with your fixes" : "") as a WAV sound file with a track list, in your recordings folder")
        }
        .padding(.horizontal, Space.medium).frame(height: 52)
    }

    // MARK: Transport

    private func transport(_ story: SetStory) -> some View {
        HStack(spacing: 12) {
            LitButton(
                replay.isPlaying ? "Pause the replay" : "Play the replay", icon: replay.isPlaying ? "pause.fill" : "play.fill", on: replay.isPlaying, tint: DeckInk.decks[0].accent, height: 34,
                hint: replay.isPlaying ? "Pause the replay. Space does the same." : "Play the set again from the playhead, on the decks. Space does the same."
            ) {
                replay.togglePlay()
            }
            .frame(width: 44)
            // Space plays and pauses through `Keys`, which leaves it alone while you type.
            Text("\(clockText(seconds(replay.position))) / \(clockText(seconds(story.frames)))")
                .font(Type.number).foregroundStyle(Ink.dim)
            Spacer(minLength: 8)
            switch replay.hands {
            case .replay:
                if replay.isPlaying {
                    Label("Touch any control to take over", systemImage: "hand.point.up.left").font(.system(size: 12)).foregroundStyle(Ink.faint)
                        .hint("Take over: move any deck control and play along yourself; what you do replaces that part of the set.")
                } else {
                    Text(replay.showsBefore ? "As you played it" : replay.hasEdits ? "With your fixes" : "As you played it").font(.system(size: 12)).foregroundStyle(Ink.faint)
                }
            case .dj:
                HStack(spacing: 8) {
                    Circle().fill(Ink.record).frame(width: 8, height: 8).symbolEffect(.pulse)
                    Text("You’re playing").font(.system(size: 12, weight: .semibold))
                    Button("Hand Back") { replay.handBack() }
                        .buttonStyle(PanelButtonStyle(tint: Ink.warning))
                        .hint("Hand back: keep what you just played; the replay carries on with the rest of the set as it was.")
                }
                .transition(.opacity)
            case .handingBack:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Putting your take in the set").font(.system(size: 12)).foregroundStyle(Ink.dim)
                }
            }
        }
        .padding(.horizontal, Space.medium).frame(height: 50)
        .animation(Motion.move, value: replay.hands)
    }

    private func seconds(_ frames: UInt64) -> Int { (Double(frames) / replay.sampleRate).wholeOrZero }

    // MARK: Side

    private func side(_ story: SetStory) -> some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $tab) {
                Text(tipsTitle(story)).tag(Tab.tips)
                Text("Actions").tag(Tab.actions)
            }
            .pickerStyle(.segmented).labelsHidden()
            .hint("Tips: likely mistakes in the set, with fixes. Actions: everything you did, in order.")
            .padding(Space.medium)
            switch tab {
            case .tips: TipsList(replay: replay, story: story)
            case .actions: ActionsList(replay: replay, story: story, names: model.replayNames)
            }
        }
    }

    private func tipsTitle(_ story: SetStory) -> String {
        let n = story.issues.filter { !$0.question }.count
        return n == 0 ? "Tips" : "Tips (\(n))"
    }

    private func waiting(_ text: String, _ progress: Double?, problem: Bool = false) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: problem ? "exclamationmark.triangle" : "waveform.path.ecg").font(.system(size: 28)).foregroundStyle(problem ? Ink.warning : Ink.dim)
                .symbolEffect(.variableColor.iterative, isActive: !problem)
            Text(text).font(Type.bodyStrong).multilineTextAlignment(.center)
            if let progress { ProgressView(value: progress).frame(width: 260) }
            if !problem {
                Text("Your set is played once without sound, to find every track, transition and mistake.")
                    .font(.system(size: 12)).foregroundStyle(Ink.faint).multilineTextAlignment(.center).frame(maxWidth: 420)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }
}

// MARK: - Timeline

/// The whole set at once: its loudness, the tracks on each deck, the transitions and the tips.
struct SetTimeline: View {
    @Bindable var replay: Replay
    let story: SetStory
    let names: [Int64: String]
    @State private var hover: CGFloat?
    /// What the drawing needs from the story, worked out once per story rather than per redraw.
    @State private var cache = TimelineCache()

    private var lanes: Int { (story.plays.map { Int($0.deck) }.max() ?? 1) >= 2 ? 4 : 2 }

    /// The part of the log with music in it, with a little room on both sides.
    private var range: (lo: Double, hi: Double) {
        let room = replay.sampleRate * 6
        let first = Double(story.plays.map(\.start).min() ?? 0)
        let last = Double(max(story.plays.map(\.end).max() ?? story.frames, 1))
        return (max(0, first - room), max(last + room, first + room * 2))
    }

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let (lo, hi) = range
            let x = { (f: UInt64) in CGFloat((Double(f) - lo) / (hi - lo)) * size.width }
            let frame = { (px: CGFloat) in (lo + Double(min(max(px / size.width, 0), 1)) * (hi - lo)).framesOrZero }
            ZStack(alignment: .topLeading) {
                Canvas { c, size in draw(c, size, x, cache.prepared(for: story, version: replay.storyVersion, before: replay.showsBefore)) }
                    .hint("The whole set: loudness on top, one lane per deck below. Click anywhere to jump there.")
                ForEach(story.transitions, id: \.index) { t in
                    let (a, b) = (x(t.start), max(x(t.end), x(t.start) + 6))
                    Button { replay.selectedTransition = t.index } label: {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.white.opacity(replay.selectedTransition == t.index ? 0.22 : 0.001))
                            .frame(width: b - a, height: lanesHeight(size))
                    }
                    .buttonStyle(.plain)
                    .position(x: (a + b) / 2, y: top(size) + lanesHeight(size) / 2)
                    .hint("\(t.name)\(t.bars > 0 ? ", \(bars(t.bars))" : ""): the change from one track to the next. Click to listen to it or change it.")
                    .accessibilityLabel("Change: \(t.name)")
                    .popover(isPresented: Binding(get: { replay.selectedTransition == t.index }, set: { if !$0 { replay.selectedTransition = nil } })) {
                        TransitionCard(replay: replay, story: story, transition: t, names: names).systemHints()
                    }
                }
                ForEach(story.issues.filter { !$0.question || replay.selectedIssue == $0.index }, id: \.index) { i in
                    Button {
                        replay.selectedIssue = i.index
                        replay.seek(to: i.start.saturatingSub((replay.sampleRate * 3).framesOrZero))
                    } label: {
                        Image(systemName: "exclamationmark")
                            .font(.system(size: 9, weight: .heavy)).foregroundStyle(.black)
                            .frame(width: 16, height: 16)
                            .background(Ink.warning.opacity(replay.selectedIssue == i.index ? 1 : 0.85), in: .circle)
                            .shadow(color: Ink.warning.opacity(0.6), radius: replay.selectedIssue == i.index ? 6 : 0)
                    }
                    .buttonStyle(.plain)
                    .position(x: x(i.start), y: 9)
                    .hint("\(i.text). Click to jump to just before it.")
                    .accessibilityLabel(i.text)
                }
            }
            .contentShape(.rect)
            .gesture(SpatialTapGesture().onEnded { e in
                replay.selectedTransition = nil
                replay.seek(to: frame(e.location.x))
            })
            .onContinuousHover { phase in
                if case .active(let p) = phase { hover = p.x } else { hover = nil }
            }
            .overlay(alignment: .topLeading) {
                if let hover {
                    Text(clockText((Double(frame(hover)) / replay.sampleRate).wholeOrZero))
                        .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.7), in: .capsule)
                        .offset(x: min(max(hover - 16, 0), size.width - 40), y: size.height - 18)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(minHeight: 150)
        .accessibilityElement()
        .accessibilityLabel("Timeline of the set")
        .accessibilityValue("\(story.plays.count) tracks, \(story.transitions.count) transitions")
    }

    private func top(_ size: CGSize) -> CGFloat { 20 + level(size) + 6 }
    private func level(_ size: CGSize) -> CGFloat { max(30, size.height * 0.26) }
    private func lanesHeight(_ size: CGSize) -> CGFloat { size.height - top(size) - 16 }

    private func bars(_ b: Double) -> String { "\(b.formatted(.number.precision(.fractionLength(0...1)))) bars" }

    private func draw(_ c: GraphicsContext, _ size: CGSize, _ x: (UInt64) -> CGFloat, _ cache: TimelineCache) {
        let levelTop: CGFloat = 20
        let h = level(size)
        // The set's loudness, mirrored around its middle.
        if !story.level.isEmpty {
            let peak = cache.peak
            let mid = levelTop + h / 2
            var path = Path()
            let step = max(story.step, 1)
            let (lo, hi) = range
            let count = story.level.count
            let first = min(lo.wholeOrZero / Int(clamping: step), count - 1), last = min(count - 1, hi.wholeOrZero / Int(clamping: step))
            let stride = max(1, (last - first) / Int(max(size.width, 1)))
            path.move(to: CGPoint(x: x(UInt64(first) * step), y: mid))
            for i in Swift.stride(from: first, through: max(first, last), by: stride) {
                let v = CGFloat(min(story.level[i] / peak, 1)) * h / 2
                path.addLine(to: CGPoint(x: x(UInt64(i) * step), y: mid - v))
            }
            for i in Swift.stride(from: max(first, last), through: first, by: -stride) {
                let v = CGFloat(min(story.level[i] / peak, 1)) * h / 2
                path.addLine(to: CGPoint(x: x(UInt64(i) * step), y: mid + v))
            }
            path.closeSubpath()
            let played = x(replay.position)
            c.fill(path, with: .color(.white.opacity(0.22)))
            var past = c
            past.clip(to: Path(CGRect(x: 0, y: 0, width: played, height: size.height)))
            past.fill(path, with: .linearGradient(Gradient(colors: [DeckInk.decks[0].accent.opacity(0.85), DeckInk.decks[1].accent.opacity(0.85)]), startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
        }
        // One lane per deck.
        let laneTop = top(size)
        let laneH = (lanesHeight(size) - CGFloat(lanes - 1) * 4) / CGFloat(lanes)
        for d in 0..<lanes {
            let y = laneTop + CGFloat(d) * (laneH + 4)
            c.fill(Path(roundedRect: CGRect(x: 0, y: y, width: size.width, height: laneH), cornerRadius: 6), with: .color(Ink.well))
            c.draw(Text(DeckInk.decks[d].letter).font(.system(size: 10, weight: .heavy)).foregroundStyle(DeckInk.decks[d].accent.opacity(0.7)), at: CGPoint(x: 9, y: y + laneH / 2))
        }
        for t in story.transitions {
            let a = x(t.start), b = max(x(t.end), x(t.start) + 2)
            let from = DeckInk.decks[Int(story.plays[Int(t.from)].deck) % 4].accent, to = DeckInk.decks[Int(story.plays[Int(t.to)].deck) % 4].accent
            c.fill(
                Path(roundedRect: CGRect(x: a, y: laneTop - 3, width: b - a, height: lanesHeight(size) + 6), cornerRadius: 4),
                with: .linearGradient(Gradient(colors: [from.opacity(0.28), to.opacity(0.28)]), startPoint: CGPoint(x: a, y: 0), endPoint: CGPoint(x: b, y: 0)))
        }
        for p in story.plays {
            let d = Int(p.deck) % 4
            let y = laneTop + CGFloat(d % lanes) * (laneH + 4)
            let rect = CGRect(x: x(p.start), y: y + 2, width: max(x(p.end) - x(p.start), 3), height: laneH - 4)
            let ink = DeckInk.decks[d]
            c.fill(Path(roundedRect: rect, cornerRadius: 5), with: .linearGradient(Gradient(colors: [ink.accent.opacity(0.75), ink.low.opacity(0.55)]), startPoint: CGPoint(x: rect.minX, y: rect.minY), endPoint: CGPoint(x: rect.minX, y: rect.maxY)))
            if rect.width > 46 {
                var inner = c
                inner.clip(to: Path(rect.insetBy(dx: 6, dy: 0)))
                let title = names[p.trackId] ?? "Track \(p.number)"
                inner.draw(Text("\(p.number)  \(title)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.black.opacity(0.8)), at: CGPoint(x: rect.minX + 7, y: rect.midY), anchor: .leading)
            }
        }
        var free: CGFloat = -.infinity
        for t in cache.sorted {
            let a = x(t.start), b = max(x(t.end), x(t.start) + 2)
            let label = c.resolve(Text(t.name).font(.system(size: 10, weight: .bold)).foregroundStyle(.white))
            let w = cache.width(of: t.name) { label.measure(in: size).width } + 12
            let rect = CGRect(x: (a + b) / 2 - w / 2, y: laneTop + lanesHeight(size) / 2 - 9, width: w, height: 18)
            // Close transitions keep their band; the name goes where there is room.
            guard rect.minX > free + 4 else { continue }
            free = rect.maxX
            c.fill(Path(roundedRect: rect, cornerRadius: 9), with: .color(.black.opacity(0.72)))
            c.stroke(Path(roundedRect: rect, cornerRadius: 9), with: .color(.white.opacity(0.25)), lineWidth: 1)
            c.draw(label, at: CGPoint(x: rect.midX, y: rect.midY))
        }
        // Questions are small marks; mistakes have buttons of their own.
        for i in story.issues where i.question {
            c.fill(Path(ellipseIn: CGRect(x: x(i.start) - 2.5, y: 6.5, width: 5, height: 5)), with: .color(.white.opacity(0.35)))
        }
        // Minutes along the bottom.
        let minutes = (range.hi - range.lo) / replay.sampleRate / 60
        let every: Double = minutes > 90 ? 15 : minutes > 40 ? 10 : minutes > 8 ? 5 : 1
        let end = range.hi / replay.sampleRate / 60
        var m = (range.lo / replay.sampleRate / 60 / every).rounded(.up) * every
        while m < end {
            let px = x((m * 60 * replay.sampleRate).framesOrZero)
            c.fill(Path(CGRect(x: px, y: size.height - 12, width: 1, height: 4)), with: .color(.white.opacity(0.25)))
            c.draw(Text("\(Int(m))′").font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.4)), at: CGPoint(x: px + 3, y: size.height - 10), anchor: .leading)
            m += every
        }
        // The playhead.
        let px = x(replay.position)
        c.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: size.height - 14)), with: .color(.white))
        c.fill(Path(ellipseIn: CGRect(x: px - 4, y: levelTop - 4, width: 8, height: 8)), with: .color(.white))
    }
}

/// Values the timeline draws from a story, kept until the story changes.
@MainActor
final class TimelineCache {
    private var key: (version: Int, before: Bool)?
    private(set) var peak: Float = 1
    private(set) var sorted: [SetTransition] = []
    private var widths: [String: CGFloat] = [:]

    func prepared(for story: SetStory, version: Int, before: Bool) -> TimelineCache {
        if let key, key.version == version, key.before == before { return self }
        key = (version, before)
        peak = max(story.level.max() ?? 1, 0.05)
        sorted = story.transitions.sorted { $0.start < $1.start }
        return self
    }

    /// The width of a label, measured once.
    func width(of name: String, measure: () -> CGFloat) -> CGFloat {
        if let known = widths[name] { return known }
        let w = measure()
        widths[name] = w
        return w
    }
}

/// A transition, with what can be done about it.
struct TransitionCard: View {
    let replay: Replay
    let story: SetStory
    let transition: SetTransition
    let names: [Int64: String]

    var body: some View {
        let t = transition
        let from = story.plays[Int(t.from)], to = story.plays[Int(t.to)]
        VStack(alignment: .leading, spacing: 10) {
            Text(t.name).font(.system(size: 15, weight: .semibold))
            Text("\(names[from.trackId] ?? "Track \(from.number)") → \(names[to.trackId] ?? "Track \(to.number)")")
                .font(.system(size: 12)).foregroundStyle(Ink.dim).lineLimit(2)
            Text("At \(clockText((Double(t.start) / replay.sampleRate).wholeOrZero))\(t.bars > 0 ? ", \(t.bars.formatted(.number.precision(.fractionLength(0...1)))) bars" : "")")
                .font(.system(size: 12)).foregroundStyle(Ink.faint)
            Divider()
            Button {
                replay.seek(to: t.start.saturatingSub((replay.sampleRate * 4).framesOrZero))
                if !replay.isPlaying { replay.play() }
            } label: { Label("Listen", systemImage: "headphones") }
            .help("Play from a few seconds before this transition")
            HStack {
                Button { replay.move(t, bars: -1) } label: { Label("A Bar Earlier", systemImage: "backward") }
                    .help("Start this transition one bar (four beats) earlier")
                Button { replay.move(t, bars: 1) } label: { Label("A Bar Later", systemImage: "forward") }
                    .help("Start this transition one bar (four beats) later")
            }
            .disabled(!replay.canEdit)
            Menu {
                ForEach(Recipe.allCases) { r in
                    Button("\(r.rawValue): \(r.summary)") { replay.use(r, for: t) }
                }
            } label: {
                Label("Use a Mix Button Transition", systemImage: "wand.and.stars")
            }
            .menuStyle(.button).fixedSize()
            .disabled(!replay.canEdit)
            .help("Redo this transition the way the Mix button plays it, with the style you pick")
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }
}

// MARK: - Tips

struct TipsList: View {
    @Bindable var replay: Replay
    let story: SetStory
    @State private var showsQuestions = false

    var body: some View {
        let mistakes = story.issues.filter { !$0.question }
        let questions = story.issues.filter(\.question)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if mistakes.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "checkmark.seal").font(.system(size: 22)).foregroundStyle(Color.green.opacity(0.8))
                            Text("Nothing seems wrong").font(Type.bodyStrong)
                            Text("Listen anyway: the ear is the judge.").font(.system(size: 12)).foregroundStyle(Ink.faint)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                    }
                    ForEach(mistakes, id: \.index) { tip($0).id($0.index) }
                    if !questions.isEmpty {
                        DisclosureGroup(isExpanded: $showsQuestions) {
                            ForEach(questions, id: \.index) { tip($0).id($0.index) }
                        } label: {
                            Text("Jumps the audience heard (\(questions.count))").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.dim)
                                .hint("Places where you jumped within a track. Often meant, so they are not counted as tips.")
                        }
                        .padding(.top, 6)
                    }
                }
                .padding([.horizontal, .bottom], Space.medium)
            }
            .onChange(of: replay.selectedIssue) { _, i in
                if let i { withAnimation(Motion.move) { proxy.scrollTo(i, anchor: .center) } }
            }
        }
    }

    private func icon(_ kind: SetIssueKind) -> String {
        switch kind {
        case .bassClash: "waveform.path"
        case .outOfStep: "metronome"
        case .tooLoud: "speaker.wave.3"
        case .silence: "speaker.slash"
        case .twoSingers: "music.mic"
        case .jump: "arrow.uturn.right"
        }
    }

    private func tip(_ i: SetIssue) -> some View {
        let selected = replay.selectedIssue == i.index
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: icon(i.kind)).font(.system(size: 13, weight: .semibold)).foregroundStyle(i.question ? Ink.dim : Ink.warning).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(i.text).font(.system(size: 13, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                    Text("At \(clockText((Double(i.start) / replay.sampleRate).wholeOrZero))\(i.deck.map { ", deck \(DeckInk.decks[Int($0) % 4].letter)" } ?? "")")
                        .font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
            }
            .hint("Click to mark this moment on the timeline")
            HStack(spacing: 6) {
                Button {
                    replay.selectedIssue = i.index
                    replay.seek(to: i.start.saturatingSub((replay.sampleRate * 3).framesOrZero))
                    if !replay.isPlaying { replay.play() }
                } label: { Label("Listen", systemImage: "headphones") }
                .buttonStyle(PanelButtonStyle())
                .hint("Play from a few seconds before this moment")
                if let fix = i.fix {
                    Button { replay.fix(i) } label: { Label(fix, systemImage: "wand.and.stars") }
                        .buttonStyle(PanelButtonStyle(tint: i.question ? nil : Ink.warning))
                        .disabled(!replay.canEdit)
                        .hint(replay.canEdit
                            ? "Let Tsjoen DJ fix this in the After version of the set. Undo takes it back."
                            : "Not now: hand back, or wait until the set is worked out or saved")
                }
            }
            .padding(.leading, 27)
        }
        .padding(10)
        .background(Color.white.opacity(selected ? 0.09 : 0.035), in: .rect(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? Ink.warning.opacity(0.5) : .clear))
        .contentShape(.rect)
        .onTapGesture { replay.selectedIssue = i.index }
    }
}

// MARK: - Actions

struct ActionsList: View {
    @Bindable var replay: Replay
    let story: SetStory
    let names: [Int64: String]
    @State private var filter: SetActionKind?
    @State private var showsSmall = false
    @State private var follows = true

    private static let filters: [(SetActionKind?, String)] = [
        (nil, "Everything"), (.mixer, "Mixer"), (.transport, "Play and jumps"), (.effects, "Effects and sampler"), (.tempo, "Tempo and sync"),
        (.voice, "Voice and music"), (.mixButton, "Mix button"), (.track, "Loading"),
    ]

    private var shown: [SetAction] {
        story.actions.filter { (showsSmall || !$0.minor) && (filter == nil || $0.kind == filter) }
    }

    /// The action under the playhead.
    private var current: UInt32? {
        let p = replay.position
        return shown.last { $0.start <= p }?.index
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(Self.filters, id: \.1) { f in
                        Toggle(f.1, isOn: Binding(get: { filter == f.0 }, set: { _ in filter = f.0 }))
                    }
                    Divider()
                    Toggle("Small adjustments", isOn: $showsSmall)
                } label: {
                    Label(Self.filters.first { $0.0 == filter }?.1 ?? "Everything", systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.button).buttonStyle(PanelButtonStyle()).fixedSize()
                .hint("Show only one kind of action. Small adjustments and setup are hidden unless you turn them on.")
                Spacer()
                Text("\(shown.count) actions").font(.system(size: 11)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, Space.medium).padding(.bottom, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                        ForEach(chapters(), id: \.0) { chapter, actions in
                            Section {
                                ForEach(actions, id: \.index) { row($0).id($0.index) }
                            } header: {
                                header(chapter)
                            }
                        }
                    }
                    .padding(.bottom, Space.medium)
                }
                .onChange(of: current) { _, c in
                    if let c, follows, replay.isPlaying { withAnimation(Motion.move) { proxy.scrollTo(c, anchor: .center) } }
                }
            }
        }
    }

    /// Actions per track, in the order of the set.
    private func chapters() -> [(Int, [SetAction])] {
        var out: [(Int, [SetAction])] = []
        for a in shown {
            let c = a.chapter.map(Int.init) ?? -1
            if out.last?.0 == c { out[out.count - 1].1.append(a) } else { out.append((c, [a])) }
        }
        return out
    }

    private func header(_ chapter: Int) -> some View {
        HStack(spacing: 8) {
            if chapter >= 0, story.plays.indices.contains(chapter) {
                let p = story.plays[chapter]
                Text("\(p.number)").font(.system(size: 10, weight: .heavy)).foregroundStyle(.black)
                    .frame(width: 18, height: 18).background(DeckInk.decks[Int(p.deck) % 4].accent, in: .circle)
                Text(names[p.trackId] ?? "Track \(p.number)").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Text("on \(DeckInk.decks[Int(p.deck) % 4].letter)").font(.system(size: 11)).foregroundStyle(Ink.faint)
            } else {
                Text("Before the first track").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.dim)
            }
            Spacer()
        }
        .padding(.horizontal, Space.medium).frame(height: 30)
        .background(Ink.room.opacity(0.92))
    }

    private func row(_ a: SetAction) -> some View {
        let now = current == a.index
        return Button {
            replay.seek(to: a.start.saturatingSub((replay.sampleRate * 2).framesOrZero))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(clockText((Double(a.start) / replay.sampleRate).wholeOrZero)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.faint)
                    .frame(width: 40, alignment: .trailing)
                Text(a.text).font(.system(size: 12.5)).foregroundStyle(a.minor ? Ink.dim : Ink.text).lineLimit(2)
                if let note = a.note { Text(note).font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.warning) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.medium).padding(.vertical, 5)
            .background(now ? Color.white.opacity(0.10) : .clear)
            .overlay(alignment: .leading) {
                if let d = a.deck { DeckInk.decks[Int(d) % 4].accent.frame(width: 2).opacity(0.8) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .hint("Click to jump here. Right-click to listen from here, or leave this action out of the set.")
        .contextMenu {
            Button("Listen From Here") {
                replay.seek(to: a.start.saturatingSub((replay.sampleRate * 2).framesOrZero))
                if !replay.isPlaying { replay.play() }
            }
            Button("Leave Out", role: .destructive) { replay.leaveOut(a) }.disabled(!replay.canEdit)
        }
    }
}
