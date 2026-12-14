import SwiftUI
import TsjoenCore
import TsjoenDesign

/// A crate planned as a set: its tracks in order on a timeline, and how each change fits.
@MainActor @Observable
final class SetPlan {
    @ObservationIgnored private unowned let model: AppModel
    /// The crate being planned; `nil` when the planner is closed.
    private(set) var crate: Int64?
    private(set) var tracks: [Track] = []
    /// How each track follows the one before: one fewer than `tracks`.
    private(set) var links: [SetLink] = []
    @ObservationIgnored private var generation = 0
    /// Where the library is too short for both, the list instead of the planner for a while.
    var showsList = false

    init(model: AppModel) { self.model = model }

    var name: String { model.browser.crates.first { $0.id == crate }?.name ?? "" }

    func open(_ crate: Int64) {
        self.crate = crate
        showsList = false
        reload()
    }

    func close() {
        crate = nil
        showsList = false
        (tracks, links) = ([], [])
    }

    /// Reads the crate and judges its changes again, off the main thread. Only the latest counts.
    func reload() {
        guard let crate, let library = model.library else { return }
        generation += 1
        let mine = generation
        Task {
            let (found, judged) = await Task.detached(priority: .userInitiated) { () -> ([Track], [SetLink]) in
                let found = (try? library.search(text: "", sort: .manual, descending: false, crateId: crate, limit: .max)) ?? []
                return (found, (try? library.judgeSet(tracks: found.map(\.id))) ?? [])
            }.value
            guard mine == generation, self.crate == crate else { return }
            if !model.browser.crates.contains(where: { $0.id == crate }) { return close() }
            withAnimation(Motion.move) { (tracks, links) = (found, judged) }
        }
    }

    // MARK: The timeline

    /// Seconds the mix after track `i` takes: from the analysis, never more than a third of
    /// either track, and half a minute when it is not known.
    func mix(after i: Int) -> Double {
        guard links.indices.contains(i), tracks.indices.contains(i + 1) else { return 0 }
        let known = links[i].mixSeconds > 0 ? links[i].mixSeconds : 30
        return min(known, tracks[i].duration / 3, tracks[i + 1].duration / 3)
    }

    /// When each track starts, in seconds from the start of the set.
    var starts: [Double] {
        var at = 0.0
        return tracks.indices.map { i in
            defer { at += tracks[i].duration - mix(after: i) }
            return at
        }
    }

    /// The length of the whole set, in seconds.
    var length: Double {
        guard let last = tracks.indices.last else { return 0 }
        return starts[last] + tracks[last].duration
    }

    var problems: Int { links.count { $0.fit == .clash } }

    // MARK: Changes

    /// Moves a track to `index` in the order.
    func move(_ id: Int64, to index: Int) {
        guard let from = tracks.firstIndex(where: { $0.id == id }) else { return }
        var ids = tracks.map(\.id)
        ids.remove(at: from)
        ids.insert(id, at: min(max(index, 0), ids.count))
        guard ids != tracks.map(\.id) else { return }
        save(ids)
    }

    /// Puts tracks into the set at `index`. Tracks that are in it already move there.
    func insert(_ new: [Int64], at index: Int) {
        guard !new.isEmpty else { return }
        var ids = tracks.map(\.id).filter { !new.contains($0) }
        let before = tracks.prefix(min(max(index, 0), tracks.count)).filter { !new.contains($0.id) }.count
        ids.insert(contentsOf: new, at: before)
        save(ids)
    }

    func remove(_ id: Int64) {
        guard let crate else { return }
        do { try model.library?.removeFromCrate(id: crate, track: id) } catch {
            return model.tell("Taking the track out of the set did not work. \(error.plain)", "exclamationmark.triangle.fill", problem: true)
        }
        model.browser.reload()
        reload()
    }

    private func save(_ ids: [Int64]) {
        guard let crate else { return }
        // The blocks move at once; the judging follows.
        let known = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if ids.allSatisfy({ known[$0] != nil }) { withAnimation(Motion.move) { tracks = ids.compactMap { known[$0] } } }
        do { try model.library?.setCrateOrder(id: crate, tracks: ids) } catch {
            model.tell("The new order of the set could not be saved. \(error.plain)", "exclamationmark.triangle.fill", problem: true)
        }
        model.browser.reload()
        reload()
    }

    /// Ways to fill the gap after track `i`: single tracks that fit both sides, else one short
    /// route of two or three tracks.
    func fillers(after i: Int) async -> [[NextTrack]] {
        guard let library = model.library, tracks.indices.contains(i + 1) else { return [] }
        let (before, after) = (tracks[i].id, tracks[i + 1].id)
        let skip = tracks.map(\.id) + Array(model.assistant.unreadable)
        return await Task.detached(priority: .userInitiated) { () -> [[NextTrack]] in
            let one = (try? library.routeBridges(before: before, after: after, skip: skip, count: 6)) ?? []
            if !one.isEmpty { return one.map { [$0] } }
            for between in UInt32(2)...3 {
                if let route = try? library.planRoute(from: before, to: after, between: between, skip: skip) {
                    return [Array(route.steps.dropLast())]
                }
            }
            return []
        }.value
    }

    // MARK: Playing

    /// Automix plays the set in order: from the track after the one that plays, else from the start.
    func play() {
        guard !tracks.isEmpty else { return }
        let assistant = model.assistant
        let playing = model.decks.first(where: \.isPlaying)?.track
        let at = playing.flatMap { p in tracks.firstIndex { $0.id == p.id } }
        var rest = Array(tracks.indices.dropFirst(at.map { $0 + 1 } ?? 0))
        if playing == nil, let first = rest.first {
            model.load(tracks[first], on: model.freeDeck)
            rest.removeFirst()
        }
        let steps = rest.map { i in NextTrack(track: tracks[i], score: 1, reasons: links.indices.contains(i - 1) ? links[i - 1].reasons : []) }
        if let last = steps.last {
            let start = playing ?? tracks[max((rest.first ?? 1) - 1, 0)]
            withAnimation(Motion.move) { assistant.route = Route(target: last.track, steps: steps, between: steps.count - 1, start: start, set: name) }
        } else {
            assistant.stopRoute()
        }
        assistant.refresh()
        assistant.isAutomixing = true
        model.tell(steps.isEmpty ? "Automix plays the last track of “\(name)”." : "Automix plays “\(name)” in order.", "play.circle.fill")
    }
}
