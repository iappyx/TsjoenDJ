import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

/// Where the sound goes, and recording it.
extension AppModel {
    // MARK: Output and recording

    /// Split cue needs one stereo device: with a headphones device or a device of four or more
    /// outputs, the engine uses those instead.
    var canSplitCue: Bool { phonesUid == nil && (output?.channels ?? 2) < 4 }

    /// Split cue as the engine plays it: on only while it can work, so a headphones device
    /// or a four-output device gets the normal stereo cue.
    var splitCueActive: Bool { splitCue && canSplitCue }

    func sendSplitCue() { player?.splitCue(on: splitCueActive) }

    func useOutput(_ uid: String?, buffer: UInt32? = nil) {
        // The device for the mix can't also be the separate headphones device.
        if let uid, uid == phonesUid { usePhones(nil) }
        outputUid = uid
        bufferFrames = buffer ?? bufferFrames
        player?.output(uid: outputUid, bufferFrames: bufferFrames)
        sendSplitCue()
        saveChoices()
    }

    func usePhones(_ uid: String?) {
        phonesUid = uid
        player?.phones(uid: uid)
        sendSplitCue()
        saveChoices()
    }

    private static let choices = "audioChoices"

    private func saveChoices() {
        guard !Harness.isActive else { return }
        UserDefaults.standard.set(["output": outputUid ?? "", "phones": phonesUid ?? "", "buffer": "\(bufferFrames)"], forKey: Self.choices)
    }

    /// Goes back to the devices of last time. A device that is not there is used once it appears.
    func restoreChoices() {
        guard !Harness.isActive, let saved = UserDefaults.standard.dictionary(forKey: Self.choices) as? [String: String] else { return }
        func uid(_ key: String) -> String? { saved[key].flatMap { $0.isEmpty ? nil : $0 } }
        let buffer = saved["buffer"].flatMap { UInt32($0) } ?? bufferFrames
        if uid("output") != outputUid || buffer != bufferFrames { useOutput(uid("output"), buffer: buffer) }
        if uid("phones") != phonesUid { usePhones(uid("phones")) }
    }

    /// "Set.wav" becomes "Set part 2.wav", "Set part 2.wav" becomes "Set part 3.wav", skipping names in use.
    static func nextPart(of url: URL) -> URL {
        var base = url.deletingPathExtension().lastPathComponent
        var part = 2
        if let range = base.range(of: #" part (\d+)$"#, options: .regularExpression), let n = Int(base[range].split(separator: " ").last ?? "") {
            base.removeSubrange(range)
            part = n + 1
        }
        let folder = url.deletingLastPathComponent()
        var next = folder.appending(path: "\(base) part \(part).wav")
        while FileManager.default.fileExists(atPath: next.path) {
            part += 1
            next = folder.appending(path: "\(base) part \(part).wav")
        }
        return next
    }

    func toggleRecording() {
        if isRecording || recordingURL != nil {
            player?.record(path: nil)
            let name = recordingURL.map { "“\($0.lastPathComponent)”" } ?? "the recording"
            let folder = recordingURL?.deletingLastPathComponent().lastPathComponent ?? recordings.lastPathComponent
            recordingURL = nil
            tell("Saved \(name) in \(folder)", "waveform.circle.fill")
        } else {
            let stamp = Date().formatted(.verbatim(
                "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                timeZone: .current, calendar: .current))
            let folder = usableRecordings(for: "this recording")
            let url = folder.appending(path: "Tsjoen DJ \(stamp).wav")
            player?.record(path: url.path)
            recordingURL = url
        }
    }
}
