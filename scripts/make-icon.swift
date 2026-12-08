// Draws the Pult app icon and writes Resources/AppIcon.icns.
//
//   swift scripts/make-icon.swift [output.icns]
//
// A dark rounded square ("control panel") with three faders; the knobs are tinted
// for the three engines Pult drives (Claude, Codex, Gemini). Pure CoreGraphics,
// no third-party dependencies. Needs `iconutil` (ships with macOS).

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Draws the icon on a 1024×1024 canvas, scaled to `px`.
func render(px: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)

    // macOS icon grid: 824×824 body centred on a 1024 canvas, ~185 corner radius.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)

    // drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0x000000, 0.45))
    ctx.addPath(shape); ctx.setFillColor(rgb(0x1A1D22)); ctx.fillPath()
    ctx.restoreGState()

    // body gradient
    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [rgb(0x353A43), rgb(0x1B1E24), rgb(0x121418)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // soft top sheen
    let sheen = CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 0.10), rgb(0xFFFFFF, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 640), options: [])
    ctx.restoreGState()

    // hairline rim
    ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
    ctx.setStrokeColor(rgb(0xFFFFFF, 0.08)); ctx.setLineWidth(4); ctx.strokePath()

    // inset panel
    let panel = CGRect(x: 232, y: 232, width: 560, height: 560)
    let panelPath = CGPath(roundedRect: panel, cornerWidth: 72, cornerHeight: 72, transform: nil)
    ctx.addPath(panelPath); ctx.setFillColor(rgb(0x0C0D10, 0.55)); ctx.fillPath()
    ctx.addPath(panelPath); ctx.setStrokeColor(rgb(0xFFFFFF, 0.06)); ctx.setLineWidth(3); ctx.strokePath()

    // three faders: x position, knob height, knob colour (Claude orange, Codex teal, Gemini blue)
    let faders: [(x: CGFloat, knobY: CGFloat, color: UInt32)] = [
        (372, 610, 0xE8875B),
        (512, 420, 0x3CC8A0),
        (652, 540, 0x6B98F2),
    ]
    let trackTop: CGFloat = 712, trackBottom: CGFloat = 312
    for f in faders {
        // track
        let track = CGRect(x: f.x - 9, y: trackBottom, width: 18, height: trackTop - trackBottom)
        ctx.addPath(CGPath(roundedRect: track, cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.setFillColor(rgb(0x000000, 0.55)); ctx.fillPath()
        // lit part of the track below the knob
        let lit = CGRect(x: f.x - 5, y: trackBottom + 4, width: 10, height: f.knobY - trackBottom - 4)
        ctx.addPath(CGPath(roundedRect: lit, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.setFillColor(rgb(f.color, 0.55)); ctx.fillPath()
        // knob with glow
        let knob = CGRect(x: f.x - 46, y: f.knobY - 26, width: 92, height: 52)
        let knobPath = CGPath(roundedRect: knob, cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 30, color: rgb(f.color, 0.65))
        ctx.addPath(knobPath); ctx.setFillColor(rgb(f.color)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(knobPath); ctx.clip()
        let kg = CGGradient(colorsSpace: cs, colors: [rgb(0xFFFFFF, 0.35), rgb(0xFFFFFF, 0)] as CFArray,
                            locations: [0, 1])!
        ctx.drawLinearGradient(kg, start: CGPoint(x: f.x, y: knob.maxY), end: CGPoint(x: f.x, y: knob.midY), options: [])
        ctx.restoreGState()
        // grip line
        ctx.setStrokeColor(rgb(0x000000, 0.35)); ctx.setLineWidth(5); ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: f.x - 22, y: f.knobY)); ctx.addLine(to: CGPoint(x: f.x + 22, y: f.knobY)); ctx.strokePath()
    }
    return ctx.makeImage()!
}

func writePNG(_ img: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
}

let args = CommandLine.arguments
let out = URL(fileURLWithPath: args.count > 1 ? args[1] : "Resources/AppIcon.icns")
let fm = FileManager.default
let iconset = fm.temporaryDirectory.appendingPathComponent("Pult-\(getpid()).iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    writePNG(render(px: base), to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    writePNG(render(px: base * 2), to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.path]
try p.run(); p.waitUntilExit()
try? fm.removeItem(at: iconset)
guard p.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(out.path)")
