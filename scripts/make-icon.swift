// Renders the SpaceRecall app icon at every macOS size and builds Resources/AppIcon.icns.
//   swift scripts/make-icon.swift            (run from the repo root)
// Motif: two monitors above a MacBook; amber arrows lift the windows back to their screens.
import AppKit

let S: CGFloat = 1024

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Rect given in top-left coordinates of the 1024 canvas.
func R(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: S - y - h, width: w, height: h) }
func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: S - y) }

func roundedRect(_ ctx: CGContext, _ r: CGRect, _ radius: CGFloat) {
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
}

func screen(_ ctx: CGContext, frame: CGRect, bezel: CGFloat, windowColor: UInt32, windowRect: CGRect, dimmed: Bool = false) {
    // Bezel
    ctx.setFillColor(color(0x0B1030))
    roundedRect(ctx, frame, 26); ctx.fillPath()
    // Glass
    let glass = frame.insetBy(dx: bezel, dy: bezel)
    ctx.saveGState()
    roundedRect(ctx, glass, 12); ctx.clip()
    let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(0xE8EEFF), color(0xB9C8F5)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: glass.midX, y: glass.maxY), end: CGPoint(x: glass.midX, y: glass.minY), options: [])
    // A window on that desktop
    ctx.setFillColor(color(windowColor, dimmed ? 0.35 : 1))
    roundedRect(ctx, windowRect, 10); ctx.fillPath()
    ctx.setFillColor(color(0xFFFFFF, dimmed ? 0.25 : 0.55))
    ctx.fill(CGRect(x: windowRect.minX, y: windowRect.maxY - 22, width: windowRect.width, height: 22))
    ctx.restoreGState()
}

func arrow(_ ctx: CGContext, from a: CGPoint, control c: CGPoint, to b: CGPoint) {
    ctx.setStrokeColor(color(0xFFB020))
    ctx.setLineWidth(30)
    ctx.setLineCap(.round)
    ctx.move(to: a)
    ctx.addQuadCurve(to: b, control: c)
    ctx.strokePath()
    // Arrowhead aligned with the curve's end tangent.
    let angle = atan2(b.y - c.y, b.x - c.x)
    let len: CGFloat = 78, spread: CGFloat = .pi / 4.2
    let tip = CGPoint(x: b.x + cos(angle) * 22, y: b.y + sin(angle) * 22)
    ctx.setFillColor(color(0xFFB020))
    ctx.move(to: tip)
    ctx.addLine(to: CGPoint(x: tip.x - len * cos(angle - spread), y: tip.y - len * sin(angle - spread)))
    ctx.addLine(to: CGPoint(x: tip.x - len * cos(angle + spread), y: tip.y - len * sin(angle + spread)))
    ctx.closePath(); ctx.fillPath()
}

func draw(_ ctx: CGContext) {
    // macOS icon grid: 824 pt squircle centred on the 1024 canvas.
    let tile = R(100, 100, 824, 824)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
    ctx.setFillColor(color(0x26337A))
    roundedRect(ctx, tile, 185); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    roundedRect(ctx, tile, 185); ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                        colors: [color(0x4C6EF5), color(0x3346B8), color(0x1D2466)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: S / 2, y: tile.maxY), end: CGPoint(x: S / 2, y: tile.minY), options: [])
    // Soft highlight
    let hl = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(hl, startCenter: P(512, 160), startRadius: 0, endCenter: P(512, 160), endRadius: 520, options: [])

    // Two external monitors (stands first)
    for x in [CGFloat(330), 694] {
        ctx.setFillColor(color(0x0B1030))
        ctx.fill(R(x - 18, 452, 36, 52))
        roundedRect(ctx, R(x - 70, 498, 140, 20), 10); ctx.fillPath()
    }
    screen(ctx, frame: R(170, 226, 320, 232), bezel: 16, windowColor: 0xFF7A45, windowRect: R(214, 268, 200, 140))
    screen(ctx, frame: R(534, 226, 320, 232), bezel: 16, windowColor: 0x20C997, windowRect: R(610, 280, 200, 140))

    // MacBook
    screen(ctx, frame: R(352, 610, 320, 196), bezel: 14, windowColor: 0x748FFC, windowRect: R(400, 650, 170, 100), dimmed: true)
    ctx.setFillColor(color(0x0B1030))
    let base = CGMutablePath()
    base.move(to: P(300, 806)); base.addLine(to: P(724, 806)); base.addLine(to: P(700, 834)); base.addLine(to: P(324, 834)); base.closeSubpath()
    ctx.addPath(base); ctx.fillPath()

    // Recall arrows: from the MacBook back up to each monitor.
    arrow(ctx, from: P(336, 704), control: P(214, 676), to: P(232, 566))
    arrow(ctx, from: P(688, 704), control: P(810, 676), to: P(792, 566))
    ctx.restoreGState()
}

func png(size px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: CGFloat(px) / S, y: CGFloat(px) / S)
    draw(ctx)
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory()).appendingPathComponent("AppIcon.iconset")
try? fm.removeItem(at: iconset)
try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try png(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try fm.createDirectory(atPath: "Resources", withIntermediateDirectories: true)
try png(size: 1024).write(to: URL(fileURLWithPath: "Resources/AppIcon-1024.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
try p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "Resources/AppIcon.icns written" : "iconutil failed")
