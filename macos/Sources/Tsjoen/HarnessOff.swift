#if TSJOEN_NO_HARNESS
/// Without the test harness, `TSJOEN_SCRIPT` does nothing.
@MainActor
enum Harness {
    static let isActive = false
    static func runIfAsked(_ model: AppModel) {}
}
#endif
