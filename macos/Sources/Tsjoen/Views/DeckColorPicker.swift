import SwiftUI
import TsjoenDesign

/// Chooses the colour of one deck: a palette of colours made for the waveforms, or one of the
/// DJ's own. The deck changes colour at once.
struct DeckColorPicker: View {
    let index: Int
    @State private var own: Color
    private var colors: DeckColors { .shared }
    private var chosen: DeckColor { colors.chosen[index] }
    private var letter: String { DeckInk.decks[index].letter }

    init(index: Int) {
        self.index = index
        _own = State(initialValue: DeckColors.shared.chosen[index].swiftUI)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.medium) {
            HStack(alignment: .center, spacing: 10) {
                Text(letter)
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(.black.opacity(0.85))
                    .frame(width: 28, height: 28)
                    .background(chosen.swiftUI, in: .circle)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Deck \(letter)").font(Type.bodyStrong).foregroundStyle(Ink.text)
                    Text(chosen.name).font(.system(size: 11)).foregroundStyle(Ink.dim).contentTransition(.opacity)
                }
                Spacer()
                WavePreview(color: chosen).frame(width: 96, height: 30)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(52), spacing: 8), count: 4), spacing: 10) {
                ForEach(DeckColor.palette) { swatch($0) }
            }
            Ink.hairline.frame(height: 1)
            HStack {
                ColorPicker("Your own colour", selection: $own, supportsOpacity: false)
                    .font(Type.body)
                    .foregroundStyle(Ink.dim)
                    .onChange(of: own) { withAnimation(Motion.move) { colors.set(index, .custom(own)) } }
                Spacer()
                Button("Reset") { withAnimation(Motion.move) { colors.reset(index) } }
                    .buttonStyle(.plain)
                    .font(Type.body)
                    .foregroundStyle(chosen == DeckColor.palette[index] ? Ink.faint : Ink.dim)
                    .disabled(chosen == DeckColor.palette[index])
                    .hint("Back to \(DeckColor.palette[index].name), the colour deck \(letter) starts with")
            }
        }
        .padding(Space.large)
        .frame(width: 270)
        .background(Ink.room)
        .environment(\.colorScheme, .dark)
    }

    private func swatch(_ color: DeckColor) -> some View {
        let selected = chosen.name == color.name
        // Another deck with this colour is hard to tell apart.
        let others = colors.chosen.indices.filter { $0 != index && colors.chosen[$0].name == color.name }
        return Button { withAnimation(Motion.move) { colors.set(index, color) } } label: {
            VStack(spacing: 5) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [Ink.rgb(color.low), Ink.rgb(color.mid), Ink.rgb(color.high)], startPoint: .bottomLeading, endPoint: .topTrailing))
                        .frame(width: 34, height: 34)
                        .shadow(color: color.swiftUI.opacity(selected ? 0.75 : 0), radius: 9)
                    Circle()
                        .strokeBorder(Ink.text.opacity(selected ? 0.95 : 0), lineWidth: 2)
                        .frame(width: 42, height: 42)
                    if let other = others.first {
                        Text(DeckInk.decks[other].letter)
                            .font(.system(size: 9, weight: .heavy, design: .rounded))
                            .foregroundStyle(.black.opacity(0.85))
                            .frame(width: 15, height: 15)
                            .background(Ink.text, in: .circle)
                            .offset(x: 15, y: -15)
                    }
                }
                .frame(width: 44, height: 44)
                Text(color.name)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Ink.text : Ink.faint)
                    .lineLimit(1)
                    .fixedSize()
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .hint(others.isEmpty ? "\(color.name) for deck \(letter)" : "\(color.name) is also deck \(DeckInk.decks[others[0]].letter)'s colour: the two will be hard to tell apart")
        .placed("Colour \(color.name)")
        .accessibilityLabel(color.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A short waveform in a deck colour: bass at the bottom, mids and highs above, as the decks draw it.
private struct WavePreview: View {
    let color: DeckColor
    private static let shape: [Double] = [0.35, 0.6, 0.45, 0.85, 0.55, 0.95, 0.7, 0.5, 0.9, 0.62, 0.4, 0.75, 0.52, 0.3]

    var body: some View {
        Canvas { context, size in
            let n = Self.shape.count
            let pitch = size.width / Double(n)
            for (i, h) in Self.shape.enumerated() {
                let x = Double(i) * pitch + pitch * 0.2, w = pitch * 0.6
                let full = size.height * h
                let mid = size.height / 2
                for (part, hex) in [(1.0, color.low), (0.62, color.mid), (0.3, color.high)] {
                    let half = full * part / 2
                    context.fill(Path(roundedRect: CGRect(x: x, y: mid - half, width: w, height: 2 * half), cornerRadius: w / 2), with: .color(Ink.rgb(hex)))
                }
            }
        }
        .animation(Motion.move, value: color)
        .accessibilityHidden(true)
    }
}

extension View {
    /// Opens the colour picker of deck `index` when `isPresented` is set.
    func deckColorPopover(_ index: Int, isPresented: Binding<Bool>) -> some View {
        popover(isPresented: isPresented, arrowEdge: .bottom) { DeckColorPicker(index: index).systemHints() }
    }
}

/// A round button in a deck's colour that opens its colour picker.
struct DeckColorButton: View {
    let index: Int
    @State private var picking = false

    var body: some View {
        let ink = DeckInk.decks[index]
        Button { picking = true } label: {
            Text(ink.letter)
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .foregroundStyle(.black.opacity(0.85))
                .frame(width: 26, height: 26)
                .background(ink.accent, in: .circle)
        }
        .buttonStyle(.plain)
        .hint("The colour of deck \(ink.letter): \(DeckColors.shared.chosen[index].name). Click to change it.")
        .placed("Deck \(ink.letter) colour")
        .deckColorPopover(index, isPresented: $picking)
    }
}
