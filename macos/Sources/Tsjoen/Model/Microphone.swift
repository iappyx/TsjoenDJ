import AVFoundation
import Foundation
import Observation
import TsjoenCore

/// The microphone channel. Its settings are remembered; it always starts switched off.
@MainActor @Observable
final class Microphone {
    @ObservationIgnored var player: Player? { didSet { send() } }
    @ObservationIgnored private let store: UserDefaults?
    @ObservationIgnored private unowned let model: AppModel

    private(set) var isOn = false
    /// dB, -24 to 24.
    var gain: Float { didSet { changed() } }
    /// Knobs from -1 (cut) to 1 (boost), 0 is neutral.
    var low: Float { didSet { changed() } }
    var high: Float { didSet { changed() } }
    /// 0 to 1.
    var echo: Float { didSet { changed() } }
    var reverb: Float { didSet { changed() } }
    var talkover: Bool { didSet { changed() } }
    /// dB the music goes down while you speak, -24 to 0.
    var depth: Float { didSet { changed() } }
    /// Core Audio UID of the input, or `nil` for the system default.
    var input: String? {
        didSet {
            store?.set(input, forKey: "micInput")
            player?.micInput(uid: input)
        }
    }
    /// Level of the voice, linear, and how far the music is down now, in dB.
    /// Not observed: the meter reads the engine's snapshot by itself, and the bar must not redraw
    /// on every change of the level.
    @ObservationIgnored private(set) var level: Float = 0
    private(set) var ducking: Float = 0

    init(model: AppModel, store: UserDefaults?) {
        self.model = model
        self.store = store
        let number = { (key: String, normal: Float) in store?.object(forKey: key) as? Float ?? normal }
        gain = number("micGain", 0)
        low = number("micLow", 0)
        high = number("micHigh", 0)
        echo = number("micEcho", 0)
        reverb = number("micReverb", 0)
        depth = number("micDepth", -12)
        talkover = store?.object(forKey: "micTalkover") as? Bool ?? true
        input = store?.string(forKey: "micInput")
    }

    private func changed() {
        for (key, value) in [("micGain", gain), ("micLow", low), ("micHigh", high), ("micEcho", echo), ("micReverb", reverb), ("micDepth", depth)] {
            store?.set(value, forKey: key)
        }
        store?.set(talkover, forKey: "micTalkover")
        send()
    }

    private func send() {
        player?.micInput(uid: input)
        player?.mic(
            on: isOn, gainDb: gain, low: Deck.gain(low), high: Deck.gain(high), echo: echo, reverb: reverb, talkover: talkover,
            depthDb: depth)
    }

    /// Switches the microphone on, after asking macOS for permission the first time.
    func toggle() {
        if isOn {
            isOn = false
            send()
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            isOn = true
            send()
        case .notDetermined:
            Task {
                if await AVCaptureDevice.requestAccess(for: .audio) {
                    isOn = true
                    send()
                }
            }
        default:
            model.tell("Tsjoen DJ may not use the microphone. Allow it in System Settings › Privacy & Security › Microphone.", "mic.slash.fill", problem: true)
        }
    }

    func switchOff() {
        guard isOn else { return }
        isOn = false
        send()
    }

    /// The engine found no microphone, or could not open it.
    func couldNotOpen() {
        isOn = false
        send()
    }

    /// From the engine, every frame.
    func update(level: Double, ducking: Double) {
        let l = Float(level), d = Float(ducking)
        if l.isFinite { self.level = l }
        if abs(d - self.ducking) > 0.2 { self.ducking = d }
    }
}
