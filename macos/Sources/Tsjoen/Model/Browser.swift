import Foundation
import TsjoenCore

/// The library list: search, order and crates.
@MainActor @Observable
final class Browser {
    @ObservationIgnored var library: Library?
    private(set) var tracks: [Track] = []
    private(set) var crates: [Crate] = []
    private(set) var sets: [PlayedSet] = []
    private(set) var smartCrates: [SmartCrate] = []
    /// Tags of the whole library, most used first, for suggestions.
    private(set) var allTags: [TagCount] = []
    /// A track whose tags or comment are being edited.
    var editing: Editing?

    struct Editing: Identifiable {
        enum Field { case tags, comment }
        let track: Track
        let field: Field
        var id: String { "\(track.id) \(field)" }
    }
    private(set) var total = 0
    /// Rises with every change of `tracks`, so the table knows when to reload.
    private(set) var revision = 0
    var selection: Int64?
    /// Typing waits a moment, so a fast typist does not search for every letter.
    var query = "" { didSet { if query != oldValue { search(after: .milliseconds(120)) } } }
    var sort = SortKey.manual { didSet { if sort != oldValue { search() } } }
    var descending = false { didSet { if descending != oldValue { search() } } }
    /// What the list shows.
    enum Source: Equatable {
        case all
        case crate(Int64)
        case set(Int64)
        case smart(Int64)
    }
    private(set) var source = Source.all
    var crate: Int64? { if case .crate(let id) = source { id } else { nil } }
    /// Crates, sets and smart crates have an order of their own to go back to.
    var hasOwnOrder: Bool { source != .all }

    func show(_ next: Source) {
        guard next != source else { return }
        source = next
        if next != .all { (sort, descending) = (.manual, false) }
        search()
    }
    /// Only tracks that mix well with what is playing.
    var matching: (bpm: Double, keyCode: String)? { didSet { search() } }

    /// Most tracks that a search shows while typing. Without a search the list is whole.
    static let limit: UInt32 = 20_000
    /// Whether there are more tracks than the list shows.
    private(set) var isCut = false

    /// Tracks whose file changed, for the app to drop their waveform and decoded copy. It calls
    /// `library.clearStale` for the ones it dropped.
    @ObservationIgnored var onStale: (([Int64]) -> Void)?
    /// Tells the DJ, in words, that a change to the library did not go through.
    @ObservationIgnored var onProblem: ((String) -> Void)?

    /// Runs one change to the library; says so when it fails. True when it worked.
    @discardableResult
    private func attempt(_ what: String, _ change: () throws -> Void) -> Bool {
        do {
            try change()
            return true
        } catch {
            onProblem?("\(what) did not work. \(error.plain)")
            return false
        }
    }

    func reload() {
        guard let library else { return }
        total = Int((try? library.count()) ?? 0)
        crates = (try? library.crates()) ?? []
        reloadSets()
        recount(after: .zero)
        search()
    }

    @ObservationIgnored private var lastReload: ContinuousClock.Instant?

    /// `reload`, at most about once a second, for imports that report every batch.
    func reloadNowAndThen() {
        let now = ContinuousClock.now
        if let lastReload, lastReload.duration(to: now) < .seconds(1) { return }
        lastReload = now
        reload()
    }

    func reloadSets() {
        sets = (try? library?.sets()) ?? []
        if case .set = source { search() }
    }

    @ObservationIgnored private var searching: Task<Void, Never>?
    /// Whether `tracks` is the answer to the search as it stands.
    @ObservationIgnored private(set) var isCurrent = true
    @ObservationIgnored private var counting: Task<Void, Never>?
    @ObservationIgnored private var searchFailed = false

    /// Searches off the main thread. Only the latest search shows; older ones are dropped.
    private func search(after delay: Duration = .zero) {
        guard let library else { return }
        searching?.cancel()
        isCurrent = false
        let source = source
        let request = (text: searchText, sort: sort, descending: descending, crate: crate, query: query, limit: query.allSatisfy(\.isWhitespace) ? .max : Self.limit)
        searching = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<[Track], any Error> in Result {
                if case .set(let id) = source {
                    // The set in the order it was played, unless searched, filtered or sorted.
                    let played = try library.setTracks(id: id)
                    guard !request.text.allSatisfy(\.isWhitespace) || request.sort != .manual else { return played }
                    let found = try library.search(text: request.text, sort: request.sort, descending: request.descending, crateId: nil, limit: .max)
                    let inSet = Set(played.map(\.id))
                    if request.sort == .manual {
                        let hits = Set(found.map(\.id))
                        return played.filter { hits.contains($0.id) }
                    }
                    return found.filter { inSet.contains($0.id) }
                }
                return try library.search(text: request.text, sort: request.sort, descending: request.descending, crateId: request.crate, limit: request.limit)
            } }.value
            guard !Task.isCancelled else { return }
            let found: [Track]
            switch result {
            case .success(let tracks):
                found = tracks
                searchFailed = false
            case .failure(let error):
                found = []
                // Said once, not at every key.
                if !searchFailed { onProblem?("The library can’t be searched: \(error.plain)") }
                searchFailed = true
            }
            tracks = found
            isCut = found.count >= Int(request.limit)
            revision += 1
            isCurrent = true
        }
    }

    /// Runs a search that is still waiting, at once, and returns when `tracks` matches what is
    /// typed. For Return and the arrow keys, which must act on the list the text asks for.
    func searchNow() async {
        if isCurrent { return }
        search()
        await searching?.value
    }

    /// What goes to the library: the smart crate, what was typed and the "Mixes with" filter.
    /// Each part closes its own quotes, so a quote left open in one never swallows the next.
    private var searchText: String {
        var parts = [query]
        if case .smart(let id) = source, let smart = smartCrates.first(where: { $0.id == id }) { parts.insert(smart.query, at: 0) }
        if let m = matching {
            let keys = (1...12).flatMap { ["\($0)A", "\($0)B"] }.filter { keysMatch(a: $0, b: m.keyCode) }
            parts.append("bpm:\(m.bpm * 0.94)-\(m.bpm * 1.06) key:\(keys.joined(separator: ","))")
        }
        return parts.map(Self.closingQuotes).joined(separator: " ")
    }

    /// `text` with a quote added at the end when one was left open.
    nonisolated static func closingQuotes(_ text: String) -> String {
        text.filter { $0 == "\"" }.count % 2 == 1 ? text + "\"" : text
    }

    /// Counts the tracks in smart crates and gathers tags, off the main thread. Changes that
    /// come quickly after one another are counted once.
    private func recount(after delay: Duration = .milliseconds(150)) {
        guard let library else { return }
        counting?.cancel()
        counting = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let (smart, tags, stale) = await Task.detached(priority: .utility) {
                (try? library.smartCrates(), try? library.tags(), (try? library.stale()) ?? [])
            }.value
            guard !Task.isCancelled else { return }
            if let smart {
                // A smart crate shown before its rules were known, or whose tracks changed, is searched again.
                let shown: (SmartCrate) -> Bool = { if case .smart(let id) = self.source { $0.id == id } else { false } }
                let before = smartCrates.first(where: shown)
                smartCrates = smart
                if let now = smart.first(where: shown), before?.query != now.query || before?.count != now.count { search() }
            }
            if let tags { allTags = tags }
            if !stale.isEmpty { onStale?(stale) }
        }
    }

    /// How many tracks a search finds, counted off the main thread.
    nonisolated static func count(_ query: String, in library: Library?) async -> UInt32 {
        guard let library else { return 0 }
        return await Task.detached(priority: .userInitiated) { (try? library.countMatching(query: closingQuotes(query))) ?? 0 }.value
    }

    /// Updates one row in place, so the list does not jump while tracks are analysed.
    func refresh(_ track: Track) {
        if let i = tracks.firstIndex(where: { $0.id == track.id }) {
            tracks[i] = track
            revision += 1
        }
    }

    var selected: Track? { tracks.first { $0.id == selection } }

    func move(_ by: Int) {
        guard !tracks.isEmpty else { return }
        let now = tracks.firstIndex { $0.id == selection } ?? (by > 0 ? -1 : tracks.count)
        selection = tracks[min(max(now + by, 0), tracks.count - 1)].id
    }

    // MARK: What the DJ knows

    func rate(_ tracks: [Int64], _ stars: UInt8) {
        attempt("Rating") { try library?.setRating(tracks: tracks, rating: stars) }
        changed(tracks)
    }

    func color(_ tracks: [Int64], _ color: UInt8) {
        attempt("Colour") { try library?.setColor(tracks: tracks, color: color) }
        changed(tracks)
    }

    func setTags(_ track: Int64, _ tags: [String]) {
        attempt("Saving the tags") { try library?.setTags(track: track, tags: tags) }
        changed([track])
    }

    func setComment(_ track: Int64, _ text: String) {
        attempt("Saving the comment") { try library?.setComment(track: track, comment: text) }
        changed([track])
    }

    /// The DJ looked at the cues of a track whose file changed.
    func cuesChecked(_ tracks: [Int64]) {
        try? library?.cuesChecked(tracks: tracks)
        changed(tracks)
    }

    /// Points a missing track at the file where it is now. Returns what went wrong, in words.
    func relocate(_ track: Int64, to url: URL) -> String? {
        do {
            try library?.relocate(id: track, path: url.path)
        } catch {
            return error.plain
        }
        changed([track])
        // An unused entry for that same file is gone now.
        reload()
        return nil
    }

    /// Rows change in place; smart crates may now hold other tracks.
    private func changed(_ ids: [Int64]) {
        for id in ids { if let t = try? library?.track(id: id) { refresh(t) } }
        recount()
        if case .smart = source { search(after: .milliseconds(150)) }
    }

    // MARK: Smart crates

    func saveSmartCrate(_ id: Int64?, name: String, query: String) {
        guard let library else { return }
        // The list knows the crate at once; its count follows.
        if let id {
            guard attempt("Saving the smart crate", { try library.updateSmartCrate(id: id, name: name, query: query) }) else { return }
            if let i = smartCrates.firstIndex(where: { $0.id == id }) { (smartCrates[i].name, smartCrates[i].query) = (name, query) }
            reload()
        } else {
            var made: Int64?
            guard attempt("Making the smart crate", { made = try library.createSmartCrate(name: name, query: query) }), let new = made else { return }
            smartCrates.append(SmartCrate(id: new, name: name, query: query, count: 0))
            reload()
            show(.smart(new))
        }
    }

    func deleteSmartCrate(_ id: Int64) {
        guard attempt("Deleting the smart crate", { try library?.deleteSmartCrate(id: id) }) else { return }
        if source == .smart(id) { show(.all) }
        reload()
    }

    /// Makes a crate and shows it; returns its id.
    @discardableResult
    func createCrate(_ name: String) -> Int64? {
        var made: Int64?
        guard attempt("Making the crate", { made = try library?.createCrate(name: name) }), let id = made else { return nil }
        reload()
        show(.crate(id))
        return id
    }

    func deleteCrate(_ id: Int64) {
        guard attempt("Deleting the crate", { try library?.deleteCrate(id: id) }) else { return }
        if crate == id { show(.all) }
        reload()
    }

    func deleteSet(_ id: Int64) {
        guard attempt("Deleting the set", { try library?.deleteSet(id: id) }) else { return }
        if source == .set(id) { show(.all) }
        reloadSets()
    }

    func add(_ track: Int64, to crate: Int64) { add([track], to: crate) }

    func add(_ tracks: [Int64], to crate: Int64) {
        guard !tracks.isEmpty else { return }
        attempt("Adding to the crate") { try library?.addToCrate(id: crate, tracks: tracks) }
        reload()
    }

    func remove(_ track: Int64) {
        guard let crate else { return }
        attempt("Taking it out of the crate") { try library?.removeFromCrate(id: crate, track: track) }
        reload()
    }
}
