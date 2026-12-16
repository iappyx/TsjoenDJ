import SwiftUI
import TsjoenCore
import TsjoenDesign

/// What to play next, why, and a button that does the mix.
struct AssistantView: View {
    let model: AppModel
    @Bindable var assistant: Assistant
    @Bindable var mixer: Mixer

    init(model: AppModel) {
        self.model = model
        assistant = model.assistant
        mixer = model.mixer
    }

    var body: some View {
        Card {
            VStack(spacing: 0) {
                if let route = assistant.route {
                    RoutePanel(model: model, route: route)
                } else {
                    header
                    if assistant.suggestions.isEmpty { empty } else { list }
                }
                footer
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Next up")
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Next Up").font(.system(size: 14, weight: .semibold))
            Spacer()
            HStack(spacing: 2) {
                direction(.down, "arrow.down.right", "Calmer", "Calmer: suggest tracks with less energy, to bring the room down")
                direction(.hold, "arrow.right", "Same energy", "Same energy: suggest tracks that keep the room where it is")
                direction(.up, "arrow.up.right", "More energy", "More energy: suggest tracks that lift the room up")
            }
            .padding(2)
            .background(Ink.well, in: .capsule)
        }
        .padding(.horizontal, 14).frame(height: 48)
    }

    private func direction(_ d: SetDirection, _ icon: String, _ name: String, _ hint: String) -> some View {
        let on = assistant.direction == d
        return Button { assistant.direction = d } label: {
            Image(systemName: icon).font(.system(size: 11, weight: .bold))
                .foregroundStyle(on ? Color.black.opacity(0.85) : Ink.dim)
                .frame(width: 28, height: 22)
                .background(Color.white.opacity(on ? 0.9 : 0), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain).hint(hint).accessibilityLabel(name).accessibilityAddTraits(on ? .isSelected : [])
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(assistant.suggestions, id: \.track.id) { SuggestionRow(model: model, next: $0) }
            }
            .padding(.horizontal, 6)
        }
        .scrollIndicators(.never)
    }

    private var empty: some View {
        VStack(spacing: 5) {
            Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 20)).foregroundStyle(Ink.faint)
            Text(assistant.basis == nil ? "Load a track to see what goes with it" : "Nothing fits yet.\nMore tracks join as they are analysed.")
                .font(.system(size: 12)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        MixControls(model: model)
            .padding(10)
            .overlay(alignment: .top) { Ink.hairline.frame(height: 1) }
    }
}

/// The Mix button with its transitions, and Automix.
struct MixControls: View {
    @Bindable var assistant: Assistant
    @Bindable var mixer: Mixer
    /// A mixer outside the app mixes: the Mix button and Automix move faders it does not hear.
    let outside: Bool

    init(model: AppModel) {
        assistant = model.assistant
        mixer = model.mixer
        outside = model.mixesOutside
    }

    var body: some View {
        controls
            .disabled(outside)
            .opacity(outside ? 0.35 : 1)
            .hint(outside ? "The Mix button and Automix rest while a mixer outside the app mixes (Settings ▸ Audio ▸ Mixer)." : nil)
    }

    private var controls: some View {
        HStack(spacing: 8) {
            mixButton
            PressButton(
                "Automix: plays on by itself with these suggestions",
                hint: assistant.isAutomixing
                    ? "Automix is on: it loads the top suggestion and mixes into it by itself. Click to stop."
                    : "Automix: loads the top suggestion on the other deck and mixes into it by itself, track after track.",
                press: { assistant.isAutomixing.toggle() }
            ) { held in
                Text("AUTO").font(.system(size: 11, weight: .heavy)).tracking(0.5)
                    .foregroundStyle(assistant.isAutomixing ? Color.black.opacity(0.85) : Ink.text)
                    .frame(width: 54, height: 32)
                    .background(LitShape(on: assistant.isAutomixing, held: held, tint: Ink.rgb(0x58D68D)))
            }
            .accessibilityAddTraits(assistant.isAutomixing ? .isSelected : [])
        }
    }


    private var mixButton: some View {
        let to = mixer.active?.to ?? mixer.pair?.to
        let tint = to?.ink.accent ?? .white
        return HStack(spacing: 0) {
            Button { mixer.toggle() } label: {
                ZStack(alignment: .leading) {
                    if let run = mixer.active, run.began {
                        GeometryReader { g in tint.opacity(0.55).frame(width: g.size.width * run.progress) }
                    }
                    Text(title(to)).font(.system(size: 12, weight: .semibold)).lineLimit(1).frame(maxWidth: .infinity)
                }
                .frame(height: 32).contentShape(.rect)
            }
            .hint(mixHint(to))
            .disabled(to == nil)
            Ink.hairline.frame(width: 1, height: 20)
            Menu {
                Picker("Transition", selection: $mixer.recipe) { ForEach(Recipe.allCases) { Text(name($0)).tag($0) } }.pickerStyle(.inline)
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).frame(width: 28, height: 32)
            }
            .menuStyle(.button).menuIndicator(.hidden).hint("Choose how to mix. Now \(mixer.recipe.rawValue): \(mixer.recipe.summary.lowercased()).").accessibilityLabel("Transition, \(mixer.recipe.rawValue)")
        }
        .buttonStyle(.plain)
        .background(tint.opacity(to == nil ? 0.06 : 0.22))
        .clipShape(.rect(cornerRadius: Space.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Space.control, style: .continuous).strokeBorder(tint.opacity(to == nil ? 0.1 : 0.5)))
        .opacity(to == nil ? 0.6 : 1)
        // The transition can be chosen ahead, before two decks are ready.
    }

    private func mixHint(_ to: Deck?) -> String {
        if mixer.active != nil { return "Stop the mix here and take over by hand" }
        let how = "\(mixer.recipe.rawValue): \(mixer.recipe.summary.lowercased())."
        guard let to else { return "Play one deck and load another, then this mixes. \(how)" }
        return "Mix into deck \(to.ink.letter), starting \(mixer.recipe == .cut ? "on the next bar" : "within 4 bars"). \(how)"
    }

    /// With what speaks against it, if anything.
    private func name(_ recipe: Recipe) -> String {
        guard let (from, to) = mixer.pair, let concern = mixer.concern(recipe, from: from, to: to) else { return recipe.rawValue }
        return "\(recipe.rawValue) (\(concern.rawValue))"
    }

    private func title(_ to: Deck?) -> String {
        guard let run = mixer.active else { return to.map { "Mix into \($0.ink.letter)" } ?? "Mix" }
        return run.began ? "Mixing into \(run.to.ink.letter)" : "In \(run.countdown) \(run.countdown == 1 ? "bar" : "bars")"
    }
}

struct SuggestionRow: View {
    let model: AppModel
    let next: NextTrack
    @State private var art: NSImage?
    @State private var hovering = false

    var body: some View {
        Button { model.load(next.track, on: model.freeDeck) } label: {
            HStack(spacing: 10) {
                ZStack {
                    Color.white.opacity(0.06)
                    if let art { Image(nsImage: art).resizable().aspectRatio(contentMode: .fill) }
                }
                .frame(width: 36, height: 36).clipShape(.rect(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(next.track.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                    Text(next.reasons.joined(separator: "  ·  ")).font(.system(size: 10.5)).foregroundStyle(Ink.dim).lineLimit(1)
                }
                Spacer(minLength: 4)
                ring
            }
            .padding(.horizontal, 8).frame(height: 46)
            .background(Color.white.opacity(hovering ? 0.08 : 0), in: .rect(cornerRadius: 10, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .draggable(URL(fileURLWithPath: next.track.path, isDirectory: false))
        .hint("\(next.track.artist). \(next.reasons.joined(separator: ", ")). Click to load on deck \(model.freeDeck.ink.letter); drag or right-click for another deck.")
        .contextMenu { ForEach(model.decks, id: \.index) { deck in Button("Load on Deck \(deck.ink.letter)") { model.load(next.track, on: deck) } } }
        .accessibilityLabel("\(next.track.title) by \(next.track.artist). \(next.reasons.joined(separator: ", ")). Fit \(Int(next.score * 100)) percent")
        .task(id: next.track.path) { art = await Artwork.shared.image(for: next.track.path) }
    }

    private var ring: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.10), lineWidth: 3)
            Circle().trim(from: 0, to: CGFloat(next.score)).stroke(next.track.keyCode.map(KeyChip.color) ?? .white, style: .init(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
            Text("\(Int(next.score * 100))").font(.system(size: 9, weight: .bold, design: .rounded)).foregroundStyle(Ink.dim)
        }
        .frame(width: 26, height: 26)
    }
}
