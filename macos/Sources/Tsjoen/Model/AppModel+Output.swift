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

    // MARK: A mixer outside the app

    /// What a pair of outputs plays while a mixer outside the app mixes.
    enum OutsideRoute: Hashable {
        case off, deck(Int), extras, mix

        var title: String {
            switch self {
            case .off: "Nothing"
            case .deck(let i): "Deck \(DeckInk.decks[i].letter)"
            case .extras: "Stack, sampler and mic"
            case .mix: "The app's own mix"
            }
        }

        var code: String {
            switch self {
            case .off: "off"
            case .deck(let i): "d\(i)"
            case .extras: "x"
            case .mix: "m"
            }
        }

        init?(code: String) {
            switch code {
            case "off": self = .off
            case "x": self = .extras
            case "m": self = .mix
            default:
                guard code.hasPrefix("d"), let i = Int(code.dropFirst()), (0..<4).contains(i) else { return nil }
                self = .deck(i)
            }
        }
    }

    /// Pairs of outputs of the mix device, at most eight.
    var outputPairs: Int { min(Int(output?.channels ?? 2) / 2, 8) }

    /// A mixer outside needs a device with at least two pairs of outputs.
    var canMixOutside: Bool { outputPairs >= 2 }

    /// Deck A on 1–2, B on 3–4 and so on, then the stack, sampler and mic.
    var usualOutsideRoutes: [OutsideRoute] {
        let decks = (0..<(showsFour ? 4 : 2)).map { OutsideRoute.deck($0) }
        let all = decks + [.extras]
        return (0..<outputPairs).map { $0 < all.count ? all[$0] : .off }
    }

    /// `anyDevice` is for the scripted runs, which have no device with more outputs.
    func mixOutside(_ on: Bool, anyDevice: Bool = false) {
        mixesOutside = on && (canMixOutside || anyDevice)
        // They move the app's faders, which the mixer outside does not hear.
        if mixesOutside {
            assistant.isAutomixing = false
            mixer.cancel()
        }
        if mixesOutside, outsideRoutes.count != outputPairs { outsideRoutes = usualOutsideRoutes }
        sendOutputs()
        saveChoices()
    }

    func route(_ pair: Int, to route: OutsideRoute) {
        if outsideRoutes.count != outputPairs { outsideRoutes = usualOutsideRoutes }
        guard outsideRoutes.indices.contains(pair) else { return }
        outsideRoutes[pair] = route
        sendOutputs()
        saveChoices()
    }

    /// Tells the engine what the outputs play: everything as usual unless mixing outside.
    func sendOutputs() {
        // Until the device is known, or on a device of one pair, the app mixes as usual.
        guard mixesOutside, output == nil || canMixOutside else { return player?.setOutputs(routes: []) ?? () }
        player?.setOutputs(routes: outsideRoutes.map {
            switch $0 {
            case .off: .off
            case .deck(let i): .deck(deck: UInt8(i))
            case .extras: .extras
            case .mix: .mix
            }
        })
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
        UserDefaults.standard.set(
            [
                "output": outputUid ?? "", "phones": phonesUid ?? "", "buffer": "\(bufferFrames)",
                "outside": mixesOutside ? "1" : "0", "routes": outsideRoutes.map(\.code).joined(separator: ","),
            ], forKey: Self.choices)
    }

    /// Goes back to the devices of last time. A device that is not there is used once it appears.
    func restoreChoices() {
        guard !Harness.isActive, let saved = UserDefaults.standard.dictionary(forKey: Self.choices) as? [String: String] else { return }
        func uid(_ key: String) -> String? { saved[key].flatMap { $0.isEmpty ? nil : $0 } }
        let buffer = saved["buffer"].flatMap { UInt32($0) } ?? bufferFrames
        if uid("output") != outputUid || buffer != bufferFrames { useOutput(uid("output"), buffer: buffer) }
        if uid("phones") != phonesUid { usePhones(uid("phones")) }
        outsideRoutes = (saved["routes"] ?? "").split(separator: ",").compactMap { OutsideRoute(code: String($0)) }
        // Sent once the device is known and has the outputs for it.
        mixesOutside = saved["outside"] == "1"
        sendOutputs()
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
