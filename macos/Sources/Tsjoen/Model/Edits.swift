import AppKit
import Observation

/// The DJ's own changes to the library, its crates and the cues, for Edit ▸ Undo and Redo. Each
/// change is one step, however fast the next one follows. Every change records how to put back
/// what it changed; putting it back records the way forward again, so Redo follows by itself.
/// Typing in a text field keeps its own undo. Grid changes have their own Undo pad on the deck.
@MainActor
@Observable
final class Edits {
    @ObservationIgnored let manager: UndoManager = {
        let m = UndoManager()
        m.groupsByEvent = false
        m.levelsOfUndo = 100
        return m
    }()
    /// What Undo and Redo would take back or bring again, as the Edit menu names it.
    private(set) var undoName: String?
    private(set) var redoName: String?

    /// Records `name` (“Rating”, “Hot Cue 3”) with the change that takes it back.
    func record(_ name: String, undo: @escaping @MainActor () -> Void) {
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: self) { _ in MainActor.assumeIsolated { undo() } }
        manager.setActionName(name)
        manager.endUndoGrouping()
        refresh()
    }

    func undo() {
        if let text = typing, text.canUndo { return text.undo() }
        guard manager.canUndo else { return NSSound.beep() }
        manager.undo()
        refresh()
    }

    func redo() {
        if let text = typing, text.canRedo { return text.redo() }
        guard manager.canRedo else { return NSSound.beep() }
        manager.redo()
        refresh()
    }

    /// The undo of the text field being typed in, if any.
    private var typing: UndoManager? {
        (NSApp.keyWindow?.firstResponder as? NSTextView)?.undoManager
    }

    private func refresh() {
        undoName = manager.canUndo ? manager.undoActionName : nil
        redoName = manager.canRedo ? manager.redoActionName : nil
    }
}
