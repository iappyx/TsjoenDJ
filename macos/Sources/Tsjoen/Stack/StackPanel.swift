// Stack.
import AppKit
import SwiftUI
import TsjoenDesign

/// The lower half of the Stack layout: catching from the decks on the left, one row per loop on
/// the right, the sampler's pads and the big moves underneath. A tab swaps it for the library.
struct StackPanel: View {
    let model: AppModel
    private var stack: Stack { model.stack }

    var body: some View {
        VStack(spacing: 8) {
            tabs
            if stack.showsLibrary {
                HStack(spacing: Space.medium) {
                    LibraryView(model: model)
                    AssistantView(model: model).frame(width: 316)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    StackCatch(model: model, stack: stack).frame(width: 290)
                    VStack(spacing: 6) {
                        if let message = stack.message {
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5)).foregroundStyle(Ink.warning).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .placed("stack message")
                        }
                        StackRows(stack: stack)
                        StackFoot(model: model, stack: stack)
                    }
                }
            }
        }
        .padding(10)
        .background(Ink.card, in: .rect(cornerRadius: Space.corner, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Space.corner, style: .continuous).strokeBorder(Ink.cardEdge))
    }

    private var tabs: some View {
        HStack(spacing: 6) {
            tab("Stack", on: !stack.showsLibrary) { stack.showsLibrary = false }
            tab("Library", on: stack.showsLibrary) { stack.showsLibrary = true }
            Text("Load tracks from the library like always; the decks and mixer stay where they are.")
                .font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1).padding(.leading, 6)
            Spacer(minLength: 8)
            if !stack.showsLibrary {
                StackClock(stack: stack)
                ForEach(Array(Stack.Scene.allCases.enumerated()), id: \.element) { i, scene in
                    let on = stack.scene == scene
                    Button { stack.recall(scene) } label: {
                        Text("F\(i + 1) \(scene.rawValue)").font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 9).frame(height: 24)
                            .background(Color.white.opacity(on ? 0.16 : 0.05), in: .rect(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(on ? .white : Ink.hairline))
                            .foregroundStyle(on ? Ink.text : Ink.dim)
                    }
                    .buttonStyle(.plain)
                    .disabled(stack.isEmpty)
                    .hint("\(scene.rawValue): \(scene.detail), on the next bar (F\(i + 1))")
                    .placed("Scene \(scene.rawValue)")
                }
                Button { stack.clear() } label: {
                    Label("Clear", systemImage: "xmark").font(.system(size: 11, weight: .bold))
                        .padding(.horizontal, 9).frame(height: 24)
                        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Ink.hairline))
                        .foregroundStyle(stack.isEmpty ? Ink.faint : Ink.dim)
                }
                .buttonStyle(.plain)
                .disabled(stack.isEmpty)
                .hint("Take every loop away now; the parts they lifted go back to their decks")
                .placed("Clear the stack")
                .padding(.leading, 6)
            }
        }
        .frame(height: 26)
    }

    private func tab(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .bold))
                .padding(.horizontal, 14).frame(height: 26)
                .background(Color.white.opacity(on ? 0.14 : 0), in: .rect(cornerRadius: 8, style: .continuous))
                .foregroundStyle(on ? Ink.text : Ink.dim)
        }
        .buttonStyle(.plain)
        .placed("\(title) tab")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Bar and beat of the stack, and its tempo.
private struct StackClock: View {
    let stack: Stack

    var body: some View {
        TimelineView(.animation) { _ in
            let (bar, beat) = stack.barAndBeat
            let cycle = stack.cycleBars
            HStack(spacing: 5) {
                Text(stack.isEmpty ? "Empty" : "Bar \(((bar % cycle) + cycle) % cycle + 1)/\(cycle)")
                    .font(.system(size: 11.5, weight: .bold).monospacedDigit()).frame(width: 52, alignment: .leading)
                ForEach(0..<4, id: \.self) { k in
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Color.white.opacity(stack.isEmpty ? 0.08 : k == beat ? (k == 0 ? 1 : 0.6) : 0.1))
                        .frame(width: 11, height: 11)
                }
                Text("\(Int(stack.bpm.rounded())) BPM").font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(Ink.dim)
            }
            .padding(.trailing, 8)
        }
    }
}

// MARK: Catching

private struct StackCatch: View {
    let model: AppModel
    let stack: Stack

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.decks, id: \.index) { deck in source(deck) }
            HStack(spacing: 4) {
                ForEach(Stack.catchLengths, id: \.self) { n in
                    chip(n == 1 ? "1 bar" : "\(n)", on: stack.bars == n && !stack.toPads) { stack.bars = n; stack.toPads = false }
                        .placed("Catch \(n) bar\(n > 1 ? "s" : "")")
                }
                chip("◆ to a pad", on: stack.toPads, tint: StackInk.catching) { stack.toPads.toggle() }
                    .hint("Catch the next beat (the voice: the next line) onto a sampler pad, to tap over the music")
                    .placed("Catch to a pad")
            }
            HStack(spacing: 4) {
                chip("🎙 Mic", on: false) { stack.catchMic() }
                    .hint(model.mic.isOn ? "Catch the next bars of your microphone" : "Switch the mic on in the top bar first")
                    .placed("Catch the mic")
                chip("Lift", on: !stack.keepsParts) { stack.keepsParts = false }
                    .hint("A caught part leaves its deck, so it is not heard twice")
                    .placed("Lift caught parts")
                    .disabled(stack.toPads)
                chip("Keep", on: stack.keepsParts) { stack.keepsParts = true }
                    .hint("A caught part plays on in its deck as well")
                    .placed("Keep caught parts")
                    .disabled(stack.toPads)
                Text(stack.toPads ? "A part goes onto the first empty pad." : "⇧ does the other for one catch.")
                    .font(.system(size: 10.5)).foregroundStyle(Ink.faint).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func source(_ deck: Deck) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Catch from \(deck.ink.letter)").font(.system(size: 11.5, weight: .bold)).foregroundStyle(deck.ink.accent)
                Text(deck.track?.title ?? "empty").font(.system(size: 11.5, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 2)
                Text(deck.isPlaying ? "next bar" : "stopped").font(.system(size: 10)).foregroundStyle(Ink.faint)
            }
            HStack(spacing: 4) {
                ForEach([Stack.Part.whole, .drums, .bass, .voice, .music]) { part in partButton(deck, part) }
            }
        }
        .padding(7)
        .background(Color.white.opacity(0.035), in: .rect(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Catch from deck \(deck.ink.letter)")
    }

    private func ready(_ deck: Deck, _ part: Stack.Part) -> Bool {
        switch part {
        case .whole: true
        case .voice: deck.hasVoice
        case .drums, .bass: deck.hasDrumsBass
        case .music: deck.hasVoice && deck.hasDrumsBass
        case .mic, .bounce: false
        }
    }

    private func partButton(_ deck: Deck, _ part: Stack.Part) -> some View {
        let usable = ready(deck, part) && deck.isPlaying
        let ink = part.ink
        let n = stack.caught(deck, part)
        return TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let waiting = stack.catching["\(deck.index) \(part.rawValue)"]
            Button {
                if stack.toPads {
                    stack.catchHit(deck, part)
                } else {
                    stack.catchLoop(deck, part, keep: stack.keepsParts != NSEvent.modifierFlags.contains(.shift))
                }
            } label: {
                VStack(spacing: 1) {
                    Text(part == .whole ? "All" : part.rawValue).font(.system(size: 10.5, weight: .heavy))
                    Text(waiting.map { "● \(max(1, Int(($0 - stack.beat).rounded(.up))))" } ?? (n > 0 ? "\(n) caught" : stack.toPads ? "◆ pad" : "● catch"))
                        .font(.system(size: 8.5, weight: .bold))
                        .opacity(0.85)
                }
                .frame(maxWidth: .infinity).frame(height: 32)
                .foregroundStyle(waiting != nil ? Color.white : ink.opacity(usable ? 1 : 0.4))
                .background(waiting != nil ? StackInk.catching : ink.opacity(usable ? 0.14 : 0.05), in: .rect(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(ink.opacity(usable ? 0.55 : 0.15)))
            }
            .buttonStyle(.plain)
        }
        .hint(usable ? "Catch the \(part == .whole ? "whole track" : part.rawValue.lowercased()) of deck \(deck.ink.letter)" : deck.isPlaying ? "Not separated yet: switch this part off and on on the deck" : "Play deck \(deck.ink.letter) to catch from it")
        .placed("\(part == .whole ? "All" : part.rawValue) of deck \(deck.ink.letter)")
        .accessibilityLabel("Catch \(part.rawValue) of deck \(deck.ink.letter)")
    }

    private func chip(_ title: String, on: Bool, tint: Color = .white, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .bold))
                .padding(.horizontal, 8).frame(height: 24).frame(minWidth: 34)
                .background(on ? tint.opacity(0.25) : Color.white.opacity(0.05), in: .rect(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(on ? tint : Ink.hairline))
                .foregroundStyle(on ? Ink.text : Ink.dim)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: The loops

private struct StackRows: View {
    let stack: Stack

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 5) {
                ForEach(Array(stack.layers.enumerated()), id: \.offset) { slot, layer in
                    if let layer { StackRow(stack: stack, slot: slot, layer: layer) }
                }
                if stack.layers.contains(where: { $0 == nil }) {
                    Text(stack.isEmpty ? "Nothing in the stack yet. Click a part of a playing deck on the left: its next bar is caught and loops here, on its own clock." : "The next catch lands here, under the others.")
                        .font(.system(size: 11.5)).foregroundStyle(Ink.faint)
                        .frame(maxWidth: .infinity).frame(height: 30)
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.hairline, style: .init(lineWidth: 1, dash: [4, 4])))
                }
            }
        }
        .scrollIndicators(.automatic)
        .frame(maxHeight: .infinity)
    }
}

private struct StackRow: View {
    let stack: Stack
    let slot: Int
    let layer: Stack.Layer
    @State private var editsPattern = false

    var body: some View {
        let ink = layer.part.ink
        let chosen = stack.selected == slot
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(layer.name).font(.system(size: 12, weight: .bold)).lineLimit(1)
                Text("\(layer.source) · \(spanText)").font(.system(size: 9.5)).foregroundStyle(Ink.faint).lineLimit(1)
            }
            .frame(width: 128, alignment: .leading)
            TimelineView(.animation) { _ in
                Canvas { g, size in draw(g, size) }
            }
            .background(Color.black.opacity(0.3), in: .rect(cornerRadius: 6, style: .continuous))
            .opacity(layer.on ? 1 : 0.35)
            controls.fixedSize()
        }
        .padding(.leading, 12).padding(.trailing, 6)
        .frame(height: 36)
        .background(ink.opacity(chosen ? 0.12 : 0.05), in: .rect(cornerRadius: 9, style: .continuous))
        .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 2).fill(ink).frame(width: 4).padding(.vertical, 7) }
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(stack.isCatching(layer) ? StackInk.catching : ink.opacity(chosen ? 0.9 : layer.on ? 0.4 : 0.15), lineWidth: chosen || stack.isCatching(layer) ? 1.5 : 1))
        .shadow(color: ink.opacity(stack.sounding & (1 << slot) != 0 ? 0.35 : 0), radius: 6)
        .contentShape(Rectangle())
        .onTapGesture { stack.selected = slot }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Loop \(slot + 1), \(layer.name), \(layer.source)")
    }

    private var spanText: String {
        let beats = Double(layer.bars * 4) * layer.span
        return beats >= 4 ? "\(Int(beats / 4)) bar\(beats > 4 ? "s" : "")" : beats >= 1 ? "\(Int(beats)) beat\(beats > 1 ? "s" : "")" : "½ beat"
    }

    private var controls: some View {
        let ink = layer.part.ink
        let fits = stack.fits(layer)
        return HStack(spacing: 4) {
            button(layer.on ? "On" : "Off", key: "⇧\(slot + 1)", on: !layer.on, wide: true, hint: "Switch on or off on the next bar (⇧\(slot + 1))", name: "Switch \(slot + 1)") { stack.toggle(slot) }
                .opacity(layer.switchAt != nil ? (Int(Date.now.timeIntervalSince1970 * 4) % 2 == 0 ? 1 : 0.35) : 1)
            button("Solo", on: false, hint: "Only this loop, on the next bar; again for all", name: "Solo \(slot + 1)") { stack.solo(slot) }
            button("½", on: layer.span < 1, hint: "Repeat half of it: a stutter", name: "Half \(slot + 1)") { stack.span(slot, by: 0.5) }
            button("×2", on: false, hint: "Repeat twice as much of it, up to the whole loop", name: "Double \(slot + 1)") { stack.span(slot, by: 2) }
                .disabled(layer.span >= 1)
            button("Rev", on: layer.reverse, hint: "Play it backwards", name: "Reverse \(slot + 1)") { stack.toggleReverse(slot) }
            button("−", on: false, hint: "Key down a semitone", name: "Key down \(slot + 1)") { stack.shiftKey(slot, by: -1) }
            Button { stack.matchKey(slot) } label: {
                Text(layer.heardKey.map { "\(layer.semitones > 0 ? "+" : "")\(layer.semitones == 0 ? "" : "\(layer.semitones) · ")\($0)\(fits == true ? " ✓" : fits == false ? " ✕" : "")" } ?? "no key")
                    .font(.system(size: 10, weight: .bold)).lineLimit(1)
                    .foregroundStyle(fits == true ? FitInk.good : fits == false ? FitInk.clash : Ink.faint)
                    .frame(width: 62)
            }
            .buttonStyle(.plain)
            .hint(fits == false ? "Clashes with the stack's key; click to shift it until it fits" : "Key of this loop; click to fit it to the stack")
            button("+", on: false, hint: "Key up a semitone", name: "Key up \(slot + 1)") { stack.shiftKey(slot, by: 1) }
            button("Echo", on: layer.effect == 0, hint: "An echo on this loop that rings on", name: "Echo \(slot + 1)") { stack.toggleEffect(slot, 0) }
            button("Roll", on: layer.effect == 1, hint: "Repeat a quarter beat of it", name: "Roll \(slot + 1)") { stack.toggleEffect(slot, 1) }
            Knob("", value: Binding(get: { layer.filter }, set: { stack.setFilter(slot, $0) }), in: -1...1, neutral: 0, tint: ink, size: 22,
                 hint: "Filter: left cuts the highs, right cuts the lows. Double-click to reset.") {
                $0 == 0 ? "Off" : $0 < 0 ? "Low \(Int(-$0 * 100))" : "High \(Int($0 * 100))"
            }
            Fader("Level of loop \(slot + 1)", value: Binding(get: { layer.level }, set: { stack.setLevel(slot, $0) }), tint: ink, vertical: false,
                  hint: "How loud this loop is") { "\(Int($0 * 100)) percent" }
                .frame(width: 64, height: 22)
            button("Pattern", on: layer.pattern != nil, hint: "Rearrange its 16 slices", name: "Pattern \(slot + 1)") { editsPattern = true }
                .popover(isPresented: $editsPattern, arrowEdge: .top) { StackPattern(stack: stack, slot: slot).systemHints() }
            button("✕", on: false, hint: "Take this loop away", name: "Remove \(slot + 1)") { stack.remove(slot) }
        }
        .tint(ink)
    }

    private func button(_ title: String, key: String? = nil, on: Bool, wide: Bool = false, hint: String, name: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let key { Text(key).font(.system(size: 8.5, weight: .bold)).opacity(0.7) }
                Text(title).font(.system(size: 10.5, weight: .bold))
            }
            .fixedSize()
            .padding(.horizontal, 6).frame(height: 22).frame(minWidth: wide ? 52 : 24)
            .background(on ? layer.part.ink : Color.white.opacity(0.07), in: .rect(cornerRadius: 6, style: .continuous))
            .foregroundStyle(on ? Color.black.opacity(0.85) : Ink.dim)
        }
        .buttonStyle(.plain)
        .hint(hint)
        .placed(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Where in its own audio the loop is, for a share `p` of the part that repeats: the same
    /// shaping as the engine's.
    private func source(_ p: Double) -> Double? {
        var q = layer.reverse ? 1 - p : p
        q *= layer.span
        if let pattern = layer.pattern {
            let step = min(15, Int(p * 16))
            let v = pattern[step]
            guard v >= 0 else { return nil }
            q = (Double(v) + (p * 16 - Double(step))) / 16
        }
        return q
    }

    private func draw(_ g: GraphicsContext, _ size: CGSize) {
        let ink = layer.part.ink
        let mid = size.height / 2
        let beats = Double(layer.bars * 4) * layer.span
        if layer.peaks.isEmpty {
            var line = Path()
            line.move(to: CGPoint(x: 0, y: mid))
            line.addLine(to: CGPoint(x: size.width, y: mid))
            g.stroke(line, with: .color(ink.opacity(0.5)), style: .init(lineWidth: 2, dash: [2, 5]))
        } else {
            let n = Int(size.width / 3)
            for i in 0..<n {
                guard let q = source(Double(i) / Double(n)) else { continue }
                let p = layer.peaks[min(layer.peaks.count - 1, Int(q * Double(layer.peaks.count)))]
                let h = max(CGFloat(p) * size.height * 0.9, 1)
                g.fill(Path(CGRect(x: CGFloat(i) * 3, y: mid - h / 2, width: 2, height: h)), with: .color(ink.opacity(0.95)))
            }
        }
        if stack.isCatching(layer) {
            let done = max(0, min(1, (stack.beat - (layer.from - Double(layer.bars * 4))) / Double(layer.bars * 4)))
            let x = done * size.width
            g.fill(Path(CGRect(x: x, y: 0, width: size.width - x, height: size.height)), with: .color(Ink.room.opacity(0.7)))
            return
        }
        // Where this loop is now, and a count of its beats.
        let at = (stack.beat - layer.anchor).truncatingRemainder(dividingBy: max(beats, 0.25))
        let p = (at < 0 ? at + beats : at) / max(beats, 0.25)
        g.fill(Path(CGRect(x: p * size.width, y: 0, width: size.width * (1 - p), height: size.height)), with: .color(.black.opacity(0.35)))
        g.fill(Path(CGRect(x: p * size.width - 1, y: 0, width: 2, height: size.height)), with: .color(.white.opacity(0.9)))
        g.draw(Text("\(Int(p * max(beats, 1)) + 1)/\(Int(max(beats, 1)))").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.75)), at: CGPoint(x: 18, y: 8))
    }
}

/// The 16 slices of a loop and the order the 16 steps play them in.
private struct StackPattern: View {
    let stack: Stack
    let slot: Int
    @State private var pick = 0

    var body: some View {
        let layer = stack.layers[slot]
        let ink = layer?.part.ink ?? .white
        let steps = layer?.pattern ?? Array(0..<16)
        VStack(alignment: .leading, spacing: 8) {
            Text("Pattern · \(layer?.name ?? "")").font(Type.bodyStrong)
            Text("Pick a slice, then click the steps it plays on. Click a step again to make it silent. Changes play at once.")
                .font(.system(size: 11.5)).foregroundStyle(Ink.dim)
            row("SLICES") { k in
                cell(k, k == pick ? ink : ink.opacity(0.25), filled: true, label: "\(k + 1)") { pick = k }
            }
            row("PLAYS") { k in
                cell(steps[k], steps[k] >= 0 ? ink.opacity(0.7) : Color.white.opacity(0.05), filled: steps[k] >= 0, label: steps[k] >= 0 ? "\(steps[k] + 1)" : "·") {
                    var next = steps
                    next[k] = next[k] == pick ? -1 : pick
                    stack.setPattern(slot, next)
                }
            }
            HStack(spacing: 6) {
                tool("Straight") { stack.setPattern(slot, nil) }
                tool("Backwards") { stack.setPattern(slot, Array((0..<16).reversed())) }
                tool("Every other") { stack.setPattern(slot, (0..<16).map { $0 % 2 == 0 ? $0 : -1 }) }
                tool("Stutter at the end") { stack.setPattern(slot, (0..<16).map { $0 < 12 ? $0 : 12 }) }
                tool("Shuffle") { stack.setPattern(slot, (0..<16).map { _ in Int.random(in: 0..<16) }) }
                tool("Silence") { stack.setPattern(slot, Array(repeating: -1, count: 16)) }
            }
        }
        .padding(14)
        .frame(width: 760)
    }

    private func row(_ label: String, cell: @escaping (Int) -> some View) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.system(size: 9.5, weight: .heavy)).foregroundStyle(Ink.faint).frame(width: 50, alignment: .leading)
            ForEach(0..<16, id: \.self) { k in cell(k) }
        }
    }

    private func cell(_ slice: Int, _ fill: Color, filled: Bool, label: String, _ action: @escaping () -> Void) -> some View {
        let peaks = stack.layers[slot]?.peaks ?? []
        return Button(action: action) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill)
                if filled, slice >= 0, !peaks.isEmpty {
                    Canvas { g, size in
                        let n = peaks.count / 16
                        for i in 0..<n {
                            let h = max(CGFloat(peaks[slice * n + i]) * size.height, 1)
                            let w = size.width / CGFloat(n)
                            g.fill(Path(CGRect(x: CGFloat(i) * w, y: (size.height - h) / 2, width: max(w - 0.5, 0.5), height: h)), with: .color(.white.opacity(0.7)))
                        }
                    }
                    .padding(.horizontal, 3).padding(.top, 13).padding(.bottom, 3)
                }
                Text(label).font(.system(size: 9.5, weight: .bold)).padding(4)
            }
            .frame(width: 40, height: 40)
        }
        .buttonStyle(.plain)
    }

    private func tool(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).controlSize(.small)
    }
}

// MARK: Pads and the big moves

private struct StackFoot: View {
    let model: AppModel
    let stack: Stack

    var body: some View {
        HStack(spacing: 6) {
            VStack(spacing: 4) {
                ForEach([0, 8], id: \.self) { first in
                    let on = stack.padRow == first
                    Button { stack.padRow = first } label: {
                        Text(first == 0 ? "1–8" : "9–16").font(.system(size: 9.5, weight: .bold))
                            .frame(width: 34, height: 20)
                            .background(Color.white.opacity(on ? 0.16 : 0.05), in: .rect(cornerRadius: 5, style: .continuous))
                            .foregroundStyle(on ? Ink.text : Ink.faint)
                    }
                    .buttonStyle(.plain)
                    .hint(first == 0 ? "Sampler pads 1 to 8, on the keys Z to ," : "Sampler pads 9 to 16")
                    .placed("Pads \(first == 0 ? "1–8" : "9–16")")
                }
            }
            ForEach(stack.padRow..<stack.padRow + 8, id: \.self) { SamplePad(sampler: model.sampler, index: $0) }
            Divider().frame(height: 30)
            LitButton(stack.bouncing != nil ? "Bouncing" : "Bounce", icon: "record.circle", text: stack.bouncing != nil ? "BOUNCING" : "BOUNCE", on: stack.bouncing != nil, tint: StackInk.catching, height: 44,
                      hint: "What plays now becomes one new loop from the next bar; the loops it used switch off") { stack.bounce() }
                .frame(width: 96)
            LitButton("Drop", icon: "arrow.down.to.line", text: "DROP", on: stack.dropped, tint: .white, height: 44,
                      hint: "Hold: only the chosen loop plays. Let go: everything is back on the next bar; with ⇧ the next deck comes in instead",
                      press: { stack.startDrop() }, release: { stack.endDrop(into: NSEvent.modifierFlags.contains(.shift) ? stack.nextDeck : nil) })
                .frame(width: 80)
            handover.frame(width: 150)
        }
        .frame(height: 44)
    }

    @ViewBuilder private var handover: some View {
        if let h = stack.handover {
            let deck = model.allDecks[h.deck]
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                VStack(alignment: .leading, spacing: 4) {
                    Text(stack.handoverProgress == nil ? "\(deck.ink.letter) starts on the bar" : "Into \(deck.ink.letter)…").font(.system(size: 11.5, weight: .bold))
                    ProgressView(value: stack.handoverProgress ?? 0).tint(deck.ink.accent)
                    Button("Stop") { stack.stopHandover() }.controlSize(.mini).placed("Stop Handing Over")
                }
            }
        } else if let next = stack.nextDeck {
            let deck = model.allDecks[next]
            LitButton("Hand Over to \(deck.ink.letter)", icon: "arrow.right", text: "INTO \(deck.ink.letter)", on: false, tint: deck.ink.accent, height: 44,
                      hint: "Deck \(deck.ink.letter) starts on the next bar and takes over part by part while the crossfader slides to it") { stack.handOver(to: next) }
                .disabled(stack.isEmpty)
                .placed("Hand Over to \(deck.ink.letter)")
        } else {
            Text("Load the next track on a stopped deck to hand over to it.").font(.system(size: 10.5)).foregroundStyle(Ink.faint)
        }
    }
}

/// The stack's channel in the mixer, where the master meter usually is: its fader and its level.
struct MashChannel: View {
    let stack: Stack

    var body: some View {
        VStack(spacing: 4) {
            Text("MASH").font(.system(size: 9.5, weight: .heavy)).foregroundStyle(Ink.dim)
            HStack(spacing: 4) {
                TimelineView(.animation) { _ in
                    GeometryReader { geo in
                        let v = min(1, stack.peak * 1.2)
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.07))
                            RoundedRectangle(cornerRadius: 2).fill(LinearGradient(colors: [FitInk.good, Ink.warning], startPoint: .bottom, endPoint: .top))
                                .frame(height: geo.size.height * v)
                        }
                    }
                }
                .frame(width: 6)
                Fader("Volume of the stack", value: Binding(get: { stack.level }, set: { stack.level = $0 }), tint: StackInk.part("Voice"),
                      hint: "MASH: how loud the stack is in the mix") { "\(Int($0 * 100)) percent" }
                    .frame(width: 30)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stack channel")
    }
}
