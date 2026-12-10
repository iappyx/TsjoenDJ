/// Turning measurements into whole numbers without trapping: `Int(x)` stops the app when `x` is
/// not a number or out of range, which a division by a sample rate of zero easily makes.
extension BinaryFloatingPoint {
    /// Toward zero, limited to the range of `Int`; 0 when not finite.
    var wholeOrZero: Int {
        guard isFinite else { return 0 }
        if self >= Self(Int.max) { return .max }
        if self <= Self(Int.min) { return .min }
        return Int(self)
    }

    /// Toward zero, from 0 to the largest `UInt64`; 0 when not finite or negative. For frames.
    var framesOrZero: UInt64 {
        guard isFinite, self > 0 else { return 0 }
        if self >= Self(UInt64.max) { return .max }
        return UInt64(self)
    }
}
