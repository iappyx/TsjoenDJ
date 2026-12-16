import SwiftUI
import TsjoenDesign

struct TopBar: View {
    @Bindable var model: AppModel
    @AppStorage("showsEffects") private var showsEffects = true
    @AppStorage("showsSampler") private var showsSampler = false
    @AppStorage("layout") private var layout = Layout.standard
    /// The bars as they really are: Prep has none, Performance always has both.
    private var effectsShown: Bool { layout == .performance || showsEffects && layout != .prep && layout != .stack }
    private var samplerShown: Bool { layout == .performance || showsSampler && layout != .prep && layout != .stack }
    private var barsFollowLayout: Bool { layout != .standard }
    @AppStorage("showsMic") private var showsMic = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
    }

    /// The compact bar has icons without words, for small windows and gig mode.
    private func bar(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Text("Tsjoen DJ")
                .fixedSize()
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Ink.dim)
                .padding(.leading, 86)
            activity(compact: compact)
            Spacer()
            if model.gig.isOn { HealthView(model: model).fixedSize().transition(.opacity) }
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button { model.gig.isOn.toggle() } label: {
                        title("Gig", model.gig.isOn ? "shield.lefthalf.filled" : "shield", compact).foregroundStyle(model.gig.isOn ? Color.green : Ink.text)
                    }
                    .hint("Gig mode: stay awake, stop background work, and never let the music end")
                    .placed("Gig")
                    .accessibilityAddTraits(model.gig.isOn ? .isSelected : [])

                    Button { model.toggleFour() } label: {
                        title(model.showsFour ? "4 Decks" : "2 Decks", model.showsFour ? "square.grid.2x2.fill" : "rectangle.split.2x1.fill", compact)
                    }
                    .hint("Switch between two and four decks")
                    .placed("Decks")

                    Button { showsEffects.toggle() } label: {
                        title("Effects", "sparkles", compact).foregroundStyle(effectsShown ? Ink.text : Ink.faint)
                    }
                    .disabled(barsFollowLayout)
                    .hint(barsFollowLayout ? "The \(layout.rawValue) layout decides whether the effects show" : "Show or hide the effects: echo, reverb, filter and more")
                    .placed("Effects")
                    .accessibilityAddTraits(effectsShown ? .isSelected : [])

                    Button { showsMic.toggle() } label: {
                        title("Mic", model.mic.isOn ? "mic.fill" : "mic", compact)
                            .foregroundStyle(model.mic.isOn ? Ink.record : showsMic ? Ink.text : Ink.faint)
                    }
                    .hint("Show or hide the microphone controls. This does not switch the microphone on.")
                    .placed("Mic")
                    .accessibilityAddTraits(showsMic ? .isSelected : [])

                    Button { showsSampler.toggle() } label: {
                        title("Sampler", "square.grid.4x3.fill", compact).foregroundStyle(samplerShown ? Ink.text : Ink.faint)
                    }
                    .disabled(barsFollowLayout)
                    .hint(barsFollowLayout ? "The \(layout.rawValue) layout decides whether the sampler shows" : "Show or hide the sampler: pads that play short sounds")
                    .placed("Sampler")
                    .accessibilityAddTraits(samplerShown ? .isSelected : [])

                    if model.preferences.sendsClock {
                        let clock = model.midiClock
                        Button { model.pressClock(now: NSEvent.modifierFlags.contains(.shift)) } label: {
                            title(clock.startsAt != nil ? "Clock…" : "Clock", "timer", compact)
                                .foregroundStyle(clock.isRunning ? Ink.text : clock.startsAt != nil ? Ink.warning : Ink.faint)
                        }
                        .hint(clock.isRunning ? "The gear on the MIDI clock plays. Click to stop it."
                            : clock.startsAt != nil ? "The gear starts on the next phrase. Click to call it off."
                            : "Start the gear on the MIDI clock on the next phrase of the leading deck; ⇧-click to start it at once.")
                        .placed("Clock")
                        .accessibilityAddTraits(clock.isRunning ? .isSelected : [])
                    }

                    Button { model.quantize.toggle() } label: {
                        title("Quantize", "metronome", compact)
                            .foregroundStyle(model.quantize ? Ink.text : Ink.faint)
                    }
                    .hint(model.quantize ? "Quantize is on: cues, loops and jumps snap to the nearest beat. Click to switch it off." : "Quantize is off: cues, loops and jumps happen exactly when you click. Click to snap them to the beat.")
                    .placed("Quantize")
                    .accessibilityAddTraits(model.quantize ? .isSelected : [])

                    Button { model.toggleRecording() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "record.circle.fill")
                                .foregroundStyle(Ink.record)
                                .symbolEffect(.pulse, isActive: model.isRecording)
                            if !compact || model.isRecording { Text(!model.isRecording ? "Record" : clockText(model.recordedSeconds)).monospacedDigit() }
                        }
                    }
                    .hint("Record what the audience hears to a file")
                    .placed("Record")
                    .accessibilityLabel(model.isRecording ? "Stop recording" : "Record")

                    OutputMenu(model: model)

                    Button { model.isPaletteOpen = true } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                            if !compact { KeyHint("⌘K") }
                        }
                    }
                    .hint("Find a track or an action")
                    .accessibilityLabel("Open command palette")

                    Button { model.openSettings?() } label: { Label("Settings", systemImage: "gearshape").labelStyle(.iconOnly) }
                        .hint("Settings")
                }
                .buttonStyle(PanelButtonStyle())
                .fixedSize()
            }
        }
        .padding(.trailing, Space.medium)
    }

    @ViewBuilder private func title(_ text: String, _ icon: String, _ compact: Bool) -> some View {
        if compact { Label(text, systemImage: icon).labelStyle(.iconOnly) } else { Label(text, systemImage: icon).labelStyle(.titleAndIcon) }
    }

    /// In the compact bar only the spinner shows; the words are in its hint.
    @ViewBuilder private func activity(compact: Bool) -> some View {
        if let importing = model.importing {
            status(importing.total > 0 ? "Adding \(importing.done) of \(importing.total)" : "Adding music", compact: compact, "Music is being added to your library. You can keep playing meanwhile.")
        } else if model.analyzing > 0, !model.gig.isOn {
            // Gig mode holds the analysis back, so nothing is going on.
            status(
                "Analysing, \(model.analyzing.formatted()) \(model.analyzing == 1 ? "track" : "tracks") to go", compact: compact,
                "Finding tempo, beats, key and loudness of new tracks, in the background. You can keep playing.")
        } else if !model.isConnected {
            status("Starting the audio engine", compact: compact, "The part that makes the sound is starting. This takes a moment.")
        }
    }

    private func status(_ text: String, compact: Bool, _ hint: String) -> some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            if !compact { Text(text).font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.dim).lineLimit(1) }
        }
        .padding(.leading, 8)
        .hint(compact ? "\(text). \(hint)" : hint)
        .transition(.opacity)
    }
}

func clockText(_ seconds: Int) -> String {
    let s = max(seconds, 0)
    return s >= 3600
        ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

struct OutputMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Section("Output") {
                Toggle("System default", isOn: choice(nil))
                ForEach(model.outputs, id: \.uid) { Toggle($0.name, isOn: choice($0.uid)) }
            }
            Section("Buffer") {
                ForEach(AppModel.buffers, id: \.self) { frames in
                    Toggle(model.bufferName(frames), isOn: Binding(get: { model.bufferFrames == frames }, set: { _ in model.useOutput(model.outputUid, buffer: frames) }))
                }
            }
            Section("Headphones") {
                Toggle("Same device as the mix", isOn: phones(nil))
                ForEach(model.phonesDevices, id: \.uid) { Toggle($0.name, isOn: phones($0.uid)) }
            }
            Section("Without a second device") {
                Toggle("Split cue: cue left, master right", isOn: Binding(get: { model.splitCueActive }, set: { model.splitCue = $0 }))
                    .disabled(!model.canSplitCue)
                if !model.canSplitCue { Text(model.phonesUid != nil ? "Not needed with a headphones device" : "Not needed: this device has its own headphone outputs") }
                if let o = model.output, o.channels >= 4, o.phones.isEmpty { Text("Headphones play on outputs 3 and 4") }
            }
            Section("Engine") {
                Text("Load \((model.load * 100).wholeOrZero) %")
                Text(model.dropouts == 0 ? "No dropouts" : "\(model.dropouts) dropouts")
            }
        } label: {
            Label(
                model.output.map { $0.name.isEmpty ? "No output" : $0.name } ?? "…",
                systemImage: model.output?.name.isEmpty == false && model.output?.fallback == false ? "hifispeaker.fill" : "speaker.slash.fill"
            )
            .labelStyle(.titleAndIcon)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .fixedSize()
        .hint("Where the sound goes, and the headphones")
    }

    private func choice(_ uid: String?) -> Binding<Bool> {
        Binding(get: { model.outputUid == uid }, set: { _ in model.useOutput(uid) })
    }

    private func phones(_ uid: String?) -> Binding<Bool> {
        Binding(get: { model.phonesUid == uid }, set: { _ in model.usePhones(uid) })
    }
}
