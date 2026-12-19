// Draws Pulse's app icon: the dual waveform (deck 1 cyan above, deck 2 red below, played part dimmed)
// around a glowing in-phase playhead, on a dark macOS-style tile.
// Usage: swift scripts/make-icon.swift <out-dir>   → <out-dir>/AppIcon.png (1024 px) + AppIcon.icns
import AppKit
import CoreGraphics
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources")
/// "square" (default): full-bleed, macOS 26 applies its own tile shape; "legacy": own tile + shadow in the
/// 824-pt body (macOS 26 frames such icons in grey); "tile": own tile at full size (framed as well)
let mode = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "square"
let S: CGFloat = 1024

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// macOS icon tile: a superellipse (continuous corners) in the 824-pt body of the 1024 grid
func tilePath(_ r: CGRect) -> CGPath {
    let p = CGMutablePath()
    let n: CGFloat = 5.2
    let cx = r.midX, cy = r.midY, a = r.width / 2, b = r.height / 2
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * (c >= 0 ? 1 : -1) * pow(abs(c), 2 / n)
        let y = cy + b * (s >= 0 ? 1 : -1) * pow(abs(s), 2 / n)
        i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
    }
    p.closeSubpath()
    return p
}

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.interpolationQuality = .high
ctx.setShouldAntialias(true)

let body = mode == "legacy" ? CGRect(x: 100, y: 100, width: 824, height: 824) : CGRect(x: 0, y: 0, width: S, height: S)
let tile = mode == "square" ? CGPath(rect: body, transform: nil) : tilePath(body)

// soft drop shadow under the tile
ctx.saveGState()
if mode != "legacy" { ctx.setShadow(offset: .zero, blur: 0, color: nil) }
if mode == "legacy" { ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.45)) }
ctx.addPath(tile)
ctx.setFillColor(rgb(0x0B0E14))
ctx.fillPath()
ctx.restoreGState()

// tile: dark vertical gradient, a faint cyan glow above the centre line and a red one below
ctx.saveGState()
ctx.addPath(tile)
ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x1B2130), rgb(0x0C0F16), rgb(0x06080C)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
let glowA = CGGradient(colorsSpace: cs, colors: [rgb(0x00C8FF, 0.20), rgb(0x00C8FF, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glowA, startCenter: CGPoint(x: 512, y: 600), startRadius: 0, endCenter: CGPoint(x: 512, y: 600), endRadius: 420, options: [])
let glowB = CGGradient(colorsSpace: cs, colors: [rgb(0xFF3344, 0.16), rgb(0xFF3344, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(glowB, startCenter: CGPoint(x: 512, y: 424), startRadius: 0, endCenter: CGPoint(x: 512, y: 424), endRadius: 420, options: [])

// the dual waveform: 16 bars, a kick right after the playhead, deck 2 a little behind deck 1
let mid: CGFloat = 512
let gap: CGFloat = 7 // half the seam between the two lanes
let barW: CGFloat = 25
let pitch: CGFloat = 36
let count = 16
let x0 = 512 - pitch * CGFloat(count) / 2 + (pitch - barW) / 2
let topH: [CGFloat] = [0.22, 0.38, 0.27, 0.55, 0.33, 0.70, 0.46, 0.82, 1.00, 0.62, 0.86, 0.48, 0.66, 0.36, 0.44, 0.24]
let botH: [CGFloat] = [0.26, 0.31, 0.50, 0.29, 0.64, 0.40, 0.78, 0.52, 0.74, 0.96, 0.58, 0.80, 0.42, 0.57, 0.30, 0.21]
let maxH: CGFloat = 268

func bar(_ x: CGFloat, _ h: CGFloat, up: Bool, played: Bool) {
    let rect = up ? CGRect(x: x, y: mid + gap, width: barW, height: h) : CGRect(x: x, y: mid - gap - h, width: barW, height: h)
    let path = CGPath(roundedRect: rect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let colors: [CGColor] = up
        ? [rgb(0x0090D0, played ? 0.42 : 1), rgb(0x00C8FF, played ? 0.45 : 1), rgb(0x9BEEFF, played ? 0.5 : 1)]
        : [rgb(0xC4142A, played ? 0.42 : 1), rgb(0xFF3344, played ? 0.45 : 1), rgb(0xFF9AA3, played ? 0.5 : 1)]
    let g = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: [0, 0.6, 1])!
    let base = CGPoint(x: x, y: up ? mid + gap : mid - gap), tip = CGPoint(x: x, y: up ? mid + gap + h : mid - gap - h)
    ctx.drawLinearGradient(g, start: base, end: tip, options: [])
    ctx.restoreGState()
}

for i in 0..<count {
    let x = x0 + CGFloat(i) * pitch
    let played = x + barW < 512
    bar(x, max(barW, topH[i] * maxH), up: true, played: played)
    bar(x, max(barW, botH[i] * maxH), up: false, played: played)
}

// the playhead: green glow (decks in phase), white core
let head = CGRect(x: 512 - 6, y: mid - 318, width: 12, height: 636)
let headPath = CGPath(roundedRect: head, cornerWidth: 6, cornerHeight: 6, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 46, color: rgb(0x22E584, 0.95))
ctx.addPath(headPath)
ctx.setFillColor(rgb(0x22E584))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: 14, color: rgb(0xB8FFD9, 0.9))
ctx.addPath(CGPath(roundedRect: head.insetBy(dx: 2, dy: 2), cornerWidth: 4, cornerHeight: 4, transform: nil))
ctx.setFillColor(rgb(0xF2FFF8))
ctx.fillPath()
ctx.restoreGState()
ctx.restoreGState()

// a hairline highlight along the tile edge
ctx.saveGState()
if mode == "legacy" { ctx.addPath(tile) }
ctx.setStrokeColor(rgb(0xFFFFFF, 0.09))
ctx.setLineWidth(3)
ctx.strokePath()
ctx.restoreGState()

// write the 1024 PNG, then the iconset sizes and the .icns
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let image = ctx.makeImage()!
let png = outDir.appendingPathComponent("AppIcon.png")
let rep = NSBitmapImageRep(cgImage: image)
try rep.representation(using: .png, properties: [:])!.write(to: png)

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
func resized(_ px: Int) -> Data {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.interpolationQuality = .high
    c.draw(image, in: CGRect(x: 0, y: 0, width: px, height: px))
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}
for (pt, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for s in scales {
        let name = s == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        try resized(pt * s).write(to: iconset.appendingPathComponent(name))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("AppIcon.icns").path]
try p.run()
p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote \(png.path) and AppIcon.icns" : "iconutil failed")
