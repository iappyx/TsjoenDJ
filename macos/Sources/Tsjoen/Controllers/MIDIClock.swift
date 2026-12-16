import CoreMIDI
import Foundation
import Observation

/// Sends MIDI clock to drum machines, grooveboxes and other software: 24 pulses a beat at the
/// tempo of the engine, and Start (on the next phrase) and Stop. The pulses are sent ahead of
/// time with the moment each beat is heard, so they keep time whatever the screen does.
@MainActor
@Observable
final class MIDIClock {
    /// The clock runs: drum machines can follow its tempo.
    private(set) var isSending = false
    /// Start was sent: the drum machine plays.
    private(set) var isRunning = false
    /// Start waits for this beat of the engine: the next phrase.
    private(set) var startsAt: Double?

    /// Outputs to send to; all of them with `nil`.
    @ObservationIgnored var outputs: Set<String>?
    /// Seconds added to every message, for a device or cable that is late (negative: early).
    @ObservationIgnored var delay: Double = 0

    @ObservationIgnored private var next: Double?
    /// When the last pulse went out, in seconds of host time: a new one never comes sooner than
    /// half a pulse after it, so a jump of the beat does not crowd the clock.
    @ObservationIgnored private var lastPulse: Double?
    @ObservationIgnored private let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()
    /// How far ahead pulses go out, in seconds.
    static let ahead = 0.15
    /// Pulses a beat, as MIDI clock has it.
    static let perBeat = 24.0

    /// Messages sent, for tests: the byte and its time in seconds of host time.
    @ObservationIgnored private(set) var sent: [(UInt8, Double)] = []
    @ObservationIgnored var keepsLog = false
    /// Where to send; the MIDI hub, or a stand-in in tests.
    @ObservationIgnored var send: (([UInt8], MIDITimeStamp, Set<String>?) -> Void)?

    func setSending(_ on: Bool) {
        guard on != isSending else { return }
        isSending = on
        next = nil
        lastPulse = nil
        if !on { stop() }
    }

    /// Starts the drum machine on `beat` of the engine (the next phrase), or at once with `nil`.
    func start(on beat: Double?) {
        guard isSending else { return }
        if let beat {
            startsAt = beat
        } else {
            startsAt = nil
            isRunning = true
            emit([0xFA], at: 0)
            // The pulse after Start is the first of the first beat.
            next = nil
        }
    }

    func stop() {
        startsAt = nil
        guard isRunning else { return }
        isRunning = false
        emit([0xFC], at: 0)
    }

    /// Sends the pulses of the next moments. `beat` of the engine is heard at `hostTime`, at
    /// `bpm` beats a minute.
    func update(beat: Double, bpm: Double, hostTime: UInt64) {
        guard isSending, bpm > 20, bpm < 400, hostTime > 0, beat.isFinite else { return }
        let step = 1 / Self.perBeat
        let secondsPerBeat = 60 / bpm
        // On a jump of the beat (another leader, a hot cue of the leading deck) the pulses go on
        // from the new beat.
        if let n = next, n < beat - 1 || n > beat + Self.ahead / secondsPerBeat + 1 { next = nil }
        var pulse = next ?? (beat / step).rounded(.up) * step
        let until = beat + (Self.ahead + max(0, -delay)) / secondsPerBeat
        while pulse <= until {
            let seconds = Double(hostTime) / ticksPerSecond + (pulse - beat) * secondsPerBeat + delay
            if let last = lastPulse, seconds < last + step * secondsPerBeat / 2 {
                pulse += step
                continue
            }
            lastPulse = seconds
            var bytes: [UInt8] = []
            if let s = startsAt, pulse >= s - step / 2 {
                bytes.append(0xFA)
                startsAt = nil
                isRunning = true
            }
            bytes.append(0xF8)
            emit(bytes, at: seconds)
            pulse += step
        }
        next = pulse
    }

    private func emit(_ bytes: [UInt8], at seconds: Double) {
        let now = Double(mach_absolute_time()) / ticksPerSecond
        let time = seconds <= now ? 0 : MIDITimeStamp(seconds * ticksPerSecond)
        if keepsLog { sent += bytes.map { ($0, seconds == 0 ? now : seconds) } }
        (send ?? { MIDIHub.shared?.sendRealTime($0, at: $1, to: $2) })(bytes, time, outputs)
    }
}
