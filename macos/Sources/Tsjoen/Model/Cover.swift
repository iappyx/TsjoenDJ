import AppKit

/// Pictures for tracks without one: a record with a label of its own, always the same for the same file.
enum Cover {
    /// The whole record, for lists.
    static func make(for path: String) -> CGImage? {
        draw(384) { c, size in
            let look = Look(path)
            let middle = CGPoint(x: size / 2, y: size / 2)
            let disc = size * 0.465
            // The sleeve.
            c.setFillColor(look.color(look.hue, 0.55, 0.30))
            c.fill(CGRect(x: 0, y: 0, width: size, height: size))
            c.setFillColor(CGColor(gray: 0.035, alpha: 1))
            c.fillEllipse(in: circle(middle, disc))
            c.saveGState()
            c.addEllipse(in: circle(middle, disc))
            c.clip()
            // Light on the vinyl: two narrow fans across the middle.
            let (dark, light) = (CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0.34))
            let fans = [dark, light, dark, dark, light, dark, dark] as CFArray
            if let g = CGGradient(colorsSpace: c.colorSpace, colors: fans, locations: [0, 0.07, 0.14, 0.5, 0.57, 0.64, 1]) {
                CGContextDrawConicGradient(c, g, middle, 0.6)
            }
            // Grooves, with gaps between the songs.
            for k in 0..<22 {
                let gap = k % 7 == 6
                c.setStrokeColor(CGColor(gray: gap ? 0 : 1, alpha: gap ? 0.75 : 0.07))
                c.setLineWidth(gap ? 3.5 : 1.2)
                c.strokeEllipse(in: circle(middle, disc * (0.52 + 0.021 * Double(k))))
            }
            c.restoreGState()
            c.setStrokeColor(CGColor(gray: 1, alpha: 0.16))
            c.setLineWidth(1.5)
            c.strokeEllipse(in: circle(middle, disc - 1))
            label(c, middle, disc * 0.47, look)
            c.setFillColor(CGColor(gray: 0.02, alpha: 1))
            c.fillEllipse(in: circle(middle, disc * 0.045))
        }
    }

    /// Only the label, for the record on a deck. It fills the circle inside the square.
    static func label(for path: String) -> CGImage? {
        draw(384) { c, size in
            let look = Look(path)
            c.setFillColor(look.color(look.hue, 0.8, 0.8))
            c.fill(CGRect(x: 0, y: 0, width: size, height: size))
            label(c, CGPoint(x: size / 2, y: size / 2), size / 2, look)
        }
    }

    /// Printed paper. Every design has a top, so you can see it turn, and is centred, so it does not wobble.
    private static func label(_ c: CGContext, _ at: CGPoint, _ r: Double, _ look: Look) {
        c.saveGState()
        c.addEllipse(in: circle(at, r))
        c.clip()
        let paper = look.color(look.hue, 0.78, 0.96)
        let ink = look.color(look.partner, 0.85, 0.42)
        let cream = look.color(look.hue, 0.10, 0.97)
        c.setFillColor(paper)
        c.fillEllipse(in: circle(at, r))
        switch look.design {
        case 0:  // Two halves.
            c.setFillColor(ink)
            c.fill(CGRect(x: at.x - r, y: at.y - r, width: r * 2, height: r))
        case 1:  // A broad band with a thin one above it.
            c.setFillColor(cream)
            c.fill(CGRect(x: at.x - r, y: at.y - r * 0.26, width: r * 2, height: r * 0.52))
            c.setFillColor(ink)
            c.fill(CGRect(x: at.x - r, y: at.y + r * 0.36, width: r * 2, height: r * 0.11))
        case 2:  // Rays over the upper half.
            c.setFillColor(ink)
            for k in 0..<5 {
                let a = Double.pi * (Double(k) * 2 + 0.5) / 10
                c.move(to: at)
                c.addArc(center: at, radius: r * 1.1, startAngle: a, endAngle: a + .pi / 10, clockwise: false)
                c.closePath()
            }
            c.fillPath()
        default:  // A quarter in another colour, and a wide rim.
            c.setFillColor(ink)
            c.move(to: at)
            c.addArc(center: at, radius: r * 1.1, startAngle: 0, endAngle: .pi / 2, clockwise: false)
            c.closePath()
            c.fillPath()
            c.setStrokeColor(cream)
            c.setLineWidth(r * 0.12)
            c.strokeEllipse(in: circle(at, r * 0.80))
        }
        // The ring that the press leaves around the hole.
        c.setFillColor(paper)
        c.fillEllipse(in: circle(at, r * 0.25))
        c.setStrokeColor(CGColor(gray: 0, alpha: 0.28))
        c.setLineWidth(r * 0.02)
        c.strokeEllipse(in: circle(at, r * 0.25))
        c.strokeEllipse(in: circle(at, r * 0.95))
        c.restoreGState()
    }

    /// Colours and design, from the name of the file.
    private struct Look {
        let hue, partner: Double
        let design: Int

        init(_ path: String) {
            // FNV-1a, because `hashValue` differs every launch.
            var seed = (path as NSString).lastPathComponent.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
            func random() -> Double {
                seed ^= seed >> 12
                seed ^= seed << 25
                seed ^= seed >> 27
                return Double((seed &* 0x2545_F491_4F6C_DD1D) >> 40) / Double(1 << 24)
            }
            // From cyan through blue and violet to amber: greens make a dark room look murky.
            hue = 0.52 + random() * 0.60
            let up = random() < 0.5
            partner = hue + (hue < 0.70 || (hue < 0.88 && up) ? 0.16 : -0.16)
            design = Int(random() * 4)
        }

        func color(_ hue: Double, _ saturation: Double, _ brightness: Double) -> CGColor {
            NSColor(hue: hue.truncatingRemainder(dividingBy: 1), saturation: saturation, brightness: brightness, alpha: 1).cgColor
        }
    }

    private static func circle(_ at: CGPoint, _ r: Double) -> CGRect { CGRect(x: at.x - r, y: at.y - r, width: r * 2, height: r * 2) }

    private static func draw(_ size: Int, _ body: (CGContext, Double) -> Void) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
            let c = CGContext(
                data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        body(c, Double(size))
        return c.makeImage()
    }
}
