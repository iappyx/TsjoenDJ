import AppKit
import SwiftUI
import TsjoenDesign

struct SamplerBar: View {
    @Bindable var sampler: SamplerModel
    static let keys = ["Z", "X", "C", "V", "B", "N", "M", ","]

    var body: some View {
        Card {
            HStack(spacing: 10) {
                banks
                Ink.hairline.frame(width: 1, height: 80)
                VStack(spacing: 6) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 7) { ForEach(0..<8, id: \.self) { SamplePad(sampler: sampler, index: row * 8 + $0) } }
                    }
                }
                Ink.hairline.frame(width: 1, height: 80)
                VStack(spacing: 6) {
                    Menu {
                        ForEach([1, 2, 4, 8] as [Float], id: \.self) { b in Button("Last \(Int(b)) \(b == 1 ? "beat" : "beats")") { sampler.grab(b) } }
                    } label: {
                        Label("GRAB", systemImage: "scissors").font(.system(size: 11, weight: .bold)).frame(maxWidth: .infinity).frame(height: 36)
                    } primaryAction: {
                        sampler.grab(4)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.visible)
                    .background(LitShape(on: false, held: false, tint: .white))
                    .hint("Grab: put the last 4 beats of the mix on an empty pad, as a loop in time. Hold for 1, 2 or 8 beats.")
                    LitButton("Stop all samples", icon: "stop.fill", on: false, tint: .white, height: 36, hint: "Stop every pad that is playing", press: { sampler.stopAll() })
                }
                .frame(width: 84)
                Knob(
                    "LEVEL", value: $sampler.level, in: 0...1.5, neutral: 0.8, tint: .white, size: 34,
                    hint: "Sampler volume: how loud all pads play. Double-click for the usual level."
                ) { "\(Int($0 * 100))" }
                .frame(width: 44)
            }
            .padding(.horizontal, Space.medium)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 112)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sampler")
    }

    private var banks: some View {
        VStack(spacing: 5) {
            Text("BANK").font(Type.label).foregroundStyle(Ink.faint)
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(0..<2, id: \.self) { col in
                            let b = row * 2 + col
                            let name = SamplerModel.bankNames[b]
                            LitButton(
                                "Bank \(name)", text: name, on: sampler.bank == b, tint: CueInk.colors[b * 2], height: 26,
                                hint: sampler.bank == b ? "Bank \(name) is on the pads now" : "Put bank \(name) on the pads: another 16 sounds"
                            ) { sampler.bank = b }
                                .frame(width: 30)
                        }
                    }
                }
            }
        }
    }
}

// Stack: also on the Stack layout, under the loops.
struct SamplePad: View {
    let sampler: SamplerModel
    let index: Int
    @State private var isTargeted = false

    var body: some View {
        let pad = sampler.pads[index]
        let tint = CueInk.colors[index % CueInk.colors.count]
        Pad(
            pad.map { "\($0.name), \($0.mode.rawValue.lowercased())" } ?? "Empty sample pad \(index + 1)", title: pad?.name ?? "Drop a sound", subtitle: SamplerBar.keys.indices.contains(index) ? SamplerBar.keys[index] : nil,
            on: sampler.playing & (1 << index) != 0, filled: pad != nil, tint: tint, hint: hint(pad),
            press: { sampler.press(index, true) }, release: { sampler.press(index, false) }
        )
        .frame(height: 44)
        .overlay { if isTargeted { RoundedRectangle(cornerRadius: Space.control, style: .continuous).strokeBorder(.white, lineWidth: 2) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            Task { await sampler.load(url, on: index) }
            return true
        } isTargeted: { isTargeted = $0 }
        .contextMenu {
            if let pad {
                Picker("Mode", selection: Binding(get: { pad.mode }, set: { mode in sampler.set(index) { $0.mode = mode } })) { ForEach(SamplerModel.PadSound.Mode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.inline)
                Picker("Volume", selection: Binding(get: { pad.gain }, set: { gain in sampler.set(index) { $0.gain = gain } })) { ForEach([6, 3, 0, -3, -6, -12] as [Float], id: \.self) { Text($0 == 0 ? "Normal" : String(format: "%+.0f dB", $0)).tag($0) } }
                Divider()
            }
            Button("Choose a Sound…") { choose() }
            if pad != nil { Button("Empty This Pad", role: .destructive) { sampler.clear(index) } }
            Divider()
            Button("Restore the Built-in Sounds…") { confirmRestore() }
        }
    }

    private func hint(_ pad: SamplerModel.PadSound?) -> String {
        let keys = SamplerBar.keys
        let key = keys.indices.contains(index) ? " Key \(keys[index] == "," ? "comma" : keys[index])." : ""
        guard let pad else { return "Empty pad. Drop a sound file here, or right-click to choose one." }
        let play =
            switch pad.mode {
            case .oneShot: "plays once; press again to start over."
            case .hold: "plays while you hold the pad."
            case .loop: "loops until you press again."
            }
        return "\(pad.name): \(play)\(key) Right-click for mode and volume."
    }

    /// The built-in sounds go on pads 1 to 8 of bank A, over what is there.
    private func confirmRestore() {
        let taken = sampler.banks[0].prefix(8).compactMap { $0 }.count
        if taken > 0 {
            let alert = NSAlert()
            alert.messageText = "Put the built-in sounds back on pads 1 to 8 of bank A?"
            alert.informativeText = "The \(taken == 1 ? "sound" : "\(taken) sounds") on those pads now will be replaced."
            alert.addButton(withTitle: "Restore")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        sampler.fillWithBuiltIn()
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        if panel.runModal() == .OK, let url = panel.url { Task { await sampler.load(url, on: index) } }
    }
}
