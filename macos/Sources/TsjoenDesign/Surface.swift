import AppKit
import SwiftUI

/// Pointer input for knobs, faders and pads. SwiftUI gestures react late and cannot hide the
/// pointer or read the scroll wheel, so controls use this instead.
public struct Surface: NSViewRepresentable {
    public enum Event {
        case down
        /// Movement in points, y upwards. Holding Shift makes it fine.
        case drag(dx: Double, dy: Double)
        case up
        case doubleClick
        case scroll(Double)
    }

    let hidesPointer: Bool
    let scrolls: Bool
    let handler: (Event) -> Void

    public init(hidesPointer: Bool = false, scrolls: Bool = false, _ handler: @escaping (Event) -> Void) {
        self.hidesPointer = hidesPointer
        self.scrolls = scrolls
        self.handler = handler
    }

    public func makeNSView(context: Context) -> SurfaceView { SurfaceView() }

    public func updateNSView(_ view: SurfaceView, context: Context) {
        view.handler = handler
        view.hidesPointer = hidesPointer
        view.scrolls = scrolls
        // `.disabled` does not reach an AppKit view by itself: a dimmed control must not react.
        view.isEnabled = context.environment.isEnabled
        if !view.isEnabled { view.cancel() }
    }

    public final class SurfaceView: NSView {
        var handler: ((Event) -> Void)?
        var hidesPointer = false
        var scrolls = false
        var isEnabled = true
        private var isDown = false

        /// A control that becomes disabled while held lets go.
        func cancel() { release() }

        public override var mouseDownCanMoveWindow: Bool { false }
        public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        public override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            if event.clickCount == 2 { handler?(.doubleClick) }
            isDown = true
            // Never during self-tests: that would hold the pointer of whoever uses this Mac.
            if hidesPointer, !ControlMap.isOn {
                // The pointer stays where it is, so a knob never runs out of screen.
                CGAssociateMouseAndMouseCursorPosition(0)
                NSCursor.hide()
            }
            handler?(.down)
        }

        public override func mouseDragged(with event: NSEvent) {
            guard isDown else { return }
            let fine = event.modifierFlags.contains(.shift) ? 0.2 : 1
            handler?(.drag(dx: event.deltaX * fine, dy: -event.deltaY * fine))
        }

        public override func mouseUp(with event: NSEvent) { release() }

        public override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            if window == nil { release() }
        }

        private func release() {
            guard isDown else { return }
            isDown = false
            if hidesPointer, !ControlMap.isOn {
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.unhide()
            }
            handler?(.up)
        }

        public override func scrollWheel(with event: NSEvent) {
            guard scrolls, isEnabled else { return super.scrollWheel(with: event) }
            handler?(.scroll(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 8)))
        }
    }
}

/// A tick in the trackpad when a control passes its neutral position.
@MainActor
func detent() {
    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
}
