import SwiftUI
import TsjoenDesign

/// Settings ▸ Controllers: what each control does, and setting a controller up.
struct ControllerSettings: View {
    @Bindable var controllers: Controllers
    @State private var device: String?
    @State private var showsGuide = false
    @State private var forgetting: String?

    private var chosen: String? { device ?? controllers.devices.first?.name ?? controllers.maps.keys.sorted().first }

    var body: some View {
        Form {
            Section {
                if controllers.devices.isEmpty {
                    Text("No controller is connected. Plug in a MIDI controller and it shows up here.").foregroundStyle(.secondary)
                }
                ForEach(controllers.devices) { d in
                    LabeledContent {
                        HStack {
                            Text("\(controllers.map(d.name).bindings.count) links").foregroundStyle(.secondary)
                            Button("Set Up…") {
                                device = d.name
                                controllers.startGuide(for: d.name)
                                showsGuide = true
                            }
                        }
                    } label: {
                        // Redrawn twice a second, so the dot goes out when the controller goes quiet.
                        TimelineView(.periodic(from: .now, by: 0.5)) { t in
                            HStack(spacing: 6) {
                                Image(systemName: "pianokeys")
                                Text(d.name)
                                if let h = controllers.heard, h.device == d.name, t.date.timeIntervalSince(h.at) < 2 {
                                    Circle().fill(Color.green).frame(width: 7, height: 7).help("It is talking")
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("Connected")
            } footer: {
                Note("Any controller that speaks MIDI works. Set Up asks you to press or move each control once; you can skip what your controller does not have.")
            }
            if let name = chosen {
                links(name)
            }
        }
        .formStyle(.grouped)
        .frame(height: 520)
        .sheet(isPresented: $showsGuide, onDismiss: { controllers.endGuide() }) {
            ControllerGuide(controllers: controllers) { showsGuide = false }.systemHints()
        }
        // The last step ends the guide by itself.
        .onChange(of: controllers.guide == nil) { if controllers.guide == nil { showsGuide = false } }
        // A Learn left waiting would keep taking the controller's messages.
        .onDisappear { if controllers.guide == nil { controllers.learn(nil) } }
    }

    private static let groups: [(String, [Function])] = {
        func deck(_ d: Int) -> [Function] {
            [.deck(.play, d), .deck(.cue, d), .deck(.sync, d), .deck(.loop, d), .deck(.loopHalf, d), .deck(.loopDouble, d)]
                + (0..<8).map { .deck(.hotCue, d, $0) }
                + [.deck(.jumpBack, d), .deck(.jumpForward, d), .deck(.nudgeBack, d), .deck(.nudgeForward, d), .deck(.jogTouch, d), .deck(.jog, d)]
                + [.deck(.tempo, d), .deck(.fader, d), .deck(.trim, d), .deck(.high, d), .deck(.mid, d), .deck(.low, d), .deck(.filter, d)]
                + [.deck(.headphoneCue, d), .deck(.keylock, d), .deck(.voice, d), .deck(.music, d), .deck(.slip, d), .deck(.load, d)]
        }
        return [
            ("Deck A", deck(0)), ("Deck B", deck(1)),
            ("Mixer and library", [.global(.crossfader), .global(.master), .global(.headphones), .global(.cueMix), .global(.browse), .global(.browsePress), .global(.mix), .global(.automix), .global(.record)]),
            ("Effects", (0..<6).flatMap { [Function.global(.effect, $0), .global(.effectAmount, $0)] }),
            ("Sampler", (0..<16).map { .global(.samplerPad, $0) }),
            ("Deck C", deck(2)), ("Deck D", deck(3)),
        ]
    }()

    @ViewBuilder private func links(_ name: String) -> some View {
        let map = controllers.map(name)
        if controllers.maps.count > 1 || controllers.devices.count > 1 {
            Section {
                Picker("Controller", selection: Binding(get: { name }, set: { device = $0 })) {
                    ForEach(Array(Set(controllers.maps.keys).union(controllers.devices.map(\.name))).sorted(), id: \.self) { Text($0).tag($0) }
                }
            }
        }
        Section {
            LabeledContent("Jog wheel speed") {
                Slider(value: Binding(get: { map.jogSpeed }, set: { controllers.setJogSpeed($0, on: name) }), in: 0.003...0.04).frame(width: 200)
            }
        } footer: {
            Note("How far the record moves for a turn of the jog wheel. Faster if scratching feels slow.")
        }
        ForEach(Self.groups, id: \.0) { title, functions in
            Section(title) {
                ForEach(functions) { f in row(f, map.bindings.first { $0.function == f }, name) }
            }
        }
        Section {
            Button("Forget \(name)…", role: .destructive) { forgetting = name }
                .confirmationDialog("Forget all \(map.bindings.count) links of \(name)?", isPresented: Binding(get: { forgetting == name }, set: { if !$0 { forgetting = nil } })) {
                    Button("Forget \(name)", role: .destructive) {
                        controllers.forget(name)
                        // A controller that is not connected leaves the list with its links.
                        if !controllers.devices.contains(where: { $0.name == name }) { device = nil }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("You would have to link its controls again.")
                }
        }
    }

    private func row(_ f: Function, _ link: ControlLink?, _ device: String) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                if controllers.learning == f, controllers.guide == nil {
                    Text("Press or move it now…").foregroundStyle(DeckInk.decks[0].accent)
                    Button("Cancel") { controllers.learn(nil) }
                } else {
                    Text(link?.control.name ?? "Not linked").foregroundStyle(link == nil ? .tertiary : .secondary).monospacedDigit()
                    Button("Learn") { controllers.learn(f, on: device) }
                }
            }
        } label: {
            Text(f.shortName)
        }
        .contextMenu {
            if link != nil {
                if f.style == .absolute {
                    Toggle("Turn the Other Way Round", isOn: Binding(get: { link?.reversed ?? false }, set: { controllers.setReversed(f, on: device, $0) }))
                }
                Button("Remove Link", role: .destructive) { controllers.unlink(f, on: device) }
            }
        }
    }
}

/// Step by step through the controls of a controller.
struct ControllerGuide: View {
    let controllers: Controllers
    let done: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            if let g = controllers.guide {
                let f = g.steps[g.at]
                let linked = controllers.map(g.device).bindings.first { $0.function == f }
                Text("Setting up \(g.device)").font(.headline).foregroundStyle(.secondary)
                ProgressView(value: Double(g.at), total: Double(g.steps.count)).frame(width: 320)
                Image(systemName: icon(f)).font(.system(size: 44, weight: .light))
                    .foregroundStyle(linked == nil || controllers.learning == f ? DeckInk.decks[f.deck.map { $0 % 2 } ?? 0].accent : .green)
                    .contentTransition(.symbolEffect(.replace))
                Text(Controllers.instruction(for: f)).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                // Redrawn a few times a second, so "Hearing" goes once the controller is quiet.
                TimelineView(.periodic(from: .now, by: 0.25)) { t in
                    Group {
                        if controllers.learning == nil, let linked {
                            Label("\(linked.control.name)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if let h = controllers.heard, h.device == g.device, t.date.timeIntervalSince(h.at) < 1.5 {
                            Text("Hearing \(h.control.name)").foregroundStyle(.secondary)
                        } else if let linked {
                            Text("Now \(linked.control.name). Press or move it to change, or Skip.").foregroundStyle(.secondary)
                        } else {
                            Text("Step \(g.at + 1) of \(g.steps.count)").foregroundStyle(.tertiary)
                        }
                    }
                }
                .font(.callout).monospacedDigit()
                HStack {
                    Button("Back") { controllers.guideStep(-1) }.disabled(g.at == 0)
                    Spacer()
                    Button("Skip") { controllers.guideStep(1) }
                    Button("Done") {
                        controllers.endGuide()
                        done()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(28)
        .frame(width: 520, height: 380)
    }

    private func icon(_ f: Function) -> String {
        switch f.style {
        case .absolute: f.kind == .crossfader ? "slider.horizontal.3" : "slider.vertical.3"
        case .relative: "dial.medium"
        case .button, .momentary: f.kind == .jogTouch ? "hand.point.up.left" : "button.programmable"
        }
    }
}
