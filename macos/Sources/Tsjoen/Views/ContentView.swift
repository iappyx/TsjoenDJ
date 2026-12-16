import SwiftUI
import TsjoenDesign
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @AppStorage("showsEffects") private var showsEffects = true
    @AppStorage("showsSampler") private var showsSampler = false
    @AppStorage("showsMic") private var showsMic = false
    @AppStorage("layout") private var layout = Layout.standard
    @AppStorage("theme") private var theme = Theme.dark
    @AppStorage("waveColors") private var waveColors = WaveColors.deck

    private var stageHeight: (CGFloat, CGFloat) {
        switch layout {
        case .standard: model.showsFour ? (260, 264) : (210, 214)
        case .performance: model.showsFour ? (300, 320) : (280, 320)
        case .prep: (120, 130)
        case .stack: (110, 130)
        }
    }

    var body: some View {
        ZStack {
            Backdrop(model: model).ignoresSafeArea()
            VStack(spacing: 0) {
                TopBar(model: model).frame(height: 52)
                StageArea(model: model)
                    .frame(minHeight: layout == .prep ? 100 : hasBars ? (model.showsFour ? 100 : 110) : model.showsFour ? 120 : 150, idealHeight: stageHeight.0, maxHeight: stageHeight.1)
                    .layoutPriority(1)
                if layout == .prep {
                    prepDecks.padding(Space.medium)
                } else {
                    decks
                        .frame(height: model.showsFour ? 372 : 342)
                        .padding(Space.medium)
                }
                if hasBars {
                    // Bars keep their height while there is room; in a short window they scroll, so
                    // that the top bar and the library always stay in view.
                    // At least the tallest bar always shows whole; a bar that is switched on scrolls into view.
                    ScrollViewReader { scroller in
                        ScrollView(.vertical) { VStack(spacing: 0) { bars } }
                            .scrollBounceBehavior(.basedOnSize)
                            .scrollIndicators(.visible)
                            .scrollEdgeEffectStyle(.soft, for: .bottom)
                            .onChange(of: showsEffectsBar) { if showsEffectsBar { withAnimation(Motion.move) { scroller.scrollTo(Bar.effects, anchor: .top) } } }
                            .onChange(of: showsMic) { if showsMic { withAnimation(Motion.move) { scroller.scrollTo(Bar.mic, anchor: .top) } } }
                            .onChange(of: showsSamplerBar) { if showsSamplerBar { withAnimation(Motion.move) { scroller.scrollTo(Bar.sampler, anchor: .top) } } }
                    }
                    .clipped()
                    .frame(minHeight: model.replay == nil ? tallestBar : 0, idealHeight: barsHeight, maxHeight: barsHeight)
                    .layoutPriority(2)
                }
                if layout == .stack, model.replay == nil {
                    // Stack.
                    StackPanel(model: model)
                        .padding([.horizontal, .bottom], Space.medium)
                        .frame(minHeight: 280)
                        .transition(.opacity)
                } else if layout != .performance || model.replay != nil {
                    HStack(spacing: Space.medium) {
                        if let replay = model.replay {
                            ReplayPanel(model: model, replay: replay).transition(.opacity)
                        } else {
                            LibraryView(model: model)
                            AssistantView(model: model).frame(width: layout == .prep ? 360 : 316)
                        }
                    }
                    .padding([.horizontal, .bottom], Space.medium)
                    // A replay needs room for its timeline; the bars above scroll instead.
                    .frame(minHeight: model.replay != nil ? 290 : hasBars ? 150 : 180)
                    .transition(.opacity)
                } else {
                    // On stage: the next track is still one glance away.
                    NowNext(model: model).padding([.horizontal, .bottom], Space.medium)
                    Spacer(minLength: 0)
                }
            }
            .ignoresSafeArea()
            if model.isPaletteOpen { CommandPalette(model: model).transition(.opacity) }
            Notices(model: model)
        }
        .animation(Motion.move, value: model.isPaletteOpen)
        .animation(Motion.move, value: showsEffects)
        .animation(Motion.move, value: showsSampler)
        .animation(Motion.move, value: showsMic)
        .animation(Motion.move, value: model.showsFour)
        .animation(Motion.move, value: layout)
        // Views that read colours follow the theme by themselves; nothing is rebuilt.
        .onChange(of: theme, initial: true) { Theme.current = theme }
        .onChange(of: layout, initial: true) { model.stack.layoutChanged(isStack: layout == .stack) }  // Stack.
        .onChange(of: waveColors, initial: true) { model.allDecks.forEach { $0.recolor(waveColors) } }
        .onChange(of: DeckColors.shared.chosen) { model.allDecks.forEach { $0.recolor(waveColors) } }
        .background(Harness.isActive ? .clear : Ink.room)
        .preferredColorScheme(.dark)
        .environment(\.solidPanels, Harness.isActive)
        .tint(model.decks[0].ink.accent)
        .frame(minWidth: 1180, minHeight: 800)
        .onAppear {
            model.openSettings = { openSettings() }
            model.openReport = { openWindow(id: "report") }
        }
    }

    private var showsEffectsBar: Bool { showsEffects && layout != .prep && layout != .stack || layout == .performance }
    private var showsSamplerBar: Bool { showsSampler && layout != .prep && layout != .stack || layout == .performance }
    private var hasBars: Bool { showsEffectsBar || showsMic || showsSamplerBar }
    /// The bars at their full height, with their spacing.
    private var barsHeight: CGFloat {
        (showsEffectsBar ? 66 + Space.medium : 0) + (showsMic ? 66 + Space.medium : 0) + (showsSamplerBar ? 112 + Space.medium : 0)
    }

    private enum Bar: Hashable { case effects, mic, sampler }

    /// The tallest bar that is shown, with its spacing: the bars area is never smaller.
    private var tallestBar: CGFloat {
        showsSamplerBar ? 112 + Space.medium : 66 + Space.medium
    }

    @ViewBuilder private var bars: some View {
        if showsEffectsBar {
            EffectsBar(model: model).padding([.horizontal, .bottom], Space.medium)
                .transition(.move(edge: .top).combined(with: .opacity)).id(Bar.effects)
        }
        if showsMic {
            MicBar(model: model, mic: model.mic).padding([.horizontal, .bottom], Space.medium)
                .transition(.move(edge: .top).combined(with: .opacity)).id(Bar.mic)
        }
        if showsSamplerBar {
            SamplerBar(sampler: model.sampler).padding([.horizontal, .bottom], Space.medium)
                .transition(.move(edge: .top).combined(with: .opacity)).id(Bar.sampler)
        }
    }

    /// Small decks to listen and set cues; the library gets the room. Four in a row when they fit,
    /// else two rows of two.
    @ViewBuilder private var prepDecks: some View {
        let deck = { (i: Int) in CompactDeckView(model: model, deck: model.allDecks[i], mirrored: i % 2 == 1) }
        if model.showsFour {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: Space.medium) { ForEach([0, 2, 1, 3], id: \.self) { deck($0) } }
                    .frame(height: 180)
                VStack(spacing: Space.medium) {
                    HStack(spacing: Space.medium) { deck(0); deck(1) }
                    HStack(spacing: Space.medium) { deck(2); deck(3) }
                }
                .frame(height: 180 * 2 + Space.medium)
            }
        } else {
            HStack(alignment: .top, spacing: Space.medium) { deck(0); deck(1) }.frame(height: 180)
        }
    }

    @ViewBuilder private var decks: some View {
        HStack(alignment: .top, spacing: Space.medium) {
            if model.showsFour {
                VStack(spacing: Space.medium) { ForEach([0, 2], id: \.self) { CompactDeckView(model: model, deck: model.allDecks[$0], mirrored: false) } }
                FourMixerView(model: model).frame(width: 384)
                VStack(spacing: Space.medium) { ForEach([1, 3], id: \.self) { CompactDeckView(model: model, deck: model.allDecks[$0], mirrored: true) } }
            } else {
                DeckView(model: model, deck: model.allDecks[0], mirrored: false)
                MixerView(model: model).frame(width: 316)
                DeckView(model: model, deck: model.allDecks[1], mirrored: true)
            }
        }
    }
}

/// The two big waveforms with what is coming up.
struct StageArea: View {
    let model: AppModel

    var body: some View {
        ZStack {
            Stage(model: model)
            VStack(spacing: 3) {
                ForEach(model.lanes, id: \.self) { LaneOverlay(deck: model.allDecks[$0], compact: model.showsFour, meter: model.preferences.phraseMeter) }
            }
        }
        .overlay(alignment: .top) { Ink.hairline.frame(height: 1) }
        .overlay(alignment: .bottom) { Ink.hairline.frame(height: 1) }
    }
}

struct LaneOverlay: View {
    let deck: Deck
    var compact = false
    var meter = true
    @State private var picking = false

    var body: some View {
        HStack {
            if deck.isLoaded {
                HStack(spacing: 8) {
                    Button { picking = true } label: {
                        Text(deck.ink.letter)
                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                            .foregroundStyle(.black.opacity(0.85))
                            .frame(width: 24, height: 24)
                            .background(deck.ink.accent, in: .circle)
                    }
                    .buttonStyle(.plain)
                    .hint("Deck \(deck.ink.letter). Click to choose its colour.")
                    .placed("Deck \(deck.ink.letter) colour")
                    .deckColorPopover(deck.index, isPresented: $picking)
                    if let section = deck.section {
                        // The colour of the part, as on the strip under the overview.
                        Circle().fill(section.color).frame(width: 8, height: 8)
                        Text(section.title).font(Type.bodyStrong).foregroundStyle(Ink.text).contentTransition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
                Spacer()
                if meter, let bar = deck.phraseBar {
                    PhraseMeter(bar: bar, inStep: deck.inPhrase, tint: deck.ink.accent)
                        .scaleEffect(compact ? 0.86 : 1, anchor: .trailing)
                }
                if let next = deck.upcoming {
                    Upcoming(title: next.title, bars: next.bars, color: color(next.title)).scaleEffect(compact ? 0.86 : 1, anchor: .trailing)
                        .allowsHitTesting(false)
                }
            } else {
                Text("Deck \(deck.ink.letter) is empty").font(Type.body).foregroundStyle(Ink.faint)
                    .allowsHitTesting(false)
                Spacer()
            }
        }
        .padding(.horizontal, Space.large)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Motion.move, value: deck.section)
    }

    private func color(_ title: String) -> Color {
        deck.details?.sections.first { $0.kind.title == title }?.kind.color ?? deck.ink.accent
    }
}

/// The bar of its phrase the deck is at, of eight; green while the deck is at the same bar of its
/// phrase as the deck it follows.
struct PhraseMeter: View {
    let bar: Int
    let inStep: Bool
    let tint: Color

    var body: some View {
        let lit = inStep ? Color.green : tint
        HStack(spacing: 3) {
            ForEach(1...8, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(i == bar ? lit : i < bar ? lit.opacity(0.4) : Color.white.opacity(0.12))
                    .frame(width: i == 1 || i == 5 ? 7 : 5, height: 14)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .panel(tint: inStep ? Color.green.opacity(0.18) : .clear)
        .animation(Motion.press, value: bar)
        .animation(Motion.move, value: inStep)
        .hint(inStep
            ? "Bar \(bar) of 8 of this phrase, in step with the deck it follows."
            : "Bar \(bar) of 8 of this phrase. Display only: to line it up with the deck it follows, hold ⇧ and click this deck's Sync button (⇧E / ⇧P).")
        .accessibilityElement()
        .accessibilityLabel("Phrase")
        .accessibilityValue("bar \(bar) of 8\(inStep ? ", in step" : "")")
    }
}

/// "DROP in 12 bars"
struct Upcoming: View {
    let title: String
    let bars: Int
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Text(title.uppercased()).font(.system(size: 11, weight: .heavy)).tracking(0.8).foregroundStyle(color)
            Text("in").font(.system(size: 11)).foregroundStyle(Ink.dim)
            Text("\(bars)")
                .font(.system(size: 17, weight: .bold, design: .rounded)).monospacedDigit()
                .contentTransition(.numericText(countsDown: true))
            Text(bars == 1 ? "bar" : "bars").font(.system(size: 11)).foregroundStyle(Ink.dim)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .panel(tint: color.opacity(bars <= 4 ? 0.35 : 0.08))
        .animation(Motion.move, value: bars)
        .accessibilityElement(children: .combine)
    }
}

struct Notices: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 8) {
            ForEach(model.notices) { notice in
                HStack(spacing: 10) {
                    Image(systemName: notice.icon).foregroundStyle(notice.isProblem ? Ink.warning : Color.green)
                    Text(notice.text).font(Type.body).foregroundStyle(Ink.text)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 38)
                .panel()
                .onTapGesture { model.dismiss(notice) }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .padding(.top, 60)
    }
}

/// How the window is divided.
enum Layout: String, CaseIterable, Identifiable {
    /// Decks, mixer and library.
    case standard = "Standard"
    /// For playing: bigger waveforms, effects and sampler, no library.
    case performance = "Performance"
    /// For preparing: small decks and a big library.
    case prep = "Prep"
    /// Stack: the decks and the mixer, with loops caught from them underneath.
    case stack = "Stack"
    var id: String { rawValue }
    var help: String {
        switch self {
        case .standard: "Decks, mixer and library"
        case .performance: "Bigger waveforms, effects and sampler; the library steps aside"
        case .prep: "Small decks and a big library, to sort and listen"
        case .stack: "Decks and mixer, with a mashup of loops caught from them underneath"
        }
    }
}

/// In the performance layout: what the assistant would play next, with a way back to the library.
private struct NowNext: View {
    let model: AppModel
    @AppStorage("layout") private var layout = Layout.standard

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "music.note.list").foregroundStyle(Ink.dim)
            if let next = model.assistant.suggestions.first {
                Text("Next up").font(Type.label).foregroundStyle(Ink.faint)
                Text(next.track.title).font(Type.bodyStrong).foregroundStyle(Ink.text).lineLimit(1)
                Text(next.track.artist).font(Type.body).foregroundStyle(Ink.dim).lineLimit(1)
            } else {
                Text("Load a track to see what goes with it").font(Type.body).foregroundStyle(Ink.faint)
            }
            Spacer()
            // Automix can switch itself on here, in gig mode; it can be seen and stopped.
            MixControls(model: model).frame(width: 250)
            Button("Show the Library") { layout = .standard }.buttonStyle(.plain).font(Type.bodyStrong).foregroundStyle(Ink.dim)
        }
        .padding(.horizontal, 16).frame(height: 44)
        .background(Ink.card, in: .rect(cornerRadius: Space.corner))
        .overlay(RoundedRectangle(cornerRadius: Space.corner).strokeBorder(Ink.cardEdge))
    }
}
