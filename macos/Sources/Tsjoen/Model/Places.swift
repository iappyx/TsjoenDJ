import Foundation

/// Where Tsjoen DJ keeps its files.
struct Places: Sendable {
    let support: URL
    let cache: URL
    let recordings: URL

    /// `TSJOEN_HOME` moves everything into one folder, for tests and screenshots.
    init() {
        if let home = ProcessInfo.processInfo.environment["TSJOEN_HOME"] {
            let root = URL(fileURLWithPath: home, isDirectory: true)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            cache = root.appending(path: "Cache", directoryHint: .isDirectory)
            recordings = root.appending(path: "Recordings", directoryHint: .isDirectory)
        } else {
            support = URL.applicationSupportDirectory.appending(path: "Tsjoen DJ", directoryHint: .isDirectory)
            cache = URL.cachesDirectory.appending(path: "Tsjoen DJ", directoryHint: .isDirectory)
            recordings = URL.musicDirectory.appending(path: "Tsjoen DJ Recordings", directoryHint: .isDirectory)
        }
    }

    var library: URL { support.appending(path: "library.db") }
    var backups: URL { support.appending(path: "Backups", directoryHint: .isDirectory) }
    var samples: URL { support.appending(path: "Sampler", directoryHint: .isDirectory) }
    var engine: URL { support.appending(path: "engine", directoryHint: .isDirectory) }
    var waveforms: URL { support.appending(path: "waveforms", directoryHint: .isDirectory) }
    var demo: URL { support.appending(path: "Demo Tracks", directoryHint: .isDirectory) }
    /// Help ▸ Report a Problem keeps its reports here, on this Mac only.
    var reports: URL { support.appending(path: "Problem Reports", directoryHint: .isDirectory) }
    /// Decoded audio. Can be thrown away at any time.
    var working: URL { cache.appending(path: "working", directoryHint: .isDirectory) }

    /// Throws away everything that was made from tracks; it is made again when needed.
    func forgetTracks() {
        for folder in [waveforms, working] {
            for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func waveform(_ id: Int64) -> URL { waveforms.appending(path: "\(id).wave") }
    /// What macOS heard in a track, kept by the worker next to its waveform. Must match the worker.
    func hints(_ id: Int64) -> URL { waveforms.appending(path: "\(id).hints") }

    func prepare() throws {
        for folder in [support, engine, waveforms, working, samples] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    /// A program next to the app's own binary or, in a bundle, in `Helpers`.
    static func helper(_ name: String) -> URL {
        let bundled = Bundle.main.bundleURL.appending(path: "Contents/Helpers/\(name)")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        return Bundle.main.bundleURL.appending(path: name)
    }
}
