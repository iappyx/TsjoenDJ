import SwiftUI

/// Where each named control is, for the app's self-tests, which click them as a pointer would.
/// Only on while the test harness runs a script, and never in published builds, so in normal use
/// nothing is recorded.
@MainActor
public enum ControlMap {
    #if TSJOEN_NO_HARNESS
    nonisolated public static let isOn = false
    #else
    nonisolated public static let isOn = ProcessInfo.processInfo.environment["TSJOEN_SCRIPT"] != nil
    #endif
    /// Name and frame (window coordinates from the top left, in points) of every control shown.
    public private(set) static var places: [UUID: (name: String, frame: CGRect)] = [:]

    fileprivate static func set(_ id: UUID, _ place: (name: String, frame: CGRect)?) { places[id] = place }
}

private struct Placed: ViewModifier {
    let name: String
    @State private var id = UUID()
    @State private var frame = CGRect.zero

    func body(content: Content) -> some View {
        if ControlMap.isOn {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                    frame = $0
                    ControlMap.set(id, (name, $0))
                }
                .onChange(of: name) { ControlMap.set(id, (name, frame)) }
                .onDisappear { ControlMap.set(id, nil) }
        } else {
            content
        }
    }
}

extension View {
    /// Records where this control is under `name`, while the self-tests run.
    public func placed(_ name: String) -> some View { modifier(Placed(name: name)) }
}
