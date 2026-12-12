import Foundation
import TsjoenCore

/// The set logs of the engine, read in the background and kept per file, so that views can ask
/// for them as often as they like without ever waiting for the disk.
@MainActor
final class SetLogs {
    /// What is known about one log file.
    struct Entry: Sendable {
        /// Modification dates of the log, of its edits and of the logs that go on with it; a change
        /// means the set is read again.
        var stamp: String
        /// `nil` for a log without music, and for one that goes on with the set of the log before it.
        var info: SetLogInfo?
    }

    private let folder: URL
    private var entries: [String: Entry] = [:]
    private var checkedAt: Date?
    private var loading: Task<Void, Never>?
    /// Newest first.
    private(set) var logs: [SetLogInfo] = []
    /// Called on the main actor whenever `logs` changed.
    var changed: () -> Void = {}

    /// Seconds between looks at the folder.
    static let interval: TimeInterval = 10

    init(folder: URL) { self.folder = folder }

    /// Looks at the folder again soon, unless it was looked at a moment ago. Never waits.
    func refreshIfStale() {
        if let checkedAt, Date.now.timeIntervalSince(checkedAt) < Self.interval { return }
        refresh()
    }

    /// Looks at the folder again now, in the background.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        if let loading { return loading }
        checkedAt = .now
        let (folder, known) = (folder, entries)
        let task = Task {
            let found = await Task.detached(priority: .utility) { Self.scan(folder: folder, known: known) }.value
            self.apply(found)
            self.loading = nil
        }
        loading = task
        return task
    }

    /// Waits for a fresh look at the folder.
    func reload() async {
        await loading?.value
        await refresh().value
    }

    private func apply(_ found: [String: Entry]) {
        entries = found
        let new = found.values.compactMap(\.info).sorted { $0.startedMs > $1.startedMs }
        guard new != logs else { return }
        logs = new
        changed()
    }

    /// Reads the logs in `folder` whose files changed since `known`.
    nonisolated static func scan(folder: URL, known: [String: Entry]) -> [String: Entry] {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: folder.path) else { return [:] }
        var out: [String: Entry] = [:]
        // Newest first: whether a log goes on with the one before it is known by the time that one's turn comes.
        var later = ""
        let ordered = names.filter { $0.hasSuffix(".tsjlog") }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for name in ordered {
            let log = folder.appending(path: name)
            let set = log.deletingPathExtension().appendingPathExtension("tsjset")
            let stamp = [log, set.appending(path: "edits.bin")]
                .map { url in
                    let attributes = try? files.attributesOfItem(atPath: url.path)
                    let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
                    return "\(date):\(size)"
                }
                .joined(separator: "|") + later
            if let entry = known[log.path], entry.stamp == stamp {
                out[log.path] = entry
            } else {
                out[log.path] = Entry(stamp: stamp, info: setLog(path: log.path))
            }
            // Only the start of the file is read for this.
            later = setLogContinues(path: log.path) ? "|" + stamp : ""
        }
        return out
    }
}
