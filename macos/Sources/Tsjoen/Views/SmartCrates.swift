import SwiftUI
import TsjoenCore
import TsjoenDesign

/// The eight colours a track can have, as named in searches.
enum TrackColor {
    static let names = ["Red", "Orange", "Yellow", "Green", "Teal", "Blue", "Purple", "Pink"]

    static func color(_ n: Int) -> NSColor? {
        (1...names.count).contains(n) ? NSColor(CueInk.colors[n - 1]) : nil
    }

    static func swatch(_ n: Int) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color(n)?.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}

/// One rule of a smart crate, as a person thinks of it.
struct CrateRule: Identifiable, Equatable {
    enum Field: String, CaseIterable, Identifiable {
        case bpm = "BPM", key = "Key", energy = "Energy", rating = "Rating", color = "Colour", tag = "Tag", genre = "Genre"
        case artist = "Artist", added = "Added", rested = "Not played for", never = "Never played", words = "Words"
        var id: String { rawValue }
        /// What a new rule of this kind starts with; pickers need a choice, text fields start empty.
        var start: String {
            switch self {
            case .rating: "4"
            case .color: TrackColor.names[0]
            default: ""
            }
        }
    }
    let id = UUID()
    /// Another field starts afresh, so "house" from Genre never becomes `color:house`.
    var field = Field.genre {
        didSet { if field != oldValue { (a, b) = (field.start, "") } }
    }
    var a = ""
    var b = ""

    /// The search words for this rule.
    var token: String? {
        let quoted = { (s: String) in s.contains(" ") ? "\"\(s)\"" : s }
        var (a, b) = (a.trimmingCharacters(in: .whitespaces), b.trimmingCharacters(in: .whitespaces))
        // A decimal comma, as many keyboards and the app itself write it.
        if field == .bpm || field == .energy { (a, b) = (a.replacingOccurrences(of: ",", with: "."), b.replacingOccurrences(of: ",", with: ".")) }
        switch field {
        case .bpm: return a.isEmpty && b.isEmpty ? nil : "bpm:\(a.isEmpty ? "0" : a)-\(b.isEmpty ? "999" : b)"
        case .key: return a.isEmpty ? nil : "key:\(a.replacingOccurrences(of: " ", with: ""))"
        case .energy: return Double(a).map { "energy:>\($0 - 0.5)" }
        case .rating: return Int(a).map { "rating:\($0)-5" }
        case .color: return a.isEmpty ? nil : "color:\(a.lowercased())"
        case .tag: return a.isEmpty ? nil : "tag:\(quoted(a))"
        case .genre: return a.isEmpty ? nil : "genre:\(quoted(a))"
        case .artist: return a.isEmpty ? nil : "artist:\(quoted(a))"
        case .added: return Int(a).map { "new:\($0)" }
        case .rested: return Int(a).map { "rested:\($0)" }
        case .never: return "played:no"
        case .words: return a.isEmpty ? nil : a
        }
    }

    /// Rules from a search made by `token`; anything else becomes words.
    static func parse(_ query: String) -> [CrateRule] {
        var out: [CrateRule] = []
        var words: [String] = []
        var tokens: [String] = []
        var word = ""
        var quoted = false
        // Tokens keep their quotes, so a part that is not a rule goes back exactly as typed.
        for c in query {
            if c == " " && !quoted {
                if !word.isEmpty { tokens.append(word) }
                word = ""
            } else {
                if c == "\"" { quoted.toggle() }
                word.append(c)
            }
        }
        if !word.isEmpty { tokens.append(word) }
        for t in tokens {
            let (k, v) = t.replacingOccurrences(of: "\"", with: "").split(separator: ":", maxSplits: 1).map(String.init).splitPair
            let before = out.count
            switch k.lowercased() {
            case "bpm":
                let p = v.split(separator: "-").map(String.init)
                out.append(CrateRule(field: .bpm, a: p.first == "0" ? "" : p.first ?? "", b: p.count > 1 && p[1] != "999" ? p[1] : ""))
            case "key": out.append(CrateRule(field: .key, a: v))
            case "energy": out.append(CrateRule(field: .energy, a: Double(v.dropFirst()).map { String(Int(($0 + 0.5).rounded())) } ?? v))
            case "rating": out.append(CrateRule(field: .rating, a: String(v.prefix { $0 != "-" })))
            case "color": out.append(CrateRule(field: .color, a: v.capitalized))
            case "tag": out.append(CrateRule(field: .tag, a: v))
            case "genre": out.append(CrateRule(field: .genre, a: v))
            case "artist": out.append(CrateRule(field: .artist, a: v))
            case "new": out.append(CrateRule(field: .added, a: v))
            case "rested": out.append(CrateRule(field: .rested, a: v))
            case "played" where v == "no": out.append(CrateRule(field: .never))
            default: words.append(t)
            }
            // Only a rule that writes the very same search stays a rule; `bpm:124` would become
            // `bpm:124-999` and change what the crate finds.
            if out.count > before, out.last?.token?.lowercased() != t.lowercased() {
                out.removeLast()
                words.append(t)
            }
        }
        if !words.isEmpty { out.append(CrateRule(field: .words, a: words.joined(separator: " "))) }
        return out
    }
}

private extension Array where Element == String {
    var splitPair: (String, String) { count == 2 ? (self[0], self[1]) : ("", first ?? "") }
}

/// Makes or changes a smart crate: a name and rules, with the number of tracks that match.
struct SmartCrateEditor: View {
    let browser: Browser
    let crate: SmartCrate?
    let done: () -> Void
    @State private var name = ""
    @State private var rules: [CrateRule] = [CrateRule()]
    @State private var count: UInt32 = 0

    private var query: String { rules.compactMap(\.token).joined(separator: " ") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(crate == nil ? "New Smart Crate" : "Edit Smart Crate").font(.title3.weight(.semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                .help("The name in the sidebar. Left empty, it is called Smart Crate.")
            Text("Tracks that match all of these:").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach($rules) { $rule in row($rule) }
                }
            }
            .frame(minHeight: 120, maxHeight: 260)
            HStack {
                Button { rules.append(CrateRule()) } label: { Label("Add a Rule", systemImage: "plus") }
                    .help("Add another rule. A track must match every rule to be in the crate.")
                Spacer()
                Text("\(count) \(count == 1 ? "track" : "tracks")").monospacedDigit().foregroundStyle(.secondary)
                    .help("How many tracks in your library match these rules right now")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { done() }.keyboardShortcut(.cancelAction).help("Close without saving")
                Button(crate == nil ? "Make Crate" : "Save") {
                    browser.saveSmartCrate(crate?.id, name: name.isEmpty ? "Smart Crate" : name, query: query)
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(query.isEmpty)
                .help(query.isEmpty ? "Fill in at least one rule first" : "Save the rules. The crate keeps itself up to date as your library changes.")
            }
        }
        .padding(22)
        .frame(width: 560)
        .onAppear {
            name = crate?.name ?? ""
            if let crate { rules = CrateRule.parse(crate.query) }
        }
        // Counted off the main thread, a moment after the last change.
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let found = await Browser.count(query, in: browser.library)
            if !Task.isCancelled { count = found }
        }
    }

    @ViewBuilder private func row(_ rule: Binding<CrateRule>) -> some View {
        HStack(spacing: 8) {
            Picker("Field", selection: rule.field) { ForEach(CrateRule.Field.allCases) { Text($0.rawValue).tag($0) } }
                .labelsHidden().frame(width: 150)
                .help("What this rule looks at")
            switch rule.wrappedValue.field {
            case .bpm:
                TextField("from", text: rule.a).frame(width: 70).help("Lowest tempo, in beats per minute. Empty means no lower limit.")
                Text("to")
                TextField("to", text: rule.b).frame(width: 70).help("Highest tempo, in beats per minute. Empty means no upper limit.")
            case .key: TextField("8A, 9A", text: rule.a).help("Keys as numbers 1–12 with A for minor or B for major, separated by commas")
            case .energy: Text("at least"); TextField("6", text: rule.a).frame(width: 60).help("Energy from 1 to 10: loud, busy and bright tracks score high"); Text("of 10")
            case .rating:
                Text("at least")
                Picker("Stars", selection: rule.a) { ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0)).tag(String($0)) } }.labelsHidden().frame(width: 120)
                    .help("Tracks you rated with at least this many stars")
            case .color:
                Picker("Colour", selection: rule.a) { ForEach(TrackColor.names, id: \.self) { Text($0).tag($0) } }.labelsHidden()
                    .help("Tracks you gave this colour. Right-click a track in the list to colour it.")
            case .tag:
                TextField("warm-up", text: rule.a).help("Tracks with this tag. Right-click a track and choose Tags… to tag it.")
                Menu("Tags") { ForEach(browser.allTags.prefix(30), id: \.tag) { t in Button("\(t.tag) (\(t.count))") { rule.wrappedValue.a = t.tag } } }
                    .fixedSize().disabled(browser.allTags.isEmpty)
                    .help(browser.allTags.isEmpty ? "No tags yet: right-click a track and choose Tags…" : "Pick one of the tags you use")
            case .genre: TextField("contains", text: rule.a).help("Tracks whose genre contains these letters")
            case .artist: TextField("contains", text: rule.a).help("Tracks whose artist contains these letters")
            case .added: Text("in the last"); TextField("30", text: rule.a).frame(width: 60).help("Tracks added to the library in the last this many days"); Text("days")
            case .rested: TextField("30", text: rule.a).frame(width: 60).help("Tracks not played for at least this many days, and tracks never played"); Text("days")
            case .never: Spacer()
            case .words: TextField("words or a search, like bpm:120-126", text: rule.a).help("Words to find in title, artist and more, or search filters such as bpm:120-126 or key:8A")
            }
            Spacer(minLength: 0)
            Button { rules.removeAll { $0.id == rule.wrappedValue.id } } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).disabled(rules.count == 1)
                .help(rules.count == 1 ? "A smart crate needs at least one rule" : "Remove this rule")
                .accessibilityLabel("Remove this rule")
        }
        .textFieldStyle(.roundedBorder)
    }
}

/// Tags or a comment of one track.
struct TrackNotesEditor: View {
    let browser: Browser
    let editing: Browser.Editing
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(editing.field == .tags ? "Tags of “\(editing.track.title)”" : "Comment on “\(editing.track.title)”").font(.headline).lineLimit(1)
            if editing.field == .tags {
                TextField("warm-up, vocal, peak time", text: $text).textFieldStyle(.roundedBorder)
                    .help("Your own labels for this track, separated by commas")
                Text("Separate tags with commas. Find them back with tag:warm-up, or in a smart crate.").font(.caption).foregroundStyle(.secondary)
                let used = Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
                let suggestions = browser.allTags.map(\.tag).filter { !used.contains($0) }.prefix(16)
                if !suggestions.isEmpty {
                    FlowTags(tags: Array(suggestions)) { t in text = text.trimmingCharacters(in: .whitespaces).isEmpty ? t : "\(text), \(t)" }
                }
            } else {
                TextEditor(text: $text).font(.body).frame(height: 120).scrollContentBackground(.hidden).padding(6)
                    .background(.background.secondary, in: .rect(cornerRadius: 8))
                    .help("A note for yourself. It shows when the pointer rests on the track in the list.")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { browser.editing = nil }.keyboardShortcut(.cancelAction).help("Close without saving")
                Button("Save") {
                    if editing.field == .tags {
                        browser.setTags(editing.track.id, text.split(separator: ",").map { String($0) })
                    } else {
                        browser.setComment(editing.track.id, text)
                    }
                    browser.editing = nil
                }
                .keyboardShortcut(.defaultAction)
                .help("Save and close")
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { text = editing.field == .tags ? editing.track.tags.joined(separator: ", ") : editing.track.comment }
    }
}

/// Tags to click, wrapped over lines.
private struct FlowTags: View {
    let tags: [String]
    let pick: (String) -> Void
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 90), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(tags, id: \.self) { t in
                Button("#\(t)") { pick(t) }.buttonStyle(.bordered).controlSize(.small).lineLimit(1).help("Add the tag “\(t)”")
            }
        }
    }
}
