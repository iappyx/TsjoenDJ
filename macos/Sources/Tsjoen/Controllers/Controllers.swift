import Foundation
import Observation

/// MIDI controllers: what their controls do, learning new links, and the lights in their buttons.
@MainActor @Observable
final class Controllers {
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var hub: MIDIHub?
    @ObservationIgnored private var reader = Reader()
    @ObservationIgnored private let folder: URL
    private(set) var devices: [MIDIHub.Device] = []
    private(set) var maps: [String: ControllerMap] = [:]
    /// The last thing a controller said, to show that it is heard.
    private(set) var heard: (device: String, control: Control, at: Date)?
    /// A function waiting for the control that will do it.
    private(set) var learning: Function?
    /// The guided setup: functions in order, and where it is.
    private(set) var guide: (device: String, steps: [Function], at: Int)?
    @ObservationIgnored private var learnSeen: [Control: [UInt16]] = [:]
    @ObservationIgnored private var learnDevice: String?
    /// Per deck: the jog wheel is touched, and how far it moved since.
    @ObservationIgnored private var touched: [Int: Double] = [:]
    @ObservationIgnored private var nudges: [Int: Task<Void, Never>] = [:]
    /// Decks whose jog is being turned while paused: a touch that lets go by itself.
    @ObservationIgnored private var searching: Set<Int> = []
    /// Buttons held down right now, to let go of when their controller is unplugged.
    @ObservationIgnored private var held: Set<Function> = []
    /// Values this class set last, to notice when the screen moved them.
    @ObservationIgnored private var lastSet: [Function: Double] = [:]
    @ObservationIgnored private var lights: [String: [Control: Bool]] = [:]
    @ObservationIgnored private var lastLights = 0.0

    init(model: AppModel, folder: URL) {
        self.model = model
        self.folder = folder
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url), let map = try? JSONDecoder().decode(ControllerMap.self, from: data) { maps[map.device] = map }
        }
    }

    func start() {
        let hub = MIDIHub()
        hub.onMessage = { [weak self] in self?.handle($0) }
        hub.onDevices = { [weak self] list in
            guard let self else { return }
            let new = list.filter { d in !self.devices.contains { $0.name == d.name } }
            let gone = self.devices.filter { d in !list.contains { $0.name == d.name } }
            // A controller unplugged with a button held lets go of it.
            for d in gone { release(d.name) }
            devices = list
            lights = [:]
            for d in new { model.tell(maps[d.name]?.bindings.isEmpty == false ? "\(d.name) is connected" : "\(d.name) is connected. Set it up in Settings › Controllers.", "pianokeys") }
        }
        self.hub = hub
        devices = hub.devices
    }

    // MARK: Links

    func map(_ device: String) -> ControllerMap { maps[device] ?? ControllerMap(device: device) }

    private func save(_ map: ControllerMap) {
        maps[map.device] = map
        lights[map.device] = nil
        guard !Harness.isActive || ProcessInfo.processInfo.environment["TSJOEN_HOME"] != nil else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = map.device.replacingOccurrences(of: "/", with: "-")
        if let data = try? JSONEncoder().encode(map) { try? data.write(to: folder.appending(path: "\(name).json"), options: .atomic) }
    }

    func unlink(_ function: Function, on device: String) {
        var m = map(device)
        m.bindings.removeAll { $0.function == function }
        save(m)
    }

    func setReversed(_ function: Function, on device: String, _ on: Bool) {
        var m = map(device)
        if let i = m.bindings.firstIndex(where: { $0.function == function }) { m.bindings[i].reversed = on }
        save(m)
    }

    func setJogSpeed(_ speed: Double, on device: String) {
        var m = map(device)
        m.jogSpeed = speed
        save(m)
    }

    func forget(_ device: String) {
        if learnDevice == device { (learning, learnDevice, learnSeen) = (nil, nil, [:]) }
        release(device)
        lights[device] = nil
        maps[device] = nil
        try? FileManager.default.removeItem(at: folder.appending(path: "\(device.replacingOccurrences(of: "/", with: "-")).json"))
    }

    // MARK: Learning

    /// Waits for the next control of `device` (any device when `nil`) to link it to `function`.
    func learn(_ function: Function?, on device: String? = nil) {
        learning = function
        learnDevice = device
        learnSeen = [:]
    }

    /// The guided setup for two decks and the mixer.
    func startGuide(for device: String) {
        var steps: [Function] = []
        for d in 0..<2 {
            steps += [.deck(.play, d), .deck(.cue, d), .deck(.sync, d)]
            steps += (0..<4).map { .deck(.hotCue, d, $0) }
            steps += [.deck(.loop, d), .deck(.fader, d), .deck(.tempo, d), .deck(.high, d), .deck(.mid, d), .deck(.low, d), .deck(.filter, d)]
            steps += [.deck(.headphoneCue, d), .deck(.jogTouch, d), .deck(.jog, d), .deck(.load, d)]
        }
        steps += [.global(.crossfader), .global(.master), .global(.headphones), .global(.browse), .global(.browsePress), .global(.mix)]
        guide = (device, steps, 0)
        learn(steps[0], on: device)
    }

    /// The control linked last in the guide, and when it was last heard: a fader that is still
    /// moving must not be linked to the next step too.
    @ObservationIgnored private var settling: (control: Control, device: String, at: ContinuousClock.Instant)?
    @ObservationIgnored private var stepping: Task<Void, Never>?

    func guideStep(_ by: Int) {
        stepping?.cancel()
        stepping = nil
        advance(by)
    }

    private func advance(_ by: Int) {
        guard var g = guide else { return }
        g.at += by
        guard g.steps.indices.contains(g.at) else {
            endGuide()
            return
        }
        guide = g
        learn(g.steps[g.at], on: g.device)
    }

    func endGuide() {
        stepping?.cancel()
        stepping = nil
        settling = nil
        guide = nil
        learn(nil)
    }

    /// What to do with the control, in words, for the setup.
    static func instruction(for f: Function) -> String {
        let deck = f.deck.map { "deck \(["A", "B", "C", "D"][$0 % 4])" }
        let on = deck.map { " on \($0)" } ?? ""
        let of = deck.map { " of \($0)" } ?? ""
        return switch f.kind {
        case .play: "Press Play\(on)"
        case .cue: "Press Cue\(on)"
        case .sync: "Press Sync\(on)"
        case .loop: "Press the loop button\(on)"
        case .hotCue: "Press hot cue pad \((f.index ?? 0) + 1)\(on)"
        case .fader: "Move the volume fader\(of) all the way up and down"
        case .tempo: "Move the tempo fader\(of) all the way up and down"
        case .high: "Turn the High knob\(of) from left to right"
        case .mid: "Turn the Mid knob\(of) from left to right"
        case .low: "Turn the Low knob\(of) from left to right"
        case .filter: "Turn the filter knob\(of) from left to right"
        case .headphoneCue: "Press the headphone button\(of)"
        case .jogTouch: "Touch the top of the jog wheel\(of)"
        case .jog: "Turn the jog wheel\(of) clockwise, by its side"
        case .load: "Press the button that loads a track\(on)"
        case .crossfader: "Move the crossfader from one side to the other"
        case .master: "Turn the master volume all the way"
        case .headphones: "Turn the headphone volume all the way"
        case .browse: "Turn the browse knob clockwise"
        case .browsePress: "Press the browse knob"
        case .mix: "Press the button you want for the Mix button"
        default: "Press or move the control for “\(f.name)”"
        }
    }

    private func capture(_ m: MIDIMessage, for f: Function, after before: (device: String, control: Control, at: Date)?) {
        if let d = learnDevice, d != m.device { return }
        // The fine half of a 14-bit control belongs to its coarse half, when that is a fader or knob
        // being learned or linked; otherwise it is a control of its own.
        if reader.isFineHalf(m) {
            let coarse = Control(channel: m.channel, kind: .control, number: m.number - 32)
            // Both halves come together; one that comes alone is a control of its own.
            let together = before.map { $0.device == m.device && $0.control == coarse && Date.now.timeIntervalSince($0.at) < 0.1 } == true
            if learnSeen[coarse] != nil || (together && map(m.device).binding(for: coarse)?.function.style == .absolute) { return }
        }
        let control = Control(m)
        if guide != nil, let s = settling, s.control == control, s.device == m.device {
            if s.at.duration(to: .now) < .milliseconds(400) {
                settling?.at = .now
                return
            }
            settling = nil
        }
        var seen = learnSeen[control, default: []]
        seen.append(m.value)
        learnSeen[control] = seen
        var link: ControlLink?
        switch f.style {
        case .button, .momentary:
            if m.pressed, m.kind == .note || m.kind == .control { link = ControlLink(control: control, function: f) }
        case .absolute:
            // A real move, not a nudge: a fair part of the way.
            if seen.count >= 3, let lo = seen.min(), let hi = seen.max(), Int(hi) - Int(lo) >= (m.kind == .pitchBend ? 2_500 : 20) {
                link = ControlLink(control: control, function: f)
            }
        case .relative:
            if m.kind == .control, seen.count >= 3 {
                link = ControlLink(control: control, function: f, turning: Reader.turning(fromClockwise: seen[0]))
            }
        }
        guard let link else { return }
        var map = map(m.device)
        map.bind(link)
        save(map)
        learnSeen = [:]
        if guide != nil {
            learning = nil
            settling = (control, m.device, .now)
            stepping = Task {
                // A moment to see that it worked.
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                advance(1)
            }
        } else {
            learning = nil
            model.tell("\(f.name) is \(control.name)", "pianokeys")
        }
    }

    // MARK: Playing

    #if !TSJOEN_NO_HARNESS
    /// For the test driver: a message as if a controller sent it.
    func receive(_ m: MIDIMessage) { handle(m) }
    #endif

    private func handle(_ m: MIDIMessage) {
        let before = heard
        heard = (m.device, Control(m), .now)
        // While learning, the controller being set up is listened to; others keep playing.
        if let f = learning, learnDevice == nil || learnDevice == m.device {
            capture(m, for: f, after: before)
            return
        }
        if guide != nil, let s = settling, s.control == Control(m), s.device == m.device {
            settling?.at = .now
            return
        }
        guard let map = maps[m.device] else { return }
        if reader.isFineHalf(m), map.binding(for: Control(m)) == nil {
            // Completes a 14-bit value of the coarse control.
            let coarse = Control(channel: m.channel, kind: .control, number: m.number - 32)
            if let b = map.binding(for: coarse), b.function.style == .absolute, b.function.deck.map({ $0 < 2 || model.showsFour }) ?? true {
                setAbsolute(b, reader.position(m, isFine: true))
            }
            return
        }
        guard let b = map.binding(for: Control(m)) else { return }
        // Decks C and D only play while they can be seen.
        if let i = b.function.deck, i >= 2, !model.showsFour { return }
        switch b.function.style {
        case .button: if m.pressed { press(b.function) }
        case .momentary: hold(b.function, m.pressed)
        case .absolute: setAbsolute(b, reader.position(m))
        case .relative: turn(b.function, Reader.steps(m.value, b.turning ?? .twosComplement), jogSpeed: map.jogSpeed)
        }
    }

    private func deck(_ f: Function) -> Deck? { f.deck.flatMap { model.allDecks.indices.contains($0) ? model.allDecks[$0] : nil } }

    private func press(_ f: Function) {
        let d = deck(f)
        switch f.kind {
        case .play: d?.togglePlay()
        case .sync: d?.toggleSync()
        case .loop: d?.toggleLoop()
        case .loopHalf: d?.scaleLoop(0.5)
        case .loopDouble: d?.scaleLoop(2)
        case .hotCue: d?.hotCue(f.index ?? 0, quantize: model.quantize, library: model.library)
        case .jumpBack: d?.jump(-4)
        case .jumpForward: d?.jump(4)
        case .headphoneCue: d?.pfl.toggle()
        case .keylock: d?.keylock.toggle()
        case .voice: d?.toggleVoice()
        case .music: d?.toggleMusic()
        case .slip: d?.slip.toggle()
        case .load: if let d, let t = model.browser.selected { model.load(t, on: d) }
        case .browsePress: if let t = model.browser.selected { model.load(t, on: model.freeDeck) }
        case .mix: model.mixer.toggle()
        case .automix: model.assistant.isAutomixing.toggle()
        case .record: model.toggleRecording()
        case .effect:
            let i = f.index ?? 0
            if model.effects.indices.contains(i / 3) { model.effects[i / 3][i % 3].isOn.toggle() }
        default: break
        }
    }

    private func hold(_ f: Function, _ down: Bool) {
        if down { held.insert(f) } else { held.remove(f) }
        let d = deck(f)
        switch f.kind {
        case .cue: d?.cue(down)
        case .nudgeBack: d?.bend(down ? -0.03 : 0, from: "controller")
        case .nudgeForward: d?.bend(down ? 0.03 : 0, from: "controller")
        case .samplerPad: model.sampler.press(f.index ?? 0, down)
        case .jogTouch:
            guard let d else { return }
            if down {
                if searching.remove(d.index) != nil { nudges[d.index]?.cancel() }
                touched[d.index] = 0
                d.scratch(0)
            } else if touched.removeValue(forKey: d.index) != nil {
                d.scratch(nil)
            }
        default: break
        }
    }

    /// The setting a fader or knob moves, from 0 to 1.
    private func current(_ f: Function) -> Double? {
        let d = deck(f)
        let knob = { (v: Float) in Double(v + 1) / 2 }
        return switch f.kind {
        case .fader: d.map { Double($0.fader) }
        case .trim: d.map { Double($0.trim + 12) / 24 }
        case .low: d.map { knob($0.low) }
        case .mid: d.map { knob($0.mid) }
        case .high: d.map { knob($0.high) }
        case .filter: d.map { knob($0.filter) }
        case .tempo: d.map { Double(($0.tempo - 1) / $0.tempoRange + 1) / 2 }
        case .crossfader: Double(model.crossfader)
        case .master: Double(model.master / 1.5)
        case .headphones: Double(model.headphones / 1.5)
        case .cueMix: Double(model.cueMix)
        case .effectAmount: model.effects.indices.contains((f.index ?? 0) / 3) ? Double(model.effects[(f.index ?? 0) / 3][(f.index ?? 0) % 3].amount) : nil
        default: nil
        }
    }

    private func setAbsolute(_ b: ControlLink, _ raw: Double) {
        let f = b.function
        let p = b.reversed ? 1 - raw : raw
        guard let now = current(f) else { return }
        if let mine = lastSet[f], abs(mine - now) > 0.002 { reader.release(f) }
        guard reader.takeOver(f, at: p, current: now) else { return }
        lastSet[f] = p
        let d = deck(f)
        // Knobs with a middle snap to it, like hardware with a detent.
        let knob = { (v: Double) -> Float in abs(v - 0.5) < 0.02 ? 0 : Float(v * 2 - 1) }
        switch f.kind {
        case .fader: d?.fader = Float(p)
        case .trim: d?.trim = Float(p * 24 - 12)
        case .low: d?.low = knob(p)
        case .mid: d?.mid = knob(p)
        case .high: d?.high = knob(p)
        case .filter: d?.filter = knob(p)
        // As on screen: only a deck that follows another one keeps its tempo.
        case .tempo: if let d, !(d.isSynced && !d.isLeader) { d.tempo = 1 + Float(p * 2 - 1) * d.tempoRange }
        case .crossfader: model.crossfader = Float(p)
        case .master: model.master = Float(p * 1.5)
        case .headphones: model.headphones = Float(p * 1.5)
        case .cueMix: model.cueMix = Float(p)
        case .effectAmount:
            let i = f.index ?? 0
            if model.effects.indices.contains(i / 3) { model.effects[i / 3][i % 3].amount = Float(p) }
        default: break
        }
        if let set = current(f) { lastSet[f] = set }
    }

    private func turn(_ f: Function, _ steps: Int, jogSpeed: Double) {
        switch f.kind {
        case .browse: model.browser.move(steps)
        case .jog:
            guard let d = deck(f), steps != 0 else { return }
            if touched[d.index] == nil, !d.isPlaying {
                // Turning the jog of a paused deck searches through the track, as a hand on the record would.
                touched[d.index] = 0
                searching.insert(d.index)
                d.scratch(0)
            }
            if searching.contains(d.index) {
                nudges[d.index]?.cancel()
                nudges[d.index] = Task {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, searching.remove(d.index) != nil, touched.removeValue(forKey: d.index) != nil else { return }
                    d.scratch(nil)
                }
            }
            if let moved = touched[d.index] {
                // A hand on the record: it goes where the hand takes it.
                let next = moved + Double(steps) * jogSpeed * d.sampleRate
                touched[d.index] = next
                d.scratch(next)
            } else {
                // A push on the side: a little faster or slower for a moment.
                d.bend(max(-0.08, min(0.08, Double(steps) * 0.008)), from: "jog")
                nudges[d.index]?.cancel()
                nudges[d.index] = Task {
                    try? await Task.sleep(for: .milliseconds(90))
                    guard !Task.isCancelled else { return }
                    d.bend(0, from: "jog")
                }
            }
        default: break
        }
    }

    /// Lets go of everything a controller holds: cue, nudges, a hand on the jog.
    private func release(_ device: String) {
        for b in maps[device]?.bindings ?? [] {
            switch b.function.kind {
            case .cue, .nudgeBack, .nudgeForward, .samplerPad, .jogTouch: if held.contains(b.function) { hold(b.function, false) }
            case .jog:
                guard let d = deck(b.function) else { continue }
                nudges[d.index]?.cancel()
                if searching.remove(d.index) != nil, touched.removeValue(forKey: d.index) != nil { d.scratch(nil) }
            default: continue
            }
        }
    }

    // MARK: Lights

    /// Whether the light of a function is on, if it has one.
    private func lit(_ f: Function) -> Bool? {
        let d = deck(f)
        return switch f.kind {
        case .play: d?.isPlaying
        case .sync: d?.isSynced
        case .loop: d?.isLooping
        case .hotCue: d.map { $0.hotCues.indices.contains(f.index ?? 0) && $0.hotCues[f.index ?? 0] != nil }
        case .headphoneCue: d?.pfl
        case .keylock: d?.keylock
        case .voice: d.map { $0.voice && $0.hasVoice }
        case .music: d?.music
        case .slip: d?.slip
        case .mix: model.mixer.active != nil
        case .automix: model.assistant.isAutomixing
        case .record: model.isRecording
        case .effect: model.effects.indices.contains((f.index ?? 0) / 3) ? model.effects[(f.index ?? 0) / 3][(f.index ?? 0) % 3].isOn : nil
        case .samplerPad: model.sampler.pads.indices.contains(f.index ?? 0) ? model.sampler.pads[f.index ?? 0] != nil : nil
        default: nil
        }
    }

    /// Sends lights that changed, ten times a second.
    func update(_ time: Double) {
        guard time - lastLights > 0.1, let hub else { return }
        lastLights = time
        for device in devices.map(\.name) {
            guard let map = maps[device] else { continue }
            var shown = lights[device] ?? [:]
            for b in map.bindings where b.control.kind != .pitchBend {
                guard let on = lit(b.function), shown[b.control] != on else { continue }
                shown[b.control] = on
                hub.light(device, b.control, on)
            }
            lights[device] = shown
        }
    }
}
