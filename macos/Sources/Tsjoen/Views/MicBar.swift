import SwiftUI
import TsjoenDesign

/// The microphone: on and off, how it sounds, and talkover.
struct MicBar: View {
    let model: AppModel
    @Bindable var mic: Microphone

    var body: some View {
        Card(tint: mic.isOn ? Ink.record : nil) {
            HStack(spacing: 14) {
                LitButton(mic.isOn ? "Switch the microphone off" : "Switch the microphone on", icon: mic.isOn ? "mic.fill" : "mic.slash", text: mic.isOn ? "ON AIR" : "MIC", on: mic.isOn, tint: Ink.record, height: 42,
                    hint: mic.isOn ? "The microphone is on air. Click to switch it off." : "Switch the microphone on: your voice goes into the mix."
                ) {
                    mic.toggle()
                }
                .frame(width: 98)
                meter
                Ink.hairline.frame(width: 1, height: 38)
                Knob(
                    "GAIN", value: $mic.gain, in: -24...24, neutral: 0, tint: .white, size: 34,
                    hint: "Mic gain: how loud your voice comes in. Double-click for 0 dB."
                ) { String(format: "%+.0f dB", $0) }
                .frame(width: 44)
                Knob(
                    "LOW", value: $mic.low, in: -1...1, neutral: 0, tint: Ink.record, size: 34,
                    hint: "Mic low: more or less bass in your voice. Double-click to reset."
                ) { "\(Int($0 * 100))" }
                .frame(width: 44)
                Knob(
                    "HIGH", value: $mic.high, in: -1...1, neutral: 0, tint: Ink.record, size: 34,
                    hint: "Mic high: more or less brightness and air in your voice. Double-click to reset."
                ) { "\(Int($0 * 100))" }
                .frame(width: 44)
                Ink.hairline.frame(width: 1, height: 38)
                Knob(
                    "ECHO", value: $mic.echo, in: 0...1, neutral: 0, tint: Ink.record, size: 34,
                    hint: "Echo on your voice, in time with the music. Double-click for none."
                ) { "\(Int($0 * 100))" }
                .frame(width: 44)
                Knob(
                    "REVERB", value: $mic.reverb, in: 0...1, neutral: 0, tint: Ink.record, size: 34,
                    hint: "Reverb on your voice, as if in a bigger room. Double-click for none."
                ) { "\(Int($0 * 100))" }
                .frame(width: 50)
                Ink.hairline.frame(width: 1, height: 38)
                LitButton("Talkover: the music goes down while you speak", text: "TALKOVER", on: mic.talkover, tint: Ink.warning, height: 30,
                    hint: mic.talkover
                        ? "Talkover is on: the music goes down while you speak\(mic.isOn ? "" : ", once the microphone is on"). Click to switch it off."
                        : "Talkover: the music goes down by itself while you speak into the microphone."
                ) {
                    mic.talkover.toggle()
                }
                .frame(width: 92)
                Knob(
                    "DEPTH", value: $mic.depth, in: -24...0, neutral: -12, tint: Ink.warning, size: 34,
                    hint: "Talkover depth: how far the music goes down while you speak. Double-click for -12 dB."
                ) { String(format: "%.0f dB", $0) }
                .frame(width: 44)
                Text(mic.ducking < -1 ? String(format: "Music %.0f dB", mic.ducking) : " ")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundStyle(Ink.warning)
                    .frame(width: 84, alignment: .leading)
                    .hint(mic.ducking < -1 ? "How far talkover has the music down right now" : nil)
                Spacer(minLength: 0)
                inputMenu
            }
            .padding(.horizontal, Space.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 66)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Microphone")
    }

    /// Twelve segments, green to red, so it reads from across the booth. Drawn by Metal from the
    /// engine's snapshot, so the level never makes the bar itself redraw.
    private var meter: some View {
        Meter(model: model, source: .mic(segments: 12), tint: Ink.rgb(0x58D68D))
            .frame(width: 12 * 5 + 11 * 2, height: 20)
            .hint("How loud your voice comes in")
            .accessibilityLabel("Microphone level")
    }

    private var inputMenu: some View {
        Menu {
            Toggle("System default", isOn: Binding(get: { mic.input == nil }, set: { _ in mic.input = nil }))
            ForEach(model.devices.filter { $0.inputs > 0 }, id: \.uid) { d in
                Toggle(d.name, isOn: Binding(get: { mic.input == d.uid }, set: { _ in mic.input = d.uid }))
            }
        } label: {
            Label(model.output?.mic.isEmpty == false ? model.output?.mic ?? "" : inputName, systemImage: "mic")
                .font(.system(size: 12, weight: .medium)).lineLimit(1)
        }
        .menuStyle(.button).buttonStyle(PanelButtonStyle()).fixedSize()
        .hint("Which microphone to use: pick an input device")
    }

    private var inputName: String {
        model.devices.first { $0.uid == mic.input }?.name ?? "Default input"
    }
}
