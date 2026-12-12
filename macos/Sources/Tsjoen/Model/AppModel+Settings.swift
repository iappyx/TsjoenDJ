import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

// MARK: Settings

extension AppModel {
    static let buffers: [UInt32] = [64, 128, 256, 512, 1024]

    func bufferName(_ frames: UInt32) -> String {
        let rate = Double(output?.sampleRate ?? 48_000)
        return "\(frames) (\((Double(frames) / max(rate, 1) * 1000).formatted(.number.precision(.fractionLength(1)))) ms)"
    }

    /// Devices that can play the headphones next to the one that plays the mix.
    var phonesDevices: [DeviceInfo] { outputs.filter { $0.uid != outputUid && $0.name != output?.name } }

    /// Devices that can play; `devices` also holds microphones.
    var outputs: [DeviceInfo] { devices.filter { $0.channels > 0 } }

    func useTempoRange(_ range: Float) {
        preferences.tempoRange = range
        allDecks.forEach { $0.chosenRange = range }
    }

    func useRecipe(_ recipe: Recipe) {
        preferences.recipe = recipe
        mixer.recipe = recipe
    }

    var recordings: URL { preferences.recordings ?? places.recordings }

    /// The recordings folder, or Music › Tsjoen DJ Recordings when a chosen folder is on a disk
    /// that is not there tonight. `what` is named in the message, such as "this recording".
    func usableRecordings(for what: String) -> URL {
        let folder = recordings
        if (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil, FileManager.default.isWritableFile(atPath: folder.path) {
            return folder
        }
        if preferences.recordings != nil { tell("“\(folder.lastPathComponent)” can’t be used, so \(what) goes to Music › Tsjoen DJ Recordings.", "folder.badge.questionmark", problem: true) }
        try? FileManager.default.createDirectory(at: places.recordings, withIntermediateDirectories: true)
        return places.recordings
    }

    func chooseRecordings() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = recordings
        panel.prompt = "Choose"
        panel.message = "Choose a folder for your recordings."
        if panel.runModal() == .OK, let url = panel.url { preferences.recordings = url }
    }

    func showRecordings() { show(recordings) }
    func showReports() { show(places.reports) }

    /// Keeps the state of this moment and asks what went wrong.
    func reportProblem() {
        pendingReport = ProblemReport(self)
        openReport?()
    }

    func saveReport(note: String) {
        let report = pendingReport ?? ProblemReport(self)
        pendingReport = nil
        do {
            let folder = try report.save(note: note, model: self)
            tell("Problem report saved as “\(folder.lastPathComponent)”", "checkmark.circle.fill")
        } catch {
            tell("The problem report could not be saved. Check that the disk is not full.", "exclamationmark.triangle.fill", problem: true)
        }
    }
    func showBackups() { show(places.backups) }

    private func show(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    var folders: [String] { (try? library?.folders()) ?? [] }

    var lastBackup: Date? {
        let files = (try? FileManager.default.contentsOfDirectory(at: places.backups, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        // Only the daily backups, "library 2026-12-09.db"; copies made by hand or before a restore have other names.
        return files.filter { $0.lastPathComponent.wholeMatch(of: /library \d{4}-\d{2}-\d{2}\.db/) != nil }.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    private var inUse: Set<URL> { Set(allDecks.compactMap(\.pcm)).union(replayFiles.values).union(partJobs.values.map(\.pcm)) }

    func cacheUsed() async -> Int64 { await Task.detached { [working] in working.used() }.value }
    func emptyCache() async { await Task.detached { [working, inUse] in working.empty(keeping: inUse) }.value }
    func pruneCache() async {
        let limit = Int64(preferences.cacheSize) << 30
        await Task.detached { [working, inUse] in working.prune(keeping: inUse, limit: limit) }.value
    }
}
