import SwiftUI
import TsjoenCore
import TsjoenDesign

/// Something the app can do, by name.
struct Action: Identifiable {
    let id: String
    let icon: String
    var keys: String?
    let run: @MainActor () -> Void
}

extension AppModel {
    var actions: [Action] {
        var list: [Action] = []
        for deck in decks {
            let n = deck.ink.letter
            let keys: [String?] = !hasKeys(deck) ? [nil, nil, nil] : deck.index % 2 == 0 ? ["W", "E", "R"] : ["O", "P", "U"]
            list += [
                Action(id: "\(deck.pauses ? "Pause" : "Play") Deck \(n)", icon: "playpause.fill", keys: keys[0]) { deck.togglePlay() },
                Action(id: "\(deck.isSynced ? "Stop Syncing" : "Sync") Deck \(n)", icon: "link", keys: keys[1]) { deck.toggleSync() },
                Action(id: "\(deck.isLooping ? "Exit Loop" : "Loop 4 Beats") on Deck \(n)", icon: "repeat", keys: keys[2]) { deck.toggleLoop() },
                Action(id: "Turn Keylock \(deck.keylock ? "Off" : "On") for Deck \(n)", icon: "lock.fill") { deck.keylock.toggle() },
                Action(id: "\(deck.pfl ? "Stop Cueing" : "Cue") Deck \(n) in Headphones", icon: "headphones") { deck.pfl.toggle() },
                Action(id: "Reset EQ and Filter on Deck \(n)", icon: "slider.vertical.3") {
                    (deck.low, deck.mid, deck.high, deck.filter) = (0, 0, 0, 0)
                },
                Action(id: "Jump Back 16 Beats on Deck \(n)", icon: "gobackward") { deck.jump(-16) },
                Action(id: "Jump Forward 16 Beats on Deck \(n)", icon: "goforward") { deck.jump(16) },
            ]
            // Only offered when they can work: the voice must be separated first.
            if deck.canSwitchStems {
                list += [
                    Action(id: "Turn the Voice \(deck.voice ? "Off" : "On") on Deck \(n)", icon: "music.mic", keys: !hasKeys(deck) ? nil : deck.index % 2 == 0 ? "D" : "J") { deck.toggleVoice() },
                    Action(id: "Turn the Music \(deck.music ? "Off" : "On") on Deck \(n)", icon: "pianokeys") { deck.toggleMusic() },
                ]
            }
        }
        for effect in effects.joined() {
            list.append(Action(id: "Turn \(effect.kind.name) \(effect.isOn ? "Off" : "On") in Effects \(effect.unit + 1)", icon: "sparkles") { effect.isOn.toggle() })
        }
        list.append(Action(id: showsFour ? "Show Two Decks" : "Show Four Decks", icon: "square.grid.2x2") { [self] in toggleFour() })
        for (i, pad) in sampler.pads.enumerated() {
            // A pad that plays while held needs a key held down; the palette only taps.
            if let pad, pad.mode != .hold {
                let name = pad.mode == .loop ? "Start or Stop the Sample Loop: \(pad.name)" : "Play Sample: \(pad.name)"
                list.append(Action(id: name, icon: "music.quarternote.3", keys: SamplerBar.keys.indices.contains(i) ? SamplerBar.keys[i] : nil) { [self] in
                    sampler.press(i, true)
                    sampler.press(i, false)
                })
            }
        }
        list.append(Action(id: "Turn Gig Mode \(gig.isOn ? "Off" : "On")", icon: "shield") { [self] in gig.isOn.toggle() })
        list.append(Action(id: "Panic: Take Over the Mix", icon: "lifepreserver") { [self] in gig.panic() })
        list.append(Action(id: assistant.isAutomixing ? "Stop Automix" : "Start Automix", icon: "infinity") { [self] in assistant.isAutomixing.toggle() })
        if mixer.active != nil {
            list.append(Action(id: "Stop the Mix", icon: "stop.circle") { [self] in if mixer.active != nil { mixer.toggle() } })
        } else if mixer.pair != nil {
            for recipe in Recipe.allCases {
                list.append(Action(id: "Mix: \(recipe.rawValue)", icon: "arrow.left.arrow.right") { [self] in
                    guard mixer.active == nil else { return }
                    mixer.recipe = recipe
                    mixer.toggle()
                })
            }
        }
        if let last = setLogs.first {
            list.append(Action(id: "Replay the Last Set", icon: "play.circle") { [self] in openReplay(last) })
        }
        list += [
            Action(id: !isRecording ? "Start Recording" : "Stop Recording", icon: "record.circle", keys: "⌘R") { [self] in toggleRecording() },
            Action(id: "Turn Quantize \(quantize ? "Off" : "On")", icon: "metronome") { [self] in quantize.toggle() },
        ]
        if canSplitCue {
            list.append(Action(id: "Turn Split Cue \(splitCue ? "Off" : "On")", icon: "headphones") { [self] in splitCue.toggle() })
        }
        list += [
            Action(id: "Centre Crossfader", icon: "arrow.left.and.right") { [self] in crossfader = 0.5 },
            Action(id: "Add Music", icon: "plus", keys: "⌘O") { [self] in chooseMusic() },
            Action(id: "Add Demo Tracks", icon: "sparkles") { [self] in if importing == nil { addDemoTracks() } },
            Action(id: "Show Recordings in Finder", icon: "folder") { [self] in showRecordings() },
            Action(id: "Report a Problem", icon: "exclamationmark.bubble", keys: "⇧⌘R") { [self] in reportProblem() },
            Action(id: "Open Settings", icon: "gearshape", keys: "⌘,") { [self] in openSettings?() },
            Action(id: "Show Keyboard Shortcuts", icon: "keyboard") { [self] in
                settingsTab = .keyboard
                openSettings?()
            },
        ]
        // Two grabs of the same length, or the same effect twice, still get rows of their own.
        var seen: [String: Int] = [:]
        return list.map { action in
            seen[action.id, default: 0] += 1
            guard let n = seen[action.id], n > 1 else { return action }
            return Action(id: "\(action.id) (\(n))", icon: action.icon, keys: action.keys, run: action.run)
        }
    }
}

struct CommandPalette: View {
    let model: AppModel
    @State private var text = ""
    @State private var index = 0
    /// Tracks for `text`, found off the main thread.
    @State private var tracks: [Track] = []
    /// The text `tracks` were found for.
    @State private var tracksFor = ""
    @FocusState private var focused: Bool

    private enum Entry: Identifiable {
        case action(Action)
        case track(Track)
        var id: String {
            switch self {
            case .action(let a): a.id
            case .track(let t): "track \(t.id)"
            }
        }
    }

    private var entries: [Entry] {
        let words = text.lowercased().split(separator: " ")
        let actions = model.actions.filter { a in words.allSatisfy { a.id.lowercased().contains($0) } }
        guard !words.isEmpty else { return actions.prefix(9).map(Entry.action) }
        return actions.prefix(5).map(Entry.action) + tracks.map(Entry.track)
    }

    var body: some View {
        let entries = entries
        ZStack(alignment: .top) {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { close() }
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.dim)
                    TextField("Find a track or action", text: $text)
                        .textFieldStyle(.plain).focused($focused)
                        // Tracks for the last letters may still be on their way: these wait for them.
                        .onSubmit {
                            Task {
                                await catchUp()
                                run(self.entries)
                            }
                        }
                        .onKeyPress(.downArrow) {
                            Task {
                                await catchUp()
                                index = min(index + 1, self.entries.count - 1)
                            }
                            return .handled
                        }
                        .onKeyPress(.upArrow) {
                            Task {
                                await catchUp()
                                index = max(index - 1, 0)
                            }
                            return .handled
                        }
                        .onExitCommand { close() }
                }
                .font(.system(size: 19))
                .padding(.horizontal, 20).frame(height: 58)
                Ink.hairline.frame(height: 1)
                VStack(spacing: 2) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { i, entry in
                        row(entry, selected: i == index)
                            .onTapGesture {
                                index = i
                                run(entries)
                            }
                    }
                    if entries.isEmpty { Text("Nothing found").foregroundStyle(Ink.dim).frame(height: 44) }
                }
                .padding(8)
            }
            .frame(width: 580)
            .panel(.rect(cornerRadius: 26, style: .continuous))
            .shadow(color: .black.opacity(0.5), radius: 40, y: 20)
            .padding(.top, 130)
        }
        .onAppear { focused = true }
        .onChange(of: text) { index = 0 }
        .task(id: text) { await findTracks() }
    }

    private func row(_ entry: Entry, selected: Bool) -> some View {
        HStack(spacing: 12) {
            switch entry {
            case .action(let a):
                Image(systemName: a.icon).frame(width: 22).foregroundStyle(Ink.dim)
                Text(a.id)
                Spacer()
                if let keys = a.keys { KeyHint(keys) }
            case .track(let t):
                Image(systemName: "music.note").frame(width: 22).foregroundStyle(Ink.dim)
                Text(t.title).lineLimit(1)
                Text(t.artist).foregroundStyle(Ink.dim).lineLimit(1)
                Spacer()
                if let bpm = t.bpm { Text(bpm.formatted(.number.precision(.fractionLength(0)))).monospacedDigit().foregroundStyle(Ink.dim) }
                if let key = t.keyCode { KeyChip(keyCode: key) }
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 12).frame(height: 38)
        .background(Color.white.opacity(selected ? 0.14 : 0), in: .rect(cornerRadius: 12, style: .continuous))
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func run(_ entries: [Entry]) {
        guard entries.indices.contains(index) else { return }
        close()
        switch entries[index] {
        case .action(let a): a.run()
        case .track(let t): model.load(t, on: model.freeDeck)
        }
    }

    private func close() { model.isPaletteOpen = false }

    /// Searches the library a moment after the last key, without holding up typing.
    private func findTracks() async {
        let wanted = text
        if !wanted.trimmingCharacters(in: .whitespaces).isEmpty {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
        }
        let found = await Self.find(wanted, in: model.library)
        if !Task.isCancelled, wanted == text { (tracks, tracksFor) = (found, wanted) }
    }

    /// Makes `tracks` match the text now, without the wait.
    private func catchUp() async {
        guard tracksFor != text else { return }
        let wanted = text
        let found = await Self.find(wanted, in: model.library)
        if wanted == text { (tracks, tracksFor) = (found, wanted) }
    }

    /// The first tracks for a text, found off the main thread.
    nonisolated static func find(_ text: String, in library: Library?) async -> [Track] {
        let text = Browser.closingQuotes(text)
        guard let library, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            (try? library.search(text: text, sort: .title, descending: false, crateId: nil, limit: 6)) ?? []
        }.value
    }
}
