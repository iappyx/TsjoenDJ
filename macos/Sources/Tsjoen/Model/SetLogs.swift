import Foundation
import TsjoenCore

/// The set logs of the engine, read in the background and kept per file, so that views can ask
/// for them as often as they like without ever waiting for the disk.
@MainActor
final class SetLogs {
    /// What is known about one log file.
    struct Entry: Sendable {
        /// Modification dates of the log and of its edits; a change means the file is read again.
        var stamp: String
        /// `nil` for a log without music.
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
        for name in names where name.hasSuffix(".tsjlog") {
            let log = folder.appending(path: name)
            let set = log.deletingPathExtension().appendingPathExtension("tsjset")
            let stamp = [log, set.appending(path: "edits.bin")]
                .map { url in
                    let attributes = try? files.attributesOfItem(atPath: url.path)
                    let date = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
                    return "\(date):\(size)"
                }
                .joined(separator: "|")
            if let entry = known[log.path], entry.stamp == stamp {
                out[log.path] = entry
            } else {
                out[log.path] = Entry(stamp: stamp, info: read(log, set))
            }
        }
        return out
    }

    /// Reads one log. The core reads whole folders, so this one gets a folder of its own, with
    /// links to the log and to its edits.
    private nonisolated static func read(_ log: URL, _ set: URL) -> SetLogInfo? {
        let files = FileManager.default
        let lone = files.temporaryDirectory.appending(path: "tsjoen-log-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: lone) }
        do {
            try files.createDirectory(at: lone, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: lone.appending(path: log.lastPathComponent), withDestinationURL: log)
            if files.fileExists(atPath: set.path) {
                try files.createSymbolicLink(at: lone.appending(path: set.lastPathComponent), withDestinationURL: set)
            }
        } catch {
            return nil
        }
        guard var info = TsjoenCore.setLogs(folder: lone.path).first else { return nil }
        info.path = log.path
        return info
    }
}
