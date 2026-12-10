import CryptoKit
import Foundation
import Observation

/// The model that separates drums and bass. It is not part of the app: it is downloaded from its
/// makers when somebody asks for it, and used only when it is exactly the file that was checked.
@MainActor @Observable
final class DrumsBassModel {
    enum State: Equatable {
        case missing
        /// Share of the download done, 0 to 1.
        case downloading(Double)
        case installing
        case ready
        case failed(String)
    }

    static let name = "Spleeter 4-stem model"
    static let makers = "Deezer Research"
    static let license = "MIT License"
    static let page = URL(string: "https://github.com/deezer/spleeter")
    static let source = URL(string: "https://github.com/deezer/spleeter/releases/download/v1.4.0/4stems.tar.gz")
    static let sha256 = "3adb4a50ad4eb18c7c4d65fcf4cf2367a07d48408a5eb7d03cd20067429dfaa8"
    static let bytes: Int64 = 146_308_147
    /// What the worker reads.
    nonisolated static let files = ["model.index", "model.data-00000-of-00001"]

    /// Where the model lives once it is installed.
    let folder: URL
    private(set) var state: State
    /// Called once the model is installed.
    @ObservationIgnored var installed: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var download: URLSessionDownloadTask?

    init(places: Places) {
        folder = places.support.appending(path: "Models/Spleeter 4 stems", directoryHint: .isDirectory)
        state = .missing
        if isInstalled { state = .ready }
    }

    var isReady: Bool { state == .ready }

    var isBusy: Bool {
        switch state {
        case .downloading, .installing: true
        default: false
        }
    }

    private var isInstalled: Bool {
        Self.files.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
    }

    /// Size of the download for people, such as "146 MB".
    static var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    func start() {
        guard !isBusy, !isReady, let source = Self.source else { return }
        state = .downloading(0)
        task = Task { await install(from: source) }
    }

    func cancel() {
        download?.cancel()
        task?.cancel()
    }

    /// Looks again whether the model is there, as after it was put in place by hand.
    func refresh() {
        guard !isBusy else { return }
        state = isInstalled ? .ready : .missing
        if isReady { installed() }
    }

    func remove() {
        guard !isBusy else { return }
        try? FileManager.default.removeItem(at: folder)
        state = .missing
    }

    private func install(from source: URL) async {
        let staging = folder.deletingLastPathComponent().appending(path: "Downloading", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let archive = staging.appending(path: "4stems.tar.gz")
            try await fetch(source, to: archive)
            state = .installing
            guard try await Self.fingerprint(of: archive) == Self.sha256 else {
                throw ModelError("The downloaded model is not the file Tsjoen DJ expects, so it was not used. Try again later.")
            }
            let unpacked = staging.appending(path: "model", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
            try await Self.unpack(archive, into: unpacked)
            try Self.notice.write(to: unpacked.appending(path: "LICENSE.txt"), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.moveItem(at: unpacked, to: folder)
            state = .ready
            installed()
        } catch is CancellationError {
            state = .missing
        } catch let error as URLError where error.code == .cancelled {
            state = .missing
        } catch let error as ModelError {
            state = .failed(error.message)
        } catch let error as URLError {
            state = .failed("The model could not be downloaded: \(error.localizedDescription) Check the internet connection and try again.")
        } catch {
            state = .failed("The model could not be installed: \(error.localizedDescription)")
        }
    }

    private func fetch(_ source: URL, to target: URL) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let task = session.downloadTask(with: source) { file, response, error in
                if let error { return done.resume(throwing: error) }
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    return done.resume(throwing: ModelError("The model is not available for download right now. Try again later."))
                }
                // The file is gone once this handler returns.
                done.resume(with: Result { try FileManager.default.moveItem(at: file, to: target) })
            }
            download = task
            task.resume()
            Task { [weak self] in
                while task.state == .running {
                    let share = task.progress.fractionCompleted
                    if case .downloading = self?.state { self?.state = .downloading(share) }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
    }

    private nonisolated static func fingerprint(of file: URL) async throws -> String {
        try await Task.detached(priority: .utility) {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hash = SHA256()
            while let piece = try handle.read(upToCount: 4 << 20), !piece.isEmpty { hash.update(data: piece) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }

    /// Takes only the weights out of the archive.
    private nonisolated static func unpack(_ archive: URL, into folder: URL) async throws {
        try await Task.detached(priority: .utility) {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-xzf", archive.path, "-C", folder.path] + files
            tar.standardOutput = FileHandle.nullDevice
            tar.standardError = FileHandle.nullDevice
            try tar.run()
            tar.waitUntilExit()
            let complete = files.allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }
            guard tar.terminationStatus == 0, complete else { throw ModelError("The downloaded model could not be unpacked. Try again.") }
        }.value
    }

    private static let notice = """
        \(name), by \(makers), downloaded from \(source?.absoluteString ?? "")
        Tsjoen DJ uses it to separate drums and bass. It is not part of Tsjoen DJ.

        MIT License

        Copyright (c) 2019-present, Deezer SA.

        Permission is hereby granted, free of charge, to any person obtaining a copy
        of this software and associated documentation files (the "Software"), to deal
        in the Software without restriction, including without limitation the rights
        to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
        copies of the Software, and to permit persons to whom the Software is
        furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all
        copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
        FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
        AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
        LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
        OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
        SOFTWARE.

        """
}

private struct ModelError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
