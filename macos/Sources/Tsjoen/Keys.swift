import AppKit

/// Single keys that play the decks. The left hand has deck A or C, the right hand B or D.
@MainActor
final class Keys {
    private let model: AppModel
    private var monitor: Any?
    /// Keys that are down, with the decks of both hands when they went down. A key goes up on the
    /// deck it went down on, even if the hands moved in between.
    private var held: [UInt16: [Int]] = [:]
    /// Keys let go of early (the app lost the keyboard), still down on the keyboard.
    private var released: Set<UInt16> = []
    private var observers: [any NSObjectProtocol] = []

    init(model: AppModel) {
        self.model = model
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            return MainActor.assumeIsolated { self.handle(event) } ? nil : event
        }
        // Key-ups go elsewhere once another app or window has the keyboard: let go now, so that
        // no deck stays bent or playing from the cue.
        let center = NotificationCenter.default
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.releaseAll() }
                })
        }
    }

    /// Lets go of every key that is down, on the decks they went down on.
    func releaseAll() {
        for (code, hands) in held { action(code, down: false, hands: hands) }
        released.formUnion(held.keys)
        held = [:]
    }

    private func handle(_ event: NSEvent) -> Bool {
        let code = event.keyCode
        if event.type == .keyUp {
            if released.remove(code) != nil { return true }
            guard let hands = held.removeValue(forKey: code) else { return false }
            action(code, down: false, hands: hands)
            return true
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        // Only the main window plays; Settings and About do not.
        guard event.window?.identifier?.rawValue.hasPrefix("main") == true else { return false }
        guard modifiers.isEmpty, !model.isPaletteOpen, !(event.window?.firstResponder is NSText) else { return false }
        if event.isARepeat { return held[code] != nil || released.contains(code) }
        // Stack: ⇧1–⇧8 and F1–F4 belong to the stack in its layout.
        if UserDefaults.standard.string(forKey: "layout") == Layout.stack.rawValue, model.replay == nil,
            model.stack.key(code, down: true, shift: event.modifierFlags.contains(.shift))
        {
            return true
        }
        released.remove(code)
        let hands = model.hands
        guard action(code, down: true, hands: hands) else { return false }
        held[code] = hands
        return true
    }

    /// Key codes are positions on the keyboard, so this works with every layout.
    @discardableResult
    private func action(_ code: UInt16, down: Bool, hands: [Int]) -> Bool {
        let decks = model.allDecks
        guard hands.count == 2, decks.indices.contains(hands[0]), decks.indices.contains(hands[1]) else { return false }
        let (a, b) = (decks[hands[0]], decks[hands[1]])
        func cue(_ deck: Deck, _ slot: Int) { deck.press(.cue(slot)) { deck.hotCue(slot, quantize: model.quantize, library: model.library) } }
        switch code {
        case 48:  // Tab
            guard model.showsFour else { return false }
            if down {
                // Other keys that are down stay with their decks.
                let others = held
                held = [:]
                for (other, hands) in others { action(other, down: false, hands: hands) }
                released.formUnion(others.keys)
                model.swapHands()
            }
        case 53:  // Esc calls off what waits for the next phrase
            guard down, model.cancelWaits() else { return false }
        case 49:  // Space plays and pauses a replay
            guard let replay = model.replay else { return false }
            if down { replay.togglePlay() }
        case 12: a.cue(down)  // Q
        case 13: if down { a.press(.play) { a.togglePlay() } }  // W
        case 14: if down { a.pressSync(phrases: NSEvent.modifierFlags.contains(.shift)) }  // E, ⇧E with the phrases
        case 15: if down { a.press(.loop) { a.toggleLoop() } }  // R
        case 0: a.bend(down ? -0.03 : 0, from: "keys")  // A
        case 1: a.bend(down ? 0.03 : 0, from: "keys")  // S
        case 2: if down { a.press(.voice) { a.toggleVoice() } }  // D
        case 38: if down { b.press(.voice) { b.toggleVoice() } }  // J
        case 34: b.cue(down)  // I
        case 31: if down { b.press(.play) { b.togglePlay() } }  // O
        case 35: if down { b.pressSync(phrases: NSEvent.modifierFlags.contains(.shift)) }  // P, ⇧P with the phrases
        case 32: if down { b.press(.loop) { b.toggleLoop() } }  // U
        case 40: b.bend(down ? -0.03 : 0, from: "keys")  // K
        case 37: b.bend(down ? 0.03 : 0, from: "keys")  // L
        case 18, 19, 20, 21: if down { cue(a, [18, 19, 20, 21].firstIndex(of: code) ?? 0) }  // 1 2 3 4
        case 26, 28, 25, 29: if down { cue(b, [26, 28, 25, 29].firstIndex(of: code) ?? 0) }  // 7 8 9 0
        case 6, 7, 8, 9, 11, 45, 46, 43: model.sampler.press([6, 7, 8, 9, 11, 45, 46, 43].firstIndex(of: code) ?? 0, down)  // Z X C V B N M ,
        default: return false
        }
        return true
    }
}
