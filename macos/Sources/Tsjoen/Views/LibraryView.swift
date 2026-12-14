import SwiftUI
import TsjoenCore
import TsjoenDesign

struct LibraryView: View {
    let model: AppModel
    @Bindable var browser: Browser
    @FocusState private var isSearching: Bool
    @State private var isNaming = false
    @State private var newName = ""
    @State private var isTargeted = false
    /// The crate a drag is over.
    @State private var dropCrate: Int64?
    /// A crate, smart crate or played set waiting for the DJ to confirm its deletion.
    @State private var deleting: Deleting?

    private struct Deleting {
        let title: String
        let detail: String
        let button: String
        let delete: () -> Void
    }
    @State private var smartEditor: SmartEditing?
    /// Height of the list side, to see whether the planner and the list fit together.
    @State private var height = 0.0

    /// A smart crate being made (`nil` crate) or changed.
    struct SmartEditing: Identifiable {
        let crate: SmartCrate?
        var id: Int64 { crate?.id ?? -1 }
    }

    init(model: AppModel) {
        self.model = model
        browser = model.browser
    }

    var body: some View {
        Card {
            HStack(spacing: 0) {
                sidebar.frame(width: 178)
                Ink.hairline.frame(width: 1)
                VStack(spacing: 0) {
                    header
                    if showsPlan {
                        SetPlanView(model: model, plan: model.setPlan, withList: bothFit)
                        if bothFit { Ink.hairline.frame(height: 1) }
                    }
                    if !showsPlan || bothFit {
                        if browser.total == 0 { welcome } else if browser.tracks.isEmpty { nothing } else {
                            TrackTable(model: model, browser: browser, revision: browser.revision, loaded: model.decks.map { $0.track?.id ?? 0 }, played: model.playedTonight)
                        }
                    }
                    footer
                }
                .onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0 }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: Space.corner, style: .continuous).strokeBorder(.white.opacity(0.6), lineWidth: 2).opacity(isTargeted ? 1 : 0)
        }
        .dropDestination(for: URL.self) { urls, _ in
            // Rows dragged from the list itself are in the library already.
            let known = Set(browser.tracks.map(\.path))
            let new = urls.filter { $0.isFileURL && !known.contains($0.path) }
            model.add(new)
            return !new.isEmpty
        } isTargeted: { isTargeted = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .focusSearch)) { _ in isSearching = true }
        .confirmationDialog(deleting?.title ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { d in
            Button(d.button, role: .destructive) { d.delete() }
            Button("Cancel", role: .cancel) {}
        } message: { d in Text(d.detail) }
        .sheet(item: $smartEditor) { e in SmartCrateEditor(browser: browser, crate: e.crate) { smartEditor = nil }.systemHints() }
        .sheet(item: $browser.editing) { e in TrackNotesEditor(browser: browser, editing: e).systemHints() }
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                item("All Tracks", "music.note.list", browser.total, selected: browser.source == .all, hint: "Every track in your library. Drop music files or folders on the list to add them.") { browser.show(.all) }
                HStack {
                    Text("Crates").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                    Spacer()
                    Button { isNaming = true } label: { Image(systemName: "plus").font(.system(size: 11, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(Ink.dim).hint("New crate: a list of tracks you pick yourself, such as the tracks for one set")
                        .accessibilityLabel("New crate")
                        .popover(isPresented: $isNaming, arrowEdge: .trailing) {
                            TextField("Crate name", text: $newName)
                                .textFieldStyle(.roundedBorder).frame(width: 190).padding(12)
                                .help("Type a name for the crate and press Return")
                                .onSubmit {
                                    if !newName.trimmingCharacters(in: .whitespaces).isEmpty { browser.createCrate(newName) }
                                    newName = ""
                                    isNaming = false
                                }
                        }
                }
                .padding(EdgeInsets(top: 12, leading: 10, bottom: 2, trailing: 8))
                ForEach(browser.crates, id: \.id) { c in
                    item(c.name, "shippingbox", Int(c.count), selected: browser.crate == c.id, targeted: dropCrate == c.id, hint: "Your crate. Drag tracks here to add them; right-click to plan it as a set, export or delete it.") { browser.show(.crate(c.id)) }
                        .dropDestination(for: URL.self) { urls, _ in
                            let files = urls.filter(\.isFileURL)
                            model.add(files, toCrate: c.id)
                            return !files.isEmpty
                        } isTargeted: { dropCrate = $0 ? c.id : (dropCrate == c.id ? nil : dropCrate) }
                        .contextMenu {
                            Button("Plan the Set") { model.setPlan.open(c.id) }
                            Button("Export as Playlist…") { if let t = try? model.library?.search(text: "", sort: .manual, descending: false, crateId: c.id, limit: .max) { model.exportPlaylist(t, name: c.name) } }
                            Divider()
                            Button("Delete Crate…", role: .destructive) {
                                deleting = Deleting(title: "Delete the crate “\(c.name)”?", detail: "It holds \(tracks(c.count)). Only the crate and its order go; nothing leaves the library.", button: "Delete Crate") { browser.deleteCrate(c.id) }
                            }
                        }
                }
                if browser.crates.isEmpty {
                    Text("Collect tracks for a set").font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.leading, 10)
                }
                HStack {
                    Text("Smart Crates").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                    Spacer()
                    Button { smartEditor = SmartEditing(crate: nil) } label: { Image(systemName: "plus").font(.system(size: 11, weight: .bold)) }
                        .buttonStyle(.plain).foregroundStyle(Ink.dim).hint("New smart crate: tracks that match rules, such as 5 stars and 120–126 BPM. It fills itself.")
                        .accessibilityLabel("New smart crate")
                }
                .padding(EdgeInsets(top: 12, leading: 10, bottom: 2, trailing: 8))
                ForEach(browser.smartCrates, id: \.id) { c in
                    item(c.name, "wand.and.stars", Int(c.count), selected: browser.source == .smart(c.id), hint: "Tracks that match this crate's rules, always up to date. Right-click to edit the rules, export or delete.") { browser.show(.smart(c.id)) }
                        .contextMenu {
                            Button("Edit…") { smartEditor = SmartEditing(crate: c) }
                            Button("Export as Playlist…") { if let t = try? model.library?.search(text: Browser.closingQuotes(c.query), sort: .manual, descending: false, crateId: nil, limit: .max) { model.exportPlaylist(t, name: c.name) } }
                            Divider()
                            Button("Delete Smart Crate…", role: .destructive) {
                                deleting = Deleting(title: "Delete the smart crate “\(c.name)”?", detail: "Its rules go; the tracks stay in the library.", button: "Delete Smart Crate") { browser.deleteSmartCrate(c.id) }
                            }
                        }
                }
                if browser.smartCrates.isEmpty {
                    Text("Rules, such as 5 stars and 124 BPM").font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.leading, 10)
                }
                if !browser.sets.isEmpty {
                    Text("History").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                        .padding(EdgeInsets(top: 12, leading: 10, bottom: 2, trailing: 8))
                    ForEach(browser.sets.prefix(40), id: \.id) { s in
                        let name = Date(timeIntervalSince1970: TimeInterval(s.started)).formatted(.dateTime.day().month(.abbreviated).hour().minute())
                        item(name, "clock.arrow.circlepath", Int(s.count), selected: browser.source == .set(s.id), hint: model.log(forSet: s.id) == nil
                            ? "A set you played, its tracks in order. Right-click to copy the tracklist, export or delete it."
                            : "A set you played. Right-click to replay and fix it, copy the tracklist, export or delete it.") { browser.show(.set(s.id)) }
                            .contextMenu {
                                if let log = model.log(forSet: s.id) {
                                    Button("Replay and Fix") { model.openReplay(log) }
                                    Divider()
                                }
                                Button("Copy Tracklist") {
                                    do {
                                        let list = try model.library?.tracklist(id: s.id) ?? ""
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(list, forType: .string)
                                        model.tell("Tracklist copied", "doc.on.clipboard.fill")
                                    } catch {
                                        model.tell("The tracklist could not be copied. \(error.plain)", "exclamationmark.triangle.fill", problem: true)
                                    }
                                }
                                Button("Export as Playlist…") { if let t = try? model.library?.setTracks(id: s.id) { model.exportPlaylist(t, name: name.replacingOccurrences(of: ":", with: ".")) } }
                                Divider()
                                Button("Delete from History…", role: .destructive) {
                                    deleting = Deleting(title: "Delete the set of \(name) from History?", detail: "The list of the \(tracks(s.count)) played goes for good; nothing leaves the library.", button: "Delete") { browser.deleteSet(s.id) }
                                }
                            }
                    }
                }
            }
            .padding(8)
        }
        .scrollIndicators(.never)
    }

    /// The planner above the list needs room for a few rows below it.
    private var bothFit: Bool { height >= 48 + SetPlanView.height + 1 + 150 + 30 }
    private var showsPlan: Bool { model.setPlan.crate != nil && (bothFit || !model.setPlan.showsList) }

    private func tracks(_ n: some BinaryInteger) -> String { n == 1 ? "1 track" : "\(Int(n)) tracks" }

    private func item(_ title: String, _ icon: String, _ count: Int, selected: Bool, targeted: Bool = false, hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 12)).frame(width: 16).foregroundStyle(selected ? Ink.text : Ink.dim)
                Text(title).lineLimit(1)
                Spacer(minLength: 4)
                Text(count.formatted()).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.faint)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 10).frame(height: 30)
            .background(Color.white.opacity(selected ? 0.10 : 0), in: .rect(cornerRadius: 9, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.white.opacity(0.6), lineWidth: 1.5).opacity(targeted ? 1 : 0) }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .hint(hint)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.dim)
                TextField("Search, or try bpm:120-126 key:8A", text: $browser.query)
                    .textFieldStyle(.plain).focused($isSearching)
                    .hint("Type words, or filters like bpm:120-126, key:8A,9A or rating:4-5. Arrows pick a track, Return loads it.")
                    // The list may still be on its way for the last letters typed: these wait for it.
                    .onKeyPress(.downArrow) { Task { await browser.searchNow(); browser.move(1) }; return .handled }
                    .onKeyPress(.upArrow) { Task { await browser.searchNow(); browser.move(-1) }; return .handled }
                    .onSubmit {
                        Task {
                            await browser.searchNow()
                            if let t = browser.selected ?? browser.tracks.first { model.load(t, on: model.freeDeck) }
                        }
                        // Give the keys back to the decks.
                        isSearching = false
                    }
                    .onExitCommand {
                        browser.query = ""
                        isSearching = false
                    }
                if browser.query.isEmpty { KeyHint("⌘F").hint("Press ⌘F to jump to the search field") } else {
                    Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(Ink.dim).accessibilityLabel("Clear search")
                        .hint("Clear the search. Escape in the field does the same.")
                }
            }
            .font(Type.body)
            .padding(.horizontal, 11).frame(maxWidth: 380).frame(height: 30)
            .background(Ink.well, in: .capsule)
            .overlay(Capsule().strokeBorder(Color.white.opacity(isSearching ? 0.35 : 0.08)))
            matchButton
            Spacer()
            if model.setPlan.crate != nil, !showsPlan {
                Button { model.setPlan.showsList = false } label: { Label("Show the Plan", systemImage: "chart.xyaxis.line") }
                    .buttonStyle(PanelButtonStyle())
                    .hint("Back to the planner of “\(model.setPlan.name)”")
            } else if let crate = browser.crate, model.setPlan.crate != crate {
                Button { model.setPlan.open(crate) } label: { Label("Plan the Set", systemImage: "chart.xyaxis.line") }
                    .buttonStyle(PanelButtonStyle())
                    .hint("See this crate as a set on a timeline: how long it is, how energy and tempo run, and which changes clash")
            }
            if case .set(let id) = browser.source, let log = model.log(forSet: id) {
                Button { model.openReplay(log) } label: { Label("Replay and Fix", systemImage: "play.circle") }
                    .buttonStyle(PanelButtonStyle(tint: DeckInk.decks[0].accent))
                    .hint("Play this set again on the decks, see everything you did, and fix what went wrong")
            }
            Button { model.chooseMusic() } label: { Label("Add Music", systemImage: "plus") }
                .buttonStyle(PanelButtonStyle())
                .hint("Add folders, tracks or playlists to the library. Your files are only read, never changed.")
        }
        .padding(.horizontal, 12).frame(height: 48)
    }

    /// Narrows the list to tracks in a matching key and tempo.
    @ViewBuilder private var matchButton: some View {
        if let deck = model.decks.first(where: { $0.isPlaying && $0.isLeader }) ?? model.decks.first(where: \.isPlaying),
            let key = deck.heardKey, deck.bpm > 0
        {
            let on = browser.matching != nil
            Button {
                browser.matching = on ? nil : (deck.bpm, key)
            } label: {
                Label("Mixes with \(deck.ink.letter)", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(on ? Color.black.opacity(0.85) : deck.ink.accent)
                    .padding(.horizontal, 11).frame(height: 30)
                    .background(deck.ink.accent.opacity(on ? 1 : 0.14), in: .capsule)
            }
            .buttonStyle(.plain)
            .hint(on
                ? "Showing only tracks that mix with deck \(deck.ink.letter). Click to show every track again."
                : "Show only tracks that mix with deck \(deck.ink.letter): keys next to \(key) on the key wheel, within 6 % of \(Int(deck.bpm)) BPM.")
            .accessibilityAddTraits(on ? .isSelected : [])
            // The filter follows the deck it names: another deck taking over, or a new tempo or key, filters again.
            .onChange(of: "\(deck.ink.letter) \((deck.bpm * 10).rounded()) \(key)") {
                if on { browser.matching = (deck.bpm, key) }
            }
        } else if browser.matching != nil {
            Button("Show all") { browser.matching = nil }.buttonStyle(.plain).foregroundStyle(Ink.dim)
                .hint("Turn off the “Mixes with” filter and show every track again")
        }
    }

    /// The list stops at `Browser.limit` while searching; the whole library is counted separately.
    private var countText: String {
        let shown = browser.tracks.count
        let whole = browser.source == .all && browser.query.isEmpty && browser.matching == nil
        let count = whole ? max(browser.total, shown) : shown
        if browser.isCut { return "More than \(shown.formatted()) tracks" }
        return "\(count.formatted()) \(count == 1 ? "track" : "tracks")"
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let track = model.preview.track {
                PreviewBar(preview: model.preview, track: track)
            } else {
                keyHint("↩", "load on free deck", "Return loads the selected track on a free deck: an empty one, or else one that is stopped")
                keyHint("⌘1", "deck A", "⌘1 loads the selected track on deck A")
                keyHint("⌘2", "deck B", "⌘2 loads the selected track on deck B")
            }
            Spacer()
            Text(countText).monospacedDigit()
                .hint(countText.hasPrefix("More") ? "The list stops here. Search or filter to find the rest." : nil)
        }
        .font(.system(size: 11)).foregroundStyle(Ink.faint)
        .padding(.horizontal, 14).frame(height: 30)
        .overlay(alignment: .top) { Ink.hairline.frame(height: 1) }
    }

    private func keyHint(_ key: String, _ text: String, _ hint: String) -> some View {
        HStack(spacing: 5) {
            KeyHint(key)
            Text(text)
        }
        .hint(hint)
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            Text("Bring your music").font(.system(size: 22, weight: .semibold))
            Text("Drop a folder here. Tsjoen DJ listens to every track and finds its beats, key and drops.\nEverything stays on this Mac, and your files are never changed.")
                .font(Type.body).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Choose a Folder") { model.chooseMusic() }.buttonStyle(PanelButtonStyle(tint: model.allDecks[0].ink.accent))
                    .hint(model.importing != nil ? "Music is being added; wait a moment." : "Pick folders or tracks to add. They are only read, never changed.")
                Button("Try Demo Tracks") { model.addDemoTracks() }.buttonStyle(PanelButtonStyle())
                    .hint(model.importing != nil ? "Music is being added; wait a moment." : "Make a few short practice tracks and add them, to try things out")
            }
            .disabled(model.importing != nil)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Why the list is empty, in words that fit the cause.
    private var nothingTitle: String {
        if !browser.query.isEmpty { return "No tracks found" }
        if browser.matching != nil { return "Nothing here mixes with what is playing" }
        switch browser.source {
        case .crate: return "This crate is empty"
        case .smart: return "No tracks match this smart crate"
        case .set: return "This set has no tracks"
        case .all: return "No tracks found"
        }
    }

    private var nothingHint: String {
        if !browser.query.isEmpty { return "Try fewer words, or search with bpm: and key:" }
        if browser.matching != nil { return "The button next to the search field shows every track again." }
        switch browser.source {
        case .crate: return "Drag tracks onto the crate, or right-click a track to add it."
        case .smart: return "Right-click the smart crate and choose Edit… to change its rules."
        case .set, .all: return ""
        }
    }

    private var nothing: some View {
        VStack(spacing: 6) {
            Text(nothingTitle).font(.system(size: 16, weight: .semibold))
            Text(nothingHint).font(Type.body).foregroundStyle(Ink.dim)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension Notification.Name {
    static let focusSearch = Notification.Name("tsjoen.focusSearch")
}

/// The track being previewed, how far it is, and a way to stop it.
private struct PreviewBar: View {
    let preview: Preview
    let track: Track

    var body: some View {
        let length = max(track.duration, 1)
        HStack(spacing: 8) {
            Image(systemName: "headphones").foregroundStyle(Ink.text)
            Text(track.title).foregroundStyle(Ink.text).lineLimit(1).frame(maxWidth: 200, alignment: .leading)
            Slider(value: Binding(get: { preview.position / length }, set: { preview.seek(to: $0) }), in: 0...1)
                .controlSize(.mini).frame(width: 130)
                .accessibilityLabel("Where the preview is")
                .hint("Drag to hear another part of the track")
            Text("\(clockText(preview.position.wholeOrZero)) / \(clockText(track.duration.wholeOrZero))").monospacedDigit()
            Button { preview.stop() } label: { Image(systemName: "stop.fill") }
                .buttonStyle(.plain).foregroundStyle(Ink.text)
                .hint("Stop the preview").accessibilityLabel("Stop the preview")
        }
        .hint(preview.hasOwnHeadphones ? nil : "Without headphones of their own, the preview plays on the main output, and stops when a deck plays.")
    }
}
