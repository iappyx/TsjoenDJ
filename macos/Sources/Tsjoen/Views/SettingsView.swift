import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

enum SettingsTab: String, CaseIterable { case general, audio, mixing, controllers, library, keyboard }

struct SettingsView: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView(selection: $model.settingsTab) {
            Tab("General", systemImage: "gearshape", value: SettingsTab.general) { GeneralSettings(model: model, preferences: model.preferences) }
            Tab("Audio", systemImage: "hifispeaker", value: SettingsTab.audio) { AudioSettings(model: model) }
            Tab("Mixing", systemImage: "slider.vertical.3", value: SettingsTab.mixing) { MixingSettings(model: model, preferences: model.preferences) }
            Tab("Controllers", systemImage: "pianokeys", value: SettingsTab.controllers) { ControllerSettings(controllers: model.controllers) }
            Tab("Library", systemImage: "music.note.list", value: SettingsTab.library) { LibrarySettings(model: model, preferences: model.preferences) }
            Tab("Keyboard", systemImage: "keyboard", value: SettingsTab.keyboard) { KeyboardSettings() }
        }
        .frame(width: 560)
        .scenePadding(.minimum, edges: .bottom)
        .tint(DeckInk.decks[0].accent)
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
                Note("\(layout.help). Moonlight with Stems and Stem Lanes show the drums, bass and voice apart once a track is split into them (Settings › Mixing), and grey out a part you switch off. Midnight is pure black for a dark room; Daylight is easier to read in a bright one. Switch layouts with ⌘⌥1, ⌘⌥2 and ⌘⌥3.")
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
            } header: {
                Text("Decks")
            } footer: {
                Note("The tempo range is how far the speed faders reach. A small range is more precise, and it widens by itself when sync needs more. Quantize keeps cues, loops and jumps on the beat.")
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
