import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

enum SettingsTab: String, CaseIterable { case general, audio, mixing, controllers, library, keyboard }

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { searchable { GeneralSettings(model: model, preferences: model.preferences) } }
            Tab("Audio", systemImage: "hifispeaker", value: SettingsTab.audio) { searchable { AudioSettings(model: model) } }
            Tab("Mixing", systemImage: "slider.vertical.3", value: SettingsTab.mixing) { searchable { MixingSettings(model: model, preferences: model.preferences) } }
            Tab("Controllers", systemImage: "pianokeys", value: SettingsTab.controllers) { searchable { ControllerSettings(controllers: model.controllers) } }
            Tab("Library", systemImage: "music.note.list", value: SettingsTab.library) { searchable { LibrarySettings(model: model, preferences: model.preferences) } }
            Tab("Keyboard", systemImage: "keyboard", value: SettingsTab.keyboard) { searchable { KeyboardSettings() } }
        }
        .frame(width: 560)
        .scenePadding(.minimum, edges: .bottom)
        .tint(DeckInk.decks[0].accent)
    }

    /// A page with the search field above it; while it holds text, the settings that match instead.
    private func searchable(@ViewBuilder _ page: () -> some View) -> some View {
        VStack(spacing: 0) {
            TextField("Search Settings", text: $model.settingsQuery)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 2)
                .accessibilityLabel("Search Settings")
            if model.settingsQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                page()
            } else {
                SettingsResults(model: model)
            }
        }
    }
}

/// One setting, the page it is on, and other words someone may type for it.
struct SettingsEntry: Identifiable, Equatable {
    let title: String
    let tab: SettingsTab
    let words: String
    var id: String { "\(tab) \(title)" }

    static let all: [SettingsEntry] = [
        .init(title: "Theme", tab: .general, words: "look appearance dark midnight daylight black bright"),
        .init(title: "Waveforms", tab: .general, words: "waveform colours colors spectrum white deck"),
        .init(title: "Waveform style", tab: .general, words: "look moonlight stems lanes bass below beat blocks body peaks neon lines"),
        .init(title: "Deck colours", tab: .general, words: "deck colors colour color"),
        .init(title: "Layout", tab: .general, words: "standard performance prep stack window"),
        .init(title: "Decks", tab: .general, words: "two four 2 4 window"),
        .init(title: "Show the effects", tab: .general, words: "effects fx window"),
        .init(title: "Show the sampler", tab: .general, words: "sampler pads samples window"),
        .init(title: "Show the microphone", tab: .general, words: "microphone mic talkover window"),
        .init(title: "Light follows the beat", tab: .general, words: "beat light flash pulse"),
        .init(title: "Save recordings in", tab: .general, words: "recordings record recording folder wav save"),
        .init(title: "Mix", tab: .audio, words: "output device speakers sound card interface audio"),
        .init(title: "Headphones", tab: .audio, words: "headphones cue phones pre-listen preview device"),
        .init(title: "Split cue", tab: .audio, words: "split cue one device left right ear headphones"),
        .init(title: "Buffer", tab: .audio, words: "buffer latency delay clicks gaps dropouts"),
        .init(title: "Send MIDI clock", tab: .audio, words: "midi clock sync drum machine groovebox sequencer tempo start stop"),
        .init(title: "Mix on a mixer outside the app", tab: .audio, words: "external mixer club outputs channels interface routing deck per output"),
        .init(title: "Engine load", tab: .audio, words: "engine load cpu performance"),
        .init(title: "Dropouts", tab: .audio, words: "dropouts clicks gaps glitches performance"),
        .init(title: "Tempo range", tab: .mixing, words: "tempo pitch fader range bpm"),
        .init(title: "Quantize", tab: .mixing, words: "quantize snap beat cues loops"),
        .init(title: "Lock playing decks", tab: .mixing, words: "lock playing deck load protect replace confirm"),
        .init(title: "Show the phrase meter", tab: .mixing, words: "phrase meter bars eight in step"),
        .init(title: "Sync lines up the phrases too", tab: .mixing, words: "phrase sync bars line up align"),
        .init(title: "Put cues at the sections of a track", tab: .mixing, words: "cues automatic auto sections hot cue intro drop break outro"),
        .init(title: "Mix button: start with", tab: .mixing, words: "mix button transition automix start"),
        .init(title: "One singer at a time", tab: .mixing, words: "singer voice vocals mix button"),
        .init(title: "Separate the voice of every track you load", tab: .mixing, words: "voice vocals music stems split separate"),
        .init(title: "Separate the drums and bass of every track you load", tab: .mixing, words: "drums bass stems split separate"),
        .init(title: "Drums and bass model", tab: .mixing, words: "model download remove drums bass stems"),
        .init(title: "Controller", tab: .controllers, words: "controller midi device hardware"),
        .init(title: "Set up a controller", tab: .controllers, words: "set up setup learn map mapping guide midi controller"),
        .init(title: "Jog wheel speed", tab: .controllers, words: "jog wheel scratch speed controller"),
        .init(title: "Turn the other way round", tab: .controllers, words: "reverse direction invert knob fader controller"),
        .init(title: "Music folders", tab: .library, words: "music folders add scan import"),
        .init(title: "Analyse new music in the background", tab: .library, words: "analyse analyze analysis bpm key background"),
        .init(title: "Room for prepared tracks", tab: .library, words: "room storage disk space cache prepared"),
        .init(title: "Storage in use", tab: .library, words: "storage disk space cache empty in use"),
        .init(title: "Backups", tab: .library, words: "backup backups restore last library"),
        .init(title: "Keyboard shortcuts", tab: .keyboard, words: "keyboard keys shortcuts hotkeys"),
    ]

    /// The settings with every word of `query` at the start of a word of their title or other words.
    static func matching(_ query: String) -> [SettingsEntry] {
        let wanted = words(query)
        guard !wanted.isEmpty else { return [] }
        return all.filter { entry in
            let have = words(entry.title + " " + entry.words)
            return wanted.allSatisfy { w in have.contains { $0.hasPrefix(w) } }
        }
    }

    private static func words(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

/// What a search in Settings found; a click opens its page.
private struct SettingsResults: View {
    @Bindable var model: AppModel

    var body: some View {
        let found = SettingsEntry.matching(model.settingsQuery)
        Form {
            if found.isEmpty {
                Text("No setting matches “\(model.settingsQuery)”.").foregroundStyle(.secondary)
            }
            ForEach(found) { entry in
                Button {
                    model.settingsQuery = ""
                    model.settingsTab = entry.tab
                } label: {
                    LabeledContent(entry.title) { Text(entry.tab.title).foregroundStyle(.secondary) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(entry.title), on the \(entry.tab.title) page")
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension SettingsTab {
    var title: String {
        switch self {
        case .general: "General"
        case .audio: "Audio"
        case .mixing: "Mixing"
        case .controllers: "Controllers"
        case .library: "Library"
        case .keyboard: "Keyboard"
        }
    }
}

/// A form that is as tall as what is in it, with small print under its sections.
private struct Page<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View { Form { content }.formStyle(.grouped).fixedSize(horizontal: false, vertical: true) }
}

struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct GeneralSettings: View {
    let model: AppModel
    @Bindable var preferences: Preferences
    @AppStorage("showsEffects") private var showsEffects = true
    @AppStorage("showsSampler") private var showsSampler = false
    @AppStorage("showsMic") private var showsMic = false
    @AppStorage("beatLight") private var beatLight = true
    @AppStorage("layout") private var layout = Layout.standard
    @AppStorage("theme") private var theme = Theme.dark
    @AppStorage("waveColors") private var waveColors = WaveColors.deck
    @AppStorage("waveLook") private var waveLook = WaveLook.moonlight

    var body: some View {
        Page {
            Section {
                Picker("Theme", selection: $theme) { ForEach(Theme.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
                Picker("Waveforms", selection: $waveColors) { ForEach(WaveColors.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Waveform style", selection: $waveLook) { ForEach(WaveLook.allCases) { Text($0.title).tag($0) } }
                    .onChange(of: waveLook) { _, look in DeckScene.look = look }
                LabeledContent("Deck colours") {
                    HStack(spacing: 8) { ForEach(0..<(model.showsFour ? 4 : 2), id: \.self) { DeckColorButton(index: $0) } }
                }
                Picker("Layout", selection: $layout) { ForEach(Layout.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented)
            } header: {
                Text("Look")
            } footer: {
                Note("\(layout.help). Moonlight with Stems and Stem Lanes show the drums, bass and voice apart once a track is split into them (Settings › Mixing), and grey out a part you switch off. Midnight is pure black for a dark room; Daylight is easier to read in a bright one. Switch layouts with ⌘⌥1 to ⌘⌥4.")
            }
            Section("Window") {
                Picker("Decks", selection: Binding(get: { model.showsFour }, set: { if $0 != model.showsFour { model.toggleFour() } })) {
                    Text("Two").tag(false)
                    Text("Four").tag(true)
                }
                .pickerStyle(.segmented)
                // Decks C and D can't be hidden while they play: the choice waits until they stop.
                .disabled(model.showsFour && model.allDecks.dropFirst(2).contains(where: \.isPlaying))
                .help(model.showsFour && model.allDecks.dropFirst(2).contains(where: \.isPlaying) ? "Decks C and D are playing. Stop them before hiding them." : "")
                // Performance always shows the effects and sampler; Prep makes room for the library.
                Toggle("Show the effects", isOn: Binding(get: { layout == .standard ? showsEffects : layout == .performance }, set: { showsEffects = $0 }))
                    .disabled(layout != .standard)
                Toggle("Show the sampler", isOn: Binding(get: { layout == .standard ? showsSampler : layout == .performance }, set: { showsSampler = $0 }))
                    .disabled(layout != .standard)
                    .help(layout == .standard ? "" : "The \(layout.rawValue) layout decides this; it is up to you in Standard.")
                Toggle("Show the microphone", isOn: $showsMic)
                Toggle("Light follows the beat", isOn: $beatLight)
            }
            Section {
                LabeledContent("Save in") {
                    HStack {
                        Text(model.recordings.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Change…") { model.chooseRecordings() }
                    }
                }
                HStack {
                    if preferences.recordings != nil { Button("Use the Music Folder") { preferences.recordings = nil } }
                    Spacer()
                    Button("Show in Finder") { model.showRecordings() }
                }
            } header: {
                Text("Recordings")
            } footer: {
                Note("Recordings are WAV files with everything the audience hears.")
            }
        }
    }
}

struct AudioSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Page {
            Section {
                Picker("Mix", selection: Binding(get: { model.outputUid }, set: { model.useOutput($0) })) {
                    Text("System default").tag(String?.none)
                    devices(model.outputs, chosen: model.outputUid)
                }
                Picker("Headphones", selection: Binding(get: { model.phonesUid }, set: { model.usePhones($0) })) {
                    Text("Same device as the mix").tag(String?.none)
                    devices(model.phonesDevices, chosen: model.phonesUid)
                }
                Toggle("Split cue", isOn: Binding(get: { model.splitCueActive }, set: { model.splitCue = $0 }))
                    .disabled(!model.canSplitCue)
                    .help(model.canSplitCue ? "" : model.phonesUid != nil ? "You have a headphones device, so split cue is not needed" : "This device has its own headphone outputs")
            } header: {
                Text("Devices")
            } footer: {
                Note("Split cue is for when you have one device: you hear the next track in the left ear and the mix in the right. The audience hears it too, so leave it off when speakers are connected.")
            }
            Section {
                Toggle("Mix on a mixer outside the app", isOn: Binding(get: { model.mixesOutside }, set: { model.mixOutside($0) }))
                    .disabled(!model.canMixOutside && !model.mixesOutside)
                if !model.canMixOutside && !model.mixesOutside {
                    Note("Your mix device has 2 outputs. A mixer outside the app needs 4 or more: a mixer or audio interface over USB.")
                }
                if model.mixesOutside {
                    let routes = model.outsideRoutes.count == model.outputPairs ? model.outsideRoutes : model.usualOutsideRoutes
                    ForEach(0..<model.outputPairs, id: \.self) { pair in
                        Picker("Outputs \(pair * 2 + 1)–\(pair * 2 + 2)", selection: Binding(get: { routes[pair] }, set: { model.route(pair, to: $0) })) {
                            ForEach(outsideChoices, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                }
            } header: {
                Text("Mixer")
            } footer: {
                Note("With a club mixer or an audio interface of several outputs, each deck can go to a channel of its own and the mixer does the mixing: its faders, EQ, filters, effects and headphones. The app then plays the decks, their parts, loops and cues; its own faders, EQ, crossfader, headphones, Mix button and Automix rest. A recording holds the app's own mix, not the mixer's. If the music has to move to a device of one pair of outputs, the app mixes again.")
            }
            Section {
                Toggle("Send MIDI clock", isOn: Bindable(model.preferences).sendsClock)
                if model.preferences.sendsClock {
                    Picker("To", selection: Bindable(model.preferences).clockOutput) {
                        Text("Every MIDI output").tag("")
                        ForEach(MIDIHub.shared?.outputNames() ?? [], id: \.self) { Text($0).tag($0) }
                    }
                    LabeledContent("Delay") {
                        Stepper("\(Int(model.preferences.clockDelay)) ms", value: Bindable(model.preferences).clockDelay, in: -50...200, step: 1)
                    }
                }
            } header: {
                Text("MIDI clock")
            } footer: {
                Note("Drum machines, grooveboxes and other software can follow the tempo of the decks: 24 pulses a beat. CLOCK in the top bar starts them on the next phrase of the leading deck (⇧-click: at once) and stops them. If the gear plays late or early, set the delay: more for gear that is behind the speakers.")
            }
            Section {
                Picker("Buffer", selection: Binding(get: { model.bufferFrames }, set: { model.useOutput(model.outputUid, buffer: $0) })) {
                    ForEach(AppModel.buffers, id: \.self) { Text(model.bufferName($0)).tag($0) }
                }
                LabeledContent("Engine load", value: "\(Int(model.load * 100)) %")
                LabeledContent("Dropouts", value: model.dropouts == 0 ? "None" : model.dropouts.formatted())
            } header: {
                Text("Performance")
            } footer: {
                Note("A smaller buffer reacts faster to your hands. Choose a larger one if you hear clicks or gaps. Changing it can interrupt the music for a moment.")
            }
        }
    }

    private var outsideChoices: [AppModel.OutsideRoute] {
        [.off] + (0..<(model.showsFour ? 4 : 2)).map { .deck($0) } + [.extras, .mix]
    }

    /// Keeps a device in the list while it is unplugged, so the choice stays visible.
    @ViewBuilder private func devices(_ list: [DeviceInfo], chosen: String?) -> some View {
        ForEach(list, id: \.uid) { Text($0.name).tag(Optional($0.uid)) }
        if let chosen, !list.contains(where: { $0.uid == chosen }) {
            Text(model.devices.first { $0.uid == chosen }?.name ?? "Not connected").tag(Optional(chosen))
        }
    }
}

struct MixingSettings: View {
    @Bindable var model: AppModel
    @Bindable var preferences: Preferences

    var body: some View {
        Page {
            Section {
                Picker("Tempo range", selection: Binding(get: { preferences.tempoRange }, set: { model.useTempoRange($0) })) {
                    ForEach(Deck.tempoRanges, id: \.self) { Text("±\(Int($0 * 100)) %").tag($0) }
                }
                Toggle("Quantize", isOn: $model.quantize)
                Toggle("Lock playing decks", isOn: $preferences.locksPlayingDecks)
            } header: {
                Text("Decks")
            } footer: {
                Note("The tempo range is how far the speed faders reach. A small range is more precise, and it widens by itself when sync needs more. Quantize keeps cues, loops and jumps on the beat. Loading a track on a playing deck asks first; with the lock on, a playing deck takes no other track.")
            }
            Section {
                Toggle("Show the phrase meter", isOn: $preferences.phraseMeter)
                Toggle("Sync lines up the phrases too", isOn: $preferences.syncsPhrases)
                Toggle("Put cues at the sections of a track", isOn: $preferences.placesCues)
            } header: {
                Text("Phrases")
            } footer: {
                Note("A phrase is eight bars, counted from the start of each part of a track. The meter next to the countdown shows the bar a deck is at, and turns green when it is at the same bar as the deck it follows. ⇧ with Sync lines the phrases up once; with this on, Sync always does. ⇧ with a cue, loop, jump, Play or a part waits for the next phrase. Cues at the sections fill the empty pads, dashed, for as long as the track is on the deck; right-click one to keep it.")
            }
            Section {
                Picker("Start with", selection: Binding(get: { preferences.recipe }, set: { model.useRecipe($0) })) {
                    ForEach(Recipe.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("One singer at a time", isOn: $preferences.oneSinger)
            } header: {
                Text("Mix Button")
            } footer: {
                Note("\(preferences.recipe.rawValue): \(preferences.recipe.summary). With one singer at a time, the new voice waits for the old one. Acapella Mix and Voice Echo always do this.")
            }
            Section {
                Toggle("Separate the voice of every track you load", isOn: $preferences.separatesVoices)
            } header: {
                Text("Voice and Music")
            } footer: {
                Note("Needed for the Voice and Music buttons, Acapella Mix and Voice Echo. It happens on this Mac. Turn it off to save battery. A change counts from the next track you load.")
            }
            Section {
                if model.drumsBass.isReady {
                    Toggle("Separate the drums and bass of every track you load", isOn: $preferences.separatesDrumsBass)
                    LabeledContent("Model") {
                        Button("Remove") { model.drumsBass.remove() }
                    }
                } else {
                    DrumsBassStatus(model: model.drumsBass)
                }
            } header: {
                Text("Drums and Bass")
            } footer: {
                Note("Needed for the Drums and Bass buttons. It uses \(DrumsBassModel.name) by \(DrumsBassModel.makers), free under the \(DrumsBassModel.license). The model is not part of Tsjoen DJ: it is downloaded once from the makers (\(DrumsBassModel.size)), checked, and kept on this Mac. Separating happens on this Mac’s graphics chip.")
            }
        }
    }
}

struct LibrarySettings: View {
    let model: AppModel
    @Bindable var preferences: Preferences
    @State private var folders: [String] = []
    @State private var used: Int64?
    @State private var backup: Date?
    @State private var restoring = false
    @State private var pendingRestore = false

    var body: some View {
        Page {
            Section {
                if folders.isEmpty { Text("No folders yet").foregroundStyle(.secondary) }
                // A long list would push the rest off the screen.
                ForEach(folders.prefix(6), id: \.self) { path in
                    LabeledContent {
                        Button("Show in Finder", systemImage: "arrow.right.circle.fill") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
                    } label: {
                        Text(path.replacingOccurrences(of: NSHomeDirectory(), with: "~")).lineLimit(1).truncationMode(.middle).help(path)
                    }
                }
                if folders.count > 6 { Text("And \(folders.count - 6) more").foregroundStyle(.secondary) }
                HStack {
                    Spacer()
                    Button("Add Music…") { model.chooseMusic() }
                }
            } header: {
                Text("Music Folders")
            } footer: {
                Note("Tsjoen DJ looks here for new music when it opens. It only reads your files and never changes them.")
            }
            Section {
                Toggle("Analyse new music in the background", isOn: $preferences.analyzes)
            } footer: {
                Note("Finds the beat, key and structure of your tracks. When this is off, a track is analysed when you load it.")
            }
            Section {
                Picker("Room for prepared tracks", selection: $preferences.cacheSize) {
                    ForEach(Preferences.cacheSizes, id: \.self) { Text("\($0) GB").tag($0) }
                }
                LabeledContent("In use") {
                    HStack {
                        Text(used.map { $0.formatted(.byteCount(style: .file)) } ?? "…").foregroundStyle(.secondary)
                        Button("Empty") {
                            Task {
                                await model.emptyCache()
                                await measure()
                            }
                        }
                    }
                }
            } header: {
                Text("Storage")
            } footer: {
                Note("Tracks you have played open faster because a prepared copy is kept. Emptying is always safe: tracks on the decks stay, and the rest is made again when you need it.")
            }
            Section {
                LabeledContent("Last backup") {
                    HStack {
                        Text(backup.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "None yet").foregroundStyle(.secondary)
                        Button("Show in Finder") { model.showBackups() }
                        Button("Restore Backup…") { restoring = true }
                    }
                }
                if pendingRestore {
                    LabeledContent("A backup will be used the next time Tsjoen DJ opens.") {
                        Button("Don’t Restore") {
                            do {
                                try cancelRestore(library: model.places.library.path)
                            } catch {
                                model.tell("The restore could not be called off. \(error.plain)", "exclamationmark.triangle.fill", problem: true)
                            }
                            pendingRestore = restorePending(library: model.places.library.path)
                        }
                    }
                }
            } header: {
                Text("Backups")
            } footer: {
                Note("A copy of your library, with cues, beatgrids and crates, is made on every day you use the app. Your music files are not in it.")
            }
        }
        .task { await measure() }
        .sheet(isPresented: $restoring, onDismiss: { pendingRestore = restorePending(library: model.places.library.path) }) {
            RestoreBackupSheet(model: model)
        }
        .onChange(of: model.importing == nil) { folders = model.folders }
        .onChange(of: preferences.cacheSize) {
            Task {
                await model.pruneCache()
                await measure()
            }
        }
    }

    private func measure() async {
        folders = model.folders
        backup = model.lastBackup
        pendingRestore = restorePending(library: model.places.library.path)
        used = await model.cacheUsed()
    }
}

struct KeyboardSettings: View {
    private static let decks: [(String, String, String)] = [
        ("Cue", "Q", "I"), ("Play or pause", "W", "O"), ("Sync", "E", "P"), ("Loop", "R", "U"),
        ("Nudge back and forward", "A  S", "K  L"), ("Voice on or off", "D", "J"), ("Hot cues", "1  2  3  4", "7  8  9  0"),
    ]
    private static let app: [(String, String)] = [
        ("Play the sampler", SamplerBar.keys.joined(separator: "  ")), ("Swap A and B for C and D (four decks)", "Tab"),
        ("Find a track or action", "⌘K"), ("Find in the library", "⌘F"), ("Load the selected track", "⌘1  ⌘2"),
        ("Record", "⌘R"), ("Add music", "⌘O"),
    ]

    var body: some View {
        Page {
            Section {
                Grid(alignment: .leading, verticalSpacing: 9) {
                    GridRow {
                        Color.clear.frame(height: 1).gridCellUnsizedAxes(.vertical)
                        ForEach(0..<2, id: \.self) { i in
                            Text("Deck \(DeckInk.decks[i].letter)").fontWeight(.semibold).foregroundStyle(DeckInk.decks[i].accent).frame(width: 120, alignment: .leading)
                        }
                    }
                    ForEach(Self.decks, id: \.0) { name, left, right in
                        GridRow {
                            Text(name)
                            Text(left).monospaced()
                            Text(right).monospaced()
                        }
                    }
                }
            } footer: {
                Note("The places of the keys count, so this works with every keyboard layout. The letters are those of a US keyboard.")
            }
            Section {
                ForEach(Self.app, id: \.0) { name, keys in LabeledContent(name) { Text(keys).monospaced() } }
            }
        }
    }
}

/// Picks a backup and puts it back at the next start. The library can't be swapped while it is
/// open, so the app quits and opens again; the library it had is kept in Backups.
struct RestoreBackupSheet: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var backups: [Backup] = []
    @State private var chosen: Backup.ID?
    @State private var confirming = false
    @State private var problem: String?

    struct Backup: Identifiable, Hashable {
        let url: URL
        let saved: Date
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restore a Backup").font(.title3.weight(.semibold))
            Text("Choose the copy of your library to go back to. Your music files stay as they are.")
                .font(.callout).foregroundStyle(.secondary)
            List(backups, selection: $chosen) { b in
                HStack {
                    Text(b.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(b.saved.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary).monospacedDigit()
                }
                .tag(b.id)
            }
            .frame(height: 220)
            .overlay { if backups.isEmpty { Text("There are no backups yet.").foregroundStyle(.secondary) } }
            if let problem { Text(problem).font(.callout).foregroundStyle(Ink.warning) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore…") { confirming = true }.keyboardShortcut(.defaultAction).disabled(chosen == nil)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear(perform: list)
        .alert(alertTitle, isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Quit and Restore", role: .destructive, action: restore)
        } message: {
            Text(alertMessage)
        }
    }

    private var picked: Backup? { backups.first { $0.id == chosen } }

    private var alertTitle: String {
        "Go back to the library of \(picked?.saved.formatted(date: .long, time: .shortened) ?? "this backup")?"
    }

    private var alertMessage: String {
        let music = model.decks.contains(where: \.isPlaying) ? " The music stops." : ""
        return "Tsjoen DJ quits and opens again with this backup.\(music) What you changed since then, such as ratings, cues and crates, is replaced. "
            + "Your current library is kept in Backups, with “before restore” in its name, so you can go back to it."
    }

    private func list() {
        let folder = model.places.backups
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        backups = files.filter { $0.pathExtension == "db" }.map { url in
            Backup(url: url, saved: (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast)
        }
        .sorted { $0.saved > $1.saved }
    }

    private func restore() {
        guard let picked else { return }
        do {
            try stageRestore(backup: picked.url.path, library: model.places.library.path)
        } catch {
            problem = "This backup can’t be used: \(error.plain) Choose another one."
            return
        }
        dismiss()
        // The DJ already agreed to stop the music in the confirmation.
        model.relaunchAfterQuit = true
        NSApp.terminate(nil)
    }
}
