import AppKit
import SwiftUI
import TsjoenC
import TsjoenDesign

@main
struct TsjoenApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    init() {
        // The theme is in place before the first view is built.
        Theme.current = UserDefaults.standard.string(forKey: "theme").flatMap(Theme.init(rawValue:)) ?? .dark
    }

    var body: some Scene {
        Window("Tsjoen DJ", id: "main") {
            ContentView(model: delegate.model)
                .hintLayer(delegate.model.hints)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 920)
        .commands { TsjoenCommands(model: delegate.model) }

        Window("Report a Problem", id: "report") { ReportView(model: delegate.model) }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()

        Window("About Tsjoen DJ", id: "about") { AboutView() }
            .windowResizability(.contentSize)
            .windowStyle(.hiddenTitleBar)
            .restorationBehavior(.disabled)
            .commandsRemoved()

        Settings { SettingsView(model: delegate.model) }
    }
}

struct TsjoenCommands: Commands {
    let model: AppModel
    @AppStorage("beatLight") private var beatLight = true
    @AppStorage("layout") private var layout = Layout.standard
    @AppStorage("theme") private var theme = Theme.dark
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(replacing: .appInfo) { Button("About Tsjoen DJ") { openWindow(id: "about") } }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") {
                model.settingsTab = .keyboard
                openSettings()
            }
            Divider()
            Button("Report a Problem…") { model.reportProblem() }.keyboardShortcut("r", modifiers: [.command, .shift])
        }
        // During Replay and Fix, Undo and Redo are those of the replay.
        CommandGroup(replacing: .undoRedo) {
            let edits = model.browser.edits
            if let replay = model.replay {
                Button(replay.undoLabel.map { "Undo \($0)" } ?? "Undo") { replay.undo() }.keyboardShortcut("z").disabled(replay.undoLabel == nil)
                Button(replay.redoLabel.map { "Redo \($0)" } ?? "Redo") { replay.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(replay.redoLabel == nil)
            } else {
                Button(edits.undoName.map { "Undo \($0)" } ?? "Undo") { edits.undo() }.keyboardShortcut("z")
                Button(edits.redoName.map { "Redo \($0)" } ?? "Redo") { edits.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
        }
        CommandGroup(replacing: .newItem) {
            Button("Add Music…") { model.chooseMusic() }.keyboardShortcut("o")
            Button("Add Demo Tracks") { model.addDemoTracks() }.disabled(model.importing != nil)
        }
        CommandGroup(after: .textEditing) {
            Button("Find in Library") {
                model.isPaletteOpen = false
                // On stage the library is hidden; bring it back first, then search.
                if layout == .performance {
                    layout = .standard
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { NotificationCenter.default.post(name: .focusSearch, object: nil) }
                } else {
                    NotificationCenter.default.post(name: .focusSearch, object: nil)
                }
            }
            .keyboardShortcut("f")
            .disabled(model.replay != nil)
            Button("Command Palette") { model.isPaletteOpen.toggle() }.keyboardShortcut("k")
        }
        CommandMenu("Decks") {
            ForEach(model.decks, id: \.index) { deck in
                Button("Load Selected Track on Deck \(deck.ink.letter)") { if let t = model.browser.selected { model.load(t, on: deck) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(deck.index + 1)")))
                    .disabled(model.browser.selected == nil)
            }
            Divider()
            ForEach(model.decks, id: \.index) { deck in
                Button("\(deck.pauses ? "Pause" : "Play") Deck \(deck.ink.letter)") { deck.togglePlay() }.disabled(!deck.isLoaded)
                Button("\(deck.isSynced ? "Stop Syncing" : "Sync") Deck \(deck.ink.letter)") { deck.pressSync() }.disabled(!deck.isLoaded)
            }
            Divider()
            Button(!model.isRecording ? "Start Recording" : "Stop Recording") { model.toggleRecording() }.keyboardShortcut("r")
            Toggle("Quantize", isOn: Binding(get: { model.quantize }, set: { model.quantize = $0 }))
        }
        CommandGroup(after: .toolbar) {
            Picker("Layout", selection: $layout) {
                ForEach(Array(Layout.allCases.enumerated()), id: \.element) { i, l in
                    Text(l.rawValue).tag(l).keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .option])
                }
            }
            Picker("Theme", selection: $theme) { ForEach(Theme.allCases) { Text($0.rawValue).tag($0) } }
            Toggle("Light Follows the Beat", isOn: $beatLight)
        }

    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var keys: Keys?

    func applicationDidFinishLaunching(_ notification: Notification) {
        precondition(tsj_snapshot_size() == MemoryLayout<TsjSnapshot>.size, "The app and its core do not belong together.")
        if !Harness.isActive { NSApp.setActivationPolicy(.regular) }
        NSApp.appearance = NSAppearance(named: .darkAqua)
        keys = Keys(model: model)
        model.start()
        // Keys play the decks from the first second, so the search field must not take them.
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            NSApp.windows.forEach { $0.makeFirstResponder(nil) }
        }
        Harness.runIfAsked(model)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        var keepsPlaying = false
        if model.allDecks.contains(where: \.isPlaying), !Harness.isActive, !model.relaunchAfterQuit {
            let alert = NSAlert()
            alert.messageText = "Keep the music playing?"
            // A replay is driven by the app, so it can't go on without it.
            let canKeep = model.replay == nil
            alert.informativeText = canKeep ? model.quitNote : "A set is being replayed. Quitting Tsjoen DJ stops it."
            if canKeep { alert.addButton(withTitle: "Quit and Keep Playing") }
            alert.addButton(withTitle: "Stop and Quit").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            let stop = canKeep ? 1 : 0
            if choice > stop || choice < 0 { return .terminateCancel }
            keepsPlaying = choice < stop
        }
        model.quit(keepsPlaying: keepsPlaying)
        if model.relaunchAfterQuit { Self.openAgainOnceQuit() }
        return .terminateNow
    }

    /// Opens the app again once this process has ended. Started only when quitting is certain.
    private static func openAgainOnceQuit() {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", !Harness.isActive else { return }
        let wait = Process()
        wait.executableURL = URL(fileURLWithPath: "/bin/sh")
        wait.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "relaunch",
                          String(ProcessInfo.processInfo.processIdentifier), bundle.path]
        try? wait.run()
    }
}
