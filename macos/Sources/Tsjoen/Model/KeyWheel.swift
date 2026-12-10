import Foundation
import TsjoenCore

/// Keys on the wheel of keys, for key shifting and matching.
enum KeyWheel {
    /// The key after shifting by semitones. A semitone is seven steps around the wheel.
    static func shifted(_ code: String, by semitones: Int) -> String {
        guard let number = Int(code.dropLast()), let letter = code.last else { return code }
        let next = ((number - 1 + semitones * 7) % 12 + 12) % 12 + 1
        return "\(next)\(letter)"
    }

    /// How far a speed moves the pitch without keylock, to the nearest semitone: 1.06 is one up.
    static func semitones(rate: Double) -> Int {
        guard rate.isFinite, rate > 0 else { return 0 }
        return Int((12 * log2(rate)).rounded())
    }

    /// Smallest shift in semitones that makes `code` mix with `other`. At most three either way.
    static func shift(_ code: String, toMatch other: String) -> Int? {
        [0, 1, -1, 2, -2, 3, -3].first { keysMatch(a: shifted(code, by: $0), b: other) }
    }
}
