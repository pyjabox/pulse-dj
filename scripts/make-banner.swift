// Draws the README banner: the app icon, the name and a tagline over a faint wide dual waveform (deck 1 cyan
// above, deck 2 red below), in the icon's colours, with rounded corners on a transparent background.
// Usage: swift scripts/make-banner.swift [out.png]   (default Resources/Banner.png, 2000 × 594 px)
import AppKit
import CoreGraphics
import CoreText
import Foundation

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/Banner.png")
let icon = URL(fileURLWithPath: "Resources/AppIcon.png")
let W: CGFloat = 2560, H: CGFloat = 760

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// macOS-style tile: a superellipse (continuous corners)
func tilePath(_ r: CGRect) -> CGPath {
    let p = CGMutablePath()
    let n: CGFloat = 5.2
    for i in 0...720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = r.midX + r.width / 2 * (c >= 0 ? 1 : -1) * pow(abs(c), 2 / n)
        let y = r.midY + r.height / 2 * (s >= 0 ? 1 : -1) * pow(abs(s), 2 / n)
        i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
    }
    p.closeSubpath()
    return p
}

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high
ctx.setShouldAntialias(true)

// background: the icon's dark gradient, a cyan glow up left and a red one down right
let card = CGPath(roundedRect: CGRect(x: 0, y: 0, width: W, height: H), cornerWidth: 44, cornerHeight: 44, transform: nil)
ctx.addPath(card)
ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x1B2130), rgb(0x0C0F16), rgb(0x06080C)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: H), end: CGPoint(x: 0, y: 0), options: [])
for (hex, a, c, r) in [(UInt32(0x00C8FF), 0.22, CGPoint(x: 560, y: 620), 900.0), (0xFF3344, 0.16, CGPoint(x: 2100, y: 120), 900),
                       (0x22E584, 0.08, CGPoint(x: 1500, y: 380), 700)] {
    let g = CGGradient(colorsSpace: cs, colors: [rgb(hex, a), rgb(hex, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
}

// a faint wide dual waveform across the banner (deterministic: a phrase of kicks and swells)
var seed: UInt64 = 0x5EED
func rnd() -> CGFloat {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    return CGFloat(seed >> 33) / CGFloat(1 << 31)
}
let mid = H / 2, gap: CGFloat = 4, barW: CGFloat = 12, pitch: CGFloat = 21
let count = Int(W / pitch)
for i in 0..<count {
    let x = CGFloat(i) * pitch + (pitch - barW) / 2
    let u = CGFloat(i) / CGFloat(count)
    let kick: CGFloat = i % 8 == 0 ? 1 : i % 4 == 0 ? 0.75 : 0.45
    let swell = 0.55 + 0.45 * sin(u * .pi * 3.2 + 0.6)
    let edge = min(1, min(u, 1 - u) * 6) // fades out at both ends
    let a = 0.05 + 0.12 * edge
    for up in [true, false] {
        let h = max(barW, (0.25 + 0.75 * kick * swell) * (0.55 + 0.45 * rnd()) * 300)
        let rect = up ? CGRect(x: x, y: mid + gap, width: barW, height: h) : CGRect(x: x, y: mid - gap - h, width: barW, height: h)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
        ctx.setFillColor(rgb(up ? 0x00C8FF : 0xFF3344, a))
        ctx.fillPath()
    }
}

// the icon on a tile, with a deep shadow
let iconRect = CGRect(x: 190, y: (H - 470) / 2, width: 470, height: 470)
if let src = NSImage(contentsOf: icon)?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 60, color: rgb(0x000000, 0.75))
    ctx.addPath(tilePath(iconRect))
    ctx.setFillColor(rgb(0x0B0E14))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tilePath(iconRect))
    ctx.clip()
    ctx.draw(src, in: iconRect)
    ctx.restoreGState()
    ctx.addPath(tilePath(iconRect))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.12))
    ctx.setLineWidth(3)
    ctx.strokePath()
}

// text: the name, a tagline, feature chips
func line(_ s: String, size: CGFloat, weight: NSFont.Weight, color: CGColor, kern: CGFloat = 0) -> CTLine {
    let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor(cgColor: color)!,
                                                .kern: kern]
    return CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
}

func draw(_ l: CTLine, at p: CGPoint) {
    ctx.textPosition = p
    CTLineDraw(l, ctx)
}

let textX: CGFloat = 780
// the name with a soft cyan glow
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 40, color: rgb(0x00C8FF, 0.45))
draw(line("PULSE", size: 230, weight: .heavy, color: rgb(0xF2F6FF), kern: 18), at: CGPoint(x: textX - 8, y: 400))
ctx.restoreGState()
draw(line("Analyse your library. Plan the transitions. Mix them live.", size: 54, weight: .medium, color: rgb(0xB4BFD2)),
     at: CGPoint(x: textX, y: 300))

var chipX = textX
for (text, hex) in [("macOS · Apple silicon", UInt32(0xE6EBF5)), ("Beat-matched transitions", 0x22E584), ("Live stems", 0x00C8FF),
                    ("Auto-DJ", 0xFF3344), ("MIDI", 0xFFB020)] {
    let l = line(text, size: 34, weight: .semibold, color: rgb(hex))
    let w = CTLineGetTypographicBounds(l, nil, nil, nil)
    let chip = CGRect(x: chipX, y: 168, width: CGFloat(w) + 52, height: 66)
    let path = CGPath(roundedRect: chip, cornerWidth: 33, cornerHeight: 33, transform: nil)
    ctx.addPath(path)
    ctx.setFillColor(rgb(hex, 0.10))
    ctx.fillPath()
    ctx.addPath(path)
    ctx.setStrokeColor(rgb(hex, 0.45))
    ctx.setLineWidth(2.5)
    ctx.strokePath()
    draw(l, at: CGPoint(x: chip.minX + 26, y: chip.minY + 21))
    chipX = chip.maxX + 22
}

// a hairline along the edge
ctx.resetClip()
ctx.addPath(CGPath(roundedRect: CGRect(x: 1.5, y: 1.5, width: W - 3, height: H - 3), cornerWidth: 43, cornerHeight: 43, transform: nil))
ctx.setStrokeColor(rgb(0xFFFFFF, 0.08))
ctx.setLineWidth(3)
ctx.strokePath()

// written at 2000 px wide (sharp at twice GitHub's README width, a lighter file)
let outW = 2000, outH = Int((H * 2000 / W).rounded())
let small = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
small.interpolationQuality = .high
small.draw(ctx.makeImage()!, in: CGRect(x: 0, y: 0, width: outW, height: outH))
let rep = NSBitmapImageRep(cgImage: small.makeImage()!)
try rep.representation(using: .png, properties: [:])!.write(to: out)
print("wrote \(out.path)")
