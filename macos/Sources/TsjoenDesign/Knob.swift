import SwiftUI

/// A rotary control. Drag up and down, scroll, or double-click to reset. Shift is fine.
public struct Knob: View {
    let label: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let neutral: Float
    let tint: Color
    let size: CGFloat
    let format: (Float) -> String
    let hint: String?
    @State private var active = false
    @State private var hovering = false
    /// Where the hand is, including the pull of the detent.
    @State private var raw: Float = 0

    public init(
        _ label: String, value: Binding<Float>, in range: ClosedRange<Float> = 0...1, neutral: Float, tint: Color,
        size: CGFloat = 36, hint: String? = nil, format: @escaping (Float) -> String
    ) {
        self.label = label
        self.hint = hint
        _value = value
        self.range = range
        self.neutral = neutral
        self.tint = tint
        self.size = size
        self.format = format
    }

    private func fraction(_ v: Float) -> Double { range.fraction(v) }
    private var changed: Bool { abs(value - neutral) > 0.001 }

    public var body: some View {
        VStack(spacing: 3) {
            ZStack {
                let sweep = 0.75
                Circle().trim(from: 0, to: sweep)
                    .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(135))
                let (a, b) = (fraction(neutral) * sweep, fraction(value) * sweep)
                Circle().trim(from: min(a, b), to: max(a, b))
                    .stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(135))
                    .shadow(color: tint.opacity(changed ? 0.7 : 0), radius: 5)
                    .opacity(changed ? 1 : 0)
                Circle()
                    .fill(LinearGradient(colors: [Color(white: 0.27), Color(white: 0.11)], startPoint: .top, endPoint: .bottom))
                    .overlay(Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.03)], startPoint: .top, endPoint: .bottom)))
                    .shadow(color: .black.opacity(0.55), radius: 4, y: 2)
                    .padding(5.5)
                Capsule()
                    .fill(changed || active ? tint : Color.white.opacity(0.85))
                    .frame(width: 2.5, height: size * 0.22)
                    .offset(y: -size * 0.21)
                    .rotationEffect(.degrees(-135 + 270 * fraction(value)))
            }
            .frame(width: size, height: size)
            .scaleEffect(active ? 1.08 : 1)
            .brightness(hovering ? 0.05 : 0)
            .animation(Motion.press, value: active)
            .overlay(Surface(hidesPointer: true, scrolls: true, handle))
            .onHover { hovering = $0 }
            // Without a label there is no line under the dial; the value floats over it while it turns.
            .overlay(alignment: .top) {
                if label.isEmpty, active {
                    Text(format(value))
                        .font(Type.label).monospacedDigit().foregroundStyle(Ink.text)
                        .fixedSize()
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.black.opacity(0.8), in: .capsule)
                        .offset(y: -15)
                        .allowsHitTesting(false)
                }
            }
            if !label.isEmpty {
                Text(active ? format(value) : label)
                    .font(Type.label)
                    .monospacedDigit()
                    .foregroundStyle(active ? Ink.text : Ink.faint)
                    .fixedSize()
                    .frame(width: size, height: 12)
            }
        }
        .hint(hint)
        .placed(label)
        .accessibilityElement()
        .accessibilityLabel(spokenName(label))
        .accessibilityValue(format(value))
        .accessibilityAdjustableAction { move((range.upperBound - range.lowerBound) * ($0 == .increment ? 0.05 : -0.05), detented: false) }
    }

    private func handle(_ event: Surface.Event) {
        let span = range.upperBound - range.lowerBound
        switch event {
        case .down:
            active = true
            raw = value
        case .up: active = false
        case .doubleClick: value = neutral
        case .drag(let dx, let dy): move(Float(dy + dx * 0.4) / 150 * span, detented: true)
        case .scroll(let dy):
            raw = value
            move(Float(dy) / 400 * span, detented: false)
        }
    }

    private func move(_ amount: Float, detented: Bool) {
        if !detented { raw = value }
        raw = min(max(raw + amount, range.lowerBound), range.upperBound)
        var next = raw
        if detented, abs(raw - neutral) < (range.upperBound - range.lowerBound) * 0.025 { next = neutral }
        if next == neutral, value != neutral { detent() }
        value = next
    }
}

/// A linear control, vertical or horizontal.
public struct Fader: View {
    let label: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let neutral: Float?
    /// Share of the range around `neutral` within which a drag stops there.
    let snap: Float
    let tint: Color
    let vertical: Bool
    let format: (Float) -> String
    let hint: String?
    @State private var active = false
    @State private var raw: Float = 0

    public init(
        _ label: String, value: Binding<Float>, in range: ClosedRange<Float> = 0...1, neutral: Float? = nil, snap: Float = 0.015,
        tint: Color, vertical: Bool = true, hint: String? = nil, format: @escaping (Float) -> String
    ) {
        self.label = label
        self.hint = hint
        _value = value
        self.range = range
        self.neutral = neutral
        self.snap = snap
        self.tint = tint
        self.vertical = vertical
        self.format = format
    }

    public var body: some View {
        GeometryReader { g in
            let length = vertical ? g.size.height : g.size.width
            let cap: CGFloat = 26
            let travel = max(length - cap, 1)
            let t = CGFloat(range.fraction(value))
            ZStack {
                Canvas { context, size in
                    for i in 0...10 {
                        let at = cap / 2 + travel * CGFloat(i) / 10
                        let long = i % 5 == 0
                        let reach: CGFloat = long ? 22 : 14
                        let rect = vertical
                            ? CGRect(x: size.width / 2 - reach / 2, y: at - 0.5, width: reach, height: 1)
                            : CGRect(x: at - 0.5, y: size.height / 2 - reach / 2, width: 1, height: reach)
                        context.fill(Path(rect), with: .color(.white.opacity(long ? 0.20 : 0.09)))
                    }
                }
                Capsule().fill(Color.black.opacity(0.85))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.07)))
                    .frame(width: vertical ? 5 : nil, height: vertical ? nil : 5)
                    .padding(vertical ? .vertical : .horizontal, cap / 2 - 3)
                handle
                    .frame(width: vertical ? min(g.size.width, 32) : cap, height: vertical ? cap : min(g.size.height, 32))
                    .scaleEffect(active ? 1.05 : 1)
                    .animation(Motion.press, value: active)
                    .position(
                        x: vertical ? g.size.width / 2 : cap / 2 + travel * t,
                        y: vertical ? cap / 2 + travel * (1 - t) : g.size.height / 2)
            }
            .overlay(Surface(scrolls: true) { handle($0, travel: travel) })
        }
        .hint(hint ?? (label.isEmpty ? nil : label))
        .placed(label)
        .accessibilityElement()
        .accessibilityLabel(spokenName(label))
        .accessibilityValue(format(value))
        .accessibilityAdjustableAction { direction in
            raw = value
            move((range.upperBound - range.lowerBound) * (direction == .increment ? 0.05 : -0.05))
        }
    }

    private var handle: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.36), Color(white: 0.15)], startPoint: .top, endPoint: .bottom))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.42), .white.opacity(0.05)], startPoint: .top, endPoint: .bottom)))
            .overlay {
                Capsule().fill(tint)
                    .frame(width: vertical ? nil : 2.5, height: vertical ? 2.5 : nil)
                    .padding(vertical ? .horizontal : .vertical, 5)
                    .shadow(color: tint.opacity(0.9), radius: active ? 6 : 3)
            }
            .shadow(color: .black.opacity(0.6), radius: 5, y: 3)
    }

    private func handle(_ event: Surface.Event, travel: CGFloat) {
        let span = range.upperBound - range.lowerBound
        switch event {
        case .down:
            active = true
            raw = value
        case .up: active = false
        case .doubleClick: if let neutral { value = neutral }
        case .drag(let dx, let dy): move(Float((vertical ? dy : dx) / travel) * span)
        case .scroll(let dy):
            raw = value
            move(Float(dy) / 500 * span)
        }
    }

    private func move(_ amount: Float) {
        raw = min(max(raw + amount, range.lowerBound), range.upperBound)
        var next = raw
        if let neutral, active, abs(raw - neutral) < (range.upperBound - range.lowerBound) * snap {
            next = neutral
            if value != neutral { detent() }
        }
        value = next
    }
}

extension ClosedRange<Float> {
    /// Where `value` lies, from 0 to 1. Never outside, so a control cannot be drawn off its track.
    func fraction(_ value: Float) -> Double {
        Double(Swift.min(Swift.max((value - lowerBound) / (upperBound - lowerBound), 0), 1))
    }
}

/// A control's label as VoiceOver should say it: "FILT ▾" is "Filter", "HIGH" is "High".
func spokenName(_ label: String) -> String {
    let words = label.replacingOccurrences(of: "▾", with: "").trimmingCharacters(in: .whitespaces)
    let spelled = ["FILT": "Filter", "VOL": "Volume", "EQ": "EQ"][words] ?? words
    return spelled == spelled.uppercased() ? spelled.capitalized : spelled
}
