import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

/// The library: adding music, playlists, demo tracks and analysis in the background.
extension AppModel {
    // MARK: Library

    /// Adds files and folders to the library; a file can go on a deck or into a crate at once.
    func add(_ urls: [URL], loadOn deck: Deck? = nil, toCrate crate: Int64? = nil) {
        let playlists = urls.filter { ["m3u", "m3u8"].contains($0.pathExtension.lowercased()) }
        playlists.forEach(importPlaylist)
        let urls = urls.filter { !playlists.contains($0) }
        guard let library, !urls.isEmpty else { return }
        // Rows dragged from the list are known already: no need to read them again.
        let known = Dictionary(browser.tracks.map { ($0.path, $0.id) }, uniquingKeysWith: { a, _ in a })
        if let crate, deck == nil, urls.allSatisfy({ known[$0.path] != nil }) {
            browser.add(urls.compactMap { known[$0.path] }, to: crate)
            return
        }
        if let deck, crate == nil, urls.count == 1, let id = known[urls[0].path], let track = try? library.track(id: id) {
            load(track, on: deck)
            return
        }
        let folders = urls.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        importing = (0, 0)
        let progress = ScanProgress { [weak self] done, total in self?.scanned(done, total) }
        let paths = urls.map(\.path)
        Task {
            let result = await Task.detached { Result { try library.importPaths(paths: paths, listener: progress) } }.value
            importing = nil
            browser.reload()
            switch result {
            case .success(let ids):
                if ids.isEmpty {
                    tell("There is no music in what you dropped. Drop audio files or folders.", "questionmark.folder.fill", problem: true)
                }
                if let deck, !folders, let id = ids.first, let track = try? library.track(id: id) { load(track, on: deck) }
                if let crate { browser.add(ids, to: crate) }
            case .failure(let error): tell(error.plain, "exclamationmark.triangle.fill", problem: true)
            }
            analyzeInBackground()
        }
    }

    private func scanned(_ done: Int, _ total: Int) {
        if importing != nil { importing = (done, total) }
        // The list follows about once a second; the end of the import reloads it once more.
        browser.reloadNowAndThen()
    }

    /// Follows drives and network shares that come and go while the app is open, so their tracks
    /// are missing only while they are away.
    func watchDrives() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, found) in [(NSWorkspace.didMountNotification, true), (NSWorkspace.didUnmountNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let volume = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                MainActor.assumeIsolated { self?.drive(at: volume.path, found: found) }
            }
        }
    }

    /// A drive was connected (`found`) or went away at `path`.
    func drive(at path: String, found: Bool) {
        guard let library else { return }
        Task {
            // A network drive may take long to answer.
            let changed = await Task.detached(priority: .utility) {
                (try? found ? library.foundUnder(folder: path) : library.lostUnder(folder: path)) ?? 0
            }.value
            guard changed > 0 else { return }
            browser.reload()
            assistant.refresh()
            if found { analyzeInBackground() }
        }
    }

    func rescan() {
        guard let library else { return }
        Task {
            // Tracks marked missing whose drive is back can be used in seconds; walking all the
            // folders for new files may take minutes on a network drive.
            let back = await Task.detached { (try? library.foundUnder(folder: "/")) ?? 0 }.value
            if back > 0 {
                browser.reload()
                assistant.refresh()
            }
            await Task.detached { try? library.rescan(listener: ScanProgress { _, _ in }) }.value
            browser.reload()
            analyzeInBackground()
        }
    }

    private func importPlaylist(_ url: URL) {
        guard let library else { return }
        let progress = ScanProgress { _, _ in }
        Task {
            let result = await Task.detached { Result { try library.importPlaylist(from: url.path, listener: progress) } }.value
            switch result {
            case .success(let crate):
                browser.reload()
                browser.show(.crate(crate.id))
                tell("Made the crate “\(crate.name)” with \(crate.count) \(crate.count == 1 ? "track" : "tracks")", "shippingbox.fill")
                analyzeInBackground()
            case .failure(let error): tell("“\(url.lastPathComponent)”: \(error.plain)", "exclamationmark.triangle.fill", problem: true)
            }
        }
    }

    /// Asks where to save and writes the tracks as a playlist.
    func exportPlaylist(_ tracks: [Track], name: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(name).m3u8"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try library?.exportPlaylist(tracks: tracks.map(\.id), to: url.path)
            tell("Saved “\(url.lastPathComponent)”", "square.and.arrow.up.fill")
        } catch { tell(error.plain, "exclamationmark.triangle.fill", problem: true) }
    }

    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .folder, .m3uPlaylist]
        panel.prompt = "Add"
        panel.message = "Choose folders or tracks. Tsjoen DJ only reads them and never changes your files."
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func addDemoTracks() {
        importing = (0, 0)
        let folder = places.demo
        Task {
            let made = await Task.detached { try? writeDemoTracks(folder: folder.path) }.value
            if made == nil { tell("The demo tracks could not be made.", "exclamationmark.triangle.fill", problem: true) }
            add([folder])
        }
    }

    func stopBackgroundAnalysis() {
        background.forEach { $0.cancel() }
        background = []
        backgroundGeneration += 1
    }

    /// Analyses waiting tracks at low priority: five at a time, or one while music plays or the
    /// music is on a network drive. Apple's part takes most of the time and gets through about
    /// twice as many when several run at once from a local disk.
    func analyzeInBackground() {
        guard background.isEmpty, library != nil else { return }
        backgroundGeneration += 1
        let generation = backgroundGeneration
        lanesRunning = 5
        background = (0..<lanesRunning).map { lane in
            Task {
                while !Task.isCancelled, await analyzeNext(lane: lane) {}
                // The set is done when its last lane is; a newer set is not touched.
                guard !Task.isCancelled, generation == backgroundGeneration else { return }
                lanesRunning -= 1
                guard lanesRunning == 0 else { return }
                background = []
                analyzing = 0
            }
        }
    }

    /// Returns false when nothing is left to do.
    private func analyzeNext(lane: Int) async -> Bool {
        guard let library else { return false }
        if !preferences.analyzes {
            if analyzing != 0 { analyzing = 0 }
            try? await Task.sleep(for: .seconds(2))
            return true
        }
        if gig.isOn || decksReading > 0 || (lane > 0 && allDecks.contains(where: \.isPlaying)) {
            try? await Task.sleep(for: .seconds(2))
            return true
        }
        // The grid of a loaded track must not change under the DJ's hands.
        let loaded = allDecks.compactMap { $0.track?.id }
        let skip = loaded + claimed
        // Off the main thread: this takes long in a large library, or when a drive does not answer.
        let (waiting, next, isLocal) = await Task.detached(priority: .utility) {
            let next = (try? library.unanalyzed(skip: skip, limit: 1))?.first
            return (Int((try? library.waiting()) ?? 0), next, lane == 0 || next.map { Self.isLocal($0.path) } ?? true)
        }.value
        guard !Task.isCancelled else { return false }
        if analyzing != waiting { analyzing = waiting }
        guard let track = next else {
            guard waiting > 0, !claimed.isEmpty || !loaded.isEmpty else { return false }
            try? await Task.sleep(for: .seconds(3))
            return true
        }
        // A network drive gives one file at a time its full speed; several at once crawl.
        if !isLocal {
            try? await Task.sleep(for: .seconds(30))
            return true
        }
        // Meanwhile another lane may have taken it, or the DJ.
        guard decksReading == 0, !gig.isOn, !claimed.contains(track.id), !allDecks.contains(where: { $0.track?.id == track.id }) else { return true }
        await analyze(track)
        return true
    }

    private nonisolated static func isLocal(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
    }

    /// Analyses one track and stores the result; a deck that has it loaded follows.
    private func analyze(_ track: Track, urgent: Bool = false) async {
        guard let library else { return }
        claimed.insert(track.id)
        defer { claimed.remove(track.id) }
        let pcm = places.working.appending(path: "analysis-\(UUID().uuidString.prefix(8)).pcm")
        defer { try? FileManager.default.removeItem(at: pcm) }
        var broken = true
        for await message in Worker.run(source: track.path, pcm: pcm, waveform: places.waveform(track.id), analyze: true, urgent: urgent) {
            if case .analysis(let analysis) = message {
                store(analysis, for: track.id)
                return
            }
            if case .failed(let reason) = message { broken = Worker.isBroken(reason) }
        }
        // A network drive that went to sleep or a full disk is not a broken file.
        if !Task.isCancelled, broken, await Self.isReadable(track.path) {
            try? library.markFailed(id: track.id)
            if let failed = try? library.track(id: track.id) { browser.refresh(failed) }
        } else {
            try? await Task.sleep(for: .seconds(20))
        }
    }

    /// Analyses tracks again, also those whose grid was edited by hand. A track on a deck is done
    /// at once, because the DJ asked for it; the others go first in line.
    func analyzeAgain(_ ids: [Int64]) {
        guard let library, !ids.isEmpty else { return }
        do {
            try library.analyzeAgain(tracks: ids)
        } catch {
            return tell("The tracks could not be analysed again. Check that the library is not on a full disk.", "exclamationmark.triangle.fill", problem: true)
        }
        let loaded = Set(allDecks.compactMap { $0.track?.id })
        for id in ids {
            // Really from the start: also what macOS heard in it before.
            try? FileManager.default.removeItem(at: places.hints(id))
            guard let track = try? library.track(id: id) else { continue }
            browser.refresh(track)
            if loaded.contains(id), !claimed.contains(id) { Task { await analyze(track, urgent: true) } }
        }
        analyzeInBackground()
    }
}
