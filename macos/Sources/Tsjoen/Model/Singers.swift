import Foundation

/// Makes sure that only one person sings at a time during a transition.
/// All times are beats since the transition began.
enum Singers {
    /// Beats sung between two moments.
    static func sung(_ phrases: [ClosedRange<Double>], _ from: Double, _ to: Double) -> Double {
        phrases.reduce(0) { $0 + max(0, min($1.upperBound, to) - max($1.lowerBound, from)) }
    }

    /// Which voices are on at `beat` of a transition with this handover: the old one until it, the
    /// new one from it; without a handover both stay as they were. A voice that was off stays off.
    static func voices(at beat: Double, handover: Double?, out: Bool, in new: Bool) -> (out: Bool, in: Bool) {
        let taken = handover.map { beat >= $0 }
        return (out && taken != true, new && taken != false)
    }

    /// When the new singer takes over from the old one, or `nil` if they never sing together.
    ///
    /// Looks for a beat where as little as possible is lost and nobody is cut off in the middle of
    /// a phrase, preferably at the start of a bar. A track whose voice is not separated cannot be
    /// silenced; then the other one gives way for the whole transition.
    static func handover(
        out: [ClosedRange<Double>], in new: [ClosedRange<Double>], length: Double, within: ClosedRange<Double> = 0...1,
        canMuteOut: Bool = true, canMuteIn: Bool = true
    ) -> Double? {
        let together = out.reduce(0) { $0 + sung(new, max($1.lowerBound, 0), min($1.upperBound, length)) }
        guard together > 1, canMuteOut || canMuteIn else { return nil }
        if !canMuteIn { return 0 }
        if !canMuteOut { return length }
        func cuts(_ phrases: [ClosedRange<Double>], _ t: Double) -> Bool { phrases.contains { $0.lowerBound + 0.25 < t && t < $0.upperBound - 0.25 } }
        func cost(_ t: Double) -> Double {
            // The old track is on its way out, so its words count for a little less.
            0.7 * sung(out, t, length) + sung(new, 0, t)
                + (cuts(out, t) ? 4 : 0) + (cuts(new, t) ? 4 : 0)
                + (t.truncatingRemainder(dividingBy: 4) == 0 ? 0 : 0.5) + 0.1 * abs(t - length / 2)
        }
        let beats = stride(from: (within.lowerBound * length).rounded(.up), through: within.upperBound * length, by: 1)
        return beats.min { cost($0) < cost($1) }
    }
}
