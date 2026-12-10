#!/bin/bash
# Draws the app icon and builds macos/Resources/AppIcon.icns. Rerun after changing the design.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
cat > "$WORK/icon.swift" <<'SWIFT'
import AppKit

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, components: [CGFloat(hex >> 16 & 255) / 255, CGFloat(hex >> 8 & 255) / 255, CGFloat(hex & 255) / 255, a])!
}

/// A black record on a night sky, ember on one side and moonlight on the other. Its label is the
/// moon with a waveform cut out; a band of colour runs over the grooves, as light does on a record.
func draw(_ size: CGFloat) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.retagging(with: .displayP3)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    let space = CGColorSpace(name: CGColorSpace.displayP3)!
    func gradient(_ colors: [CGColor], _ locations: [CGFloat]? = nil) -> CGGradient { CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)! }
    let inset = size * 0.098
    let box = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
    let w = box.width
    c.saveGState()
    c.addPath(CGPath(roundedRect: box, cornerWidth: w * 0.2237, cornerHeight: w * 0.2237, transform: nil))
    c.clip()
    c.drawLinearGradient(gradient([color(0x1B1E2B), color(0x07080C)]), start: CGPoint(x: 0, y: box.maxY), end: CGPoint(x: 0, y: box.minY), options: [])
    let o = CGPoint(x: box.midX, y: box.midY)
    for (dx, hex) in [(-0.3, UInt32(0xFF6A2A)), (0.3, 0x3F73FF)] {
        let p = CGPoint(x: o.x + w * dx, y: o.y)
        c.drawRadialGradient(gradient([color(hex, 0.42), color(hex, 0)]), startCenter: p, startRadius: 0, endCenter: p, endRadius: w * 0.55, options: [])
    }
    // The record.
    let r = w * 0.39
    let disc = CGRect(x: o.x - r, y: o.y - r, width: 2 * r, height: 2 * r)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -w * 0.01), blur: w * 0.06, color: color(0x000000, 0.6))
    c.setFillColor(color(0x0C0D13))
    c.fillEllipse(in: disc)
    c.restoreGState()
    // Light on the grooves: two soft bands opposite each other, warm to cool across each band.
    c.saveGState()
    let ring = CGMutablePath()
    ring.addEllipse(in: disc)
    ring.addEllipse(in: disc.insetBy(dx: r * 0.3, dy: r * 0.3))
    c.addPath(ring)
    c.clip(using: .evenOdd)
    let hues: [(CGFloat, CGFloat, CGFloat)] = [(1.0, 0.55, 0.29), (1.0, 0.89, 0.66), (0.66, 0.90, 0.82), (0.56, 0.71, 1.0)]
    let steps = 720
    for n in 0..<steps {
        let a0 = CGFloat(n) / CGFloat(steps) * 2 * .pi, a1 = CGFloat(n + 1) / CGFloat(steps) * 2 * .pi + 0.002
        var best: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        for (centre, strength) in [(CGFloat.pi * 0.30, CGFloat(0.6)), (CGFloat.pi * 1.30, 0.42)] {
            var d = a0 - centre
            while d > .pi { d -= 2 * .pi }
            while d < -.pi { d += 2 * .pi }
            let width: CGFloat = 0.55
            guard abs(d) < width else { continue }
            let t = (d + width) / (2 * width)
            let alpha = strength * pow(sin(t * .pi), 2)
            let f = t * CGFloat(hues.count - 1)
            let lo = Int(f), hi = min(lo + 1, hues.count - 1), m = f - CGFloat(lo)
            if alpha > best.3 {
                best = (hues[lo].0 + (hues[hi].0 - hues[lo].0) * m, hues[lo].1 + (hues[hi].1 - hues[lo].1) * m, hues[lo].2 + (hues[hi].2 - hues[lo].2) * m, alpha)
            }
        }
        guard best.3 > 0.003 else { continue }
        let wedge = CGMutablePath()
        wedge.move(to: o)
        wedge.addArc(center: o, radius: r * 1.01, startAngle: a0, endAngle: a1, clockwise: false)
        wedge.closeSubpath()
        c.addPath(wedge)
        c.setFillColor(CGColor(colorSpace: space, components: [best.0, best.1, best.2, best.3])!)
        c.fillPath()
    }
    c.restoreGState()
    // Grooves over the light.
    c.setStrokeColor(color(0x0C0D13, 0.5))
    c.setLineWidth(max(w * 0.003, 0.5))
    for k in stride(from: 0.70, through: 0.99, by: 0.016) { c.strokeEllipse(in: disc.insetBy(dx: r * (1 - k), dy: r * (1 - k))) }
    // The label: the moon, with the waveform cut out.
    let lr = r * 0.68
    let label = CGRect(x: o.x - lr, y: o.y - lr, width: 2 * lr, height: 2 * lr)
    c.saveGState()
    c.addEllipse(in: label)
    c.clip()
    c.drawLinearGradient(gradient([color(0xFF8B4A), color(0xFFD9B8), color(0xCFE2FF), color(0x6EA8FF)]), start: CGPoint(x: label.minX, y: o.y), end: CGPoint(x: label.maxX, y: o.y), options: [])
    let heights: [CGFloat] = [0.10, 0.20, 0.36, 0.62, 0.40, 0.78, 0.50, 0.94, 0.50, 0.78, 0.40, 0.62, 0.36, 0.20, 0.10]
    let pitch = 2 * lr / CGFloat(heights.count + 1)
    c.setFillColor(color(0x0B0C12))
    for (i, h) in heights.enumerated() {
        let x = label.minX + pitch * (CGFloat(i) + 1)
        let bar = CGRect(x: x - pitch * 0.27, y: o.y - lr * 0.62 * h, width: pitch * 0.54, height: 2 * lr * 0.62 * h)
        c.addPath(CGPath(roundedRect: bar, cornerWidth: pitch * 0.27, cornerHeight: pitch * 0.27, transform: nil))
    }
    c.fillPath()
    c.restoreGState()
    c.restoreGState()
    // Light along the top edge.
    c.addPath(CGPath(roundedRect: box.insetBy(dx: w * 0.003, dy: w * 0.003), cornerWidth: w * 0.2207, cornerHeight: w * 0.2207, transform: nil))
    c.setLineWidth(w * 0.006)
    c.replacePathWithStrokedPath()
    c.clip()
    c.drawLinearGradient(gradient([color(0xFFFFFF, 0.35), color(0xFFFFFF, 0.03)]), start: CGPoint(x: 0, y: box.maxY), end: CGPoint(x: 0, y: box.midY), options: [.drawsAfterEndLocation])
    return rep
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try! draw(CGFloat(points * scale)).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name))
    }
}
SWIFT
swift "$WORK/icon.swift" "$SET"
iconutil -c icns "$SET" -o macos/Resources/AppIcon.icns
echo "Made macos/Resources/AppIcon.icns"
