import AppKit
import CoreGraphics

// Usage: swift scripts/make-icon.swift Resources/AppIcon.iconset
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r / 255, g / 255, b / 255, a])!
}

func draw(_ s: CGFloat, in ctx: CGContext) {
    let cs = CGColorSpaceCreateDeviceRGB()
    // macOS icon grid: artwork occupies ~82% of the canvas.
    let inset = s * 0.09
    let body = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let radius = body.width * 0.225
    let squircle = CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.035, color: rgb(0, 0, 0, 0.5))
    ctx.addPath(squircle); ctx.setFillColor(rgb(20, 22, 27)); ctx.fillPath()
    ctx.restoreGState()

    // Graphite gradient body
    ctx.saveGState()
    ctx.addPath(squircle); ctx.clip()
    let g = CGGradient(colorsSpace: cs, colors: [rgb(52, 56, 66), rgb(26, 28, 34), rgb(14, 15, 19)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: body.midX, y: body.maxY), end: CGPoint(x: body.midX, y: body.minY), options: [])
    // Soft radial blue glow behind prompt
    let glow = CGGradient(colorsSpace: cs, colors: [rgb(40, 140, 255, 0.28), rgb(40, 140, 255, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: body.midX, y: body.midY - s * 0.02), startRadius: 0,
                           endCenter: CGPoint(x: body.midX, y: body.midY - s * 0.02), endRadius: body.width * 0.55, options: [])

    // Deck motif: two offset cards peeking from behind the main panel
    func card(_ r: CGRect, fill: [CGColor], stroke: CGColor) {
        let p = CGPath(roundedRect: r, cornerWidth: s * 0.045, cornerHeight: s * 0.045, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.02, color: rgb(0, 0, 0, 0.45))
        ctx.addPath(p); ctx.setFillColor(fill[0]); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(p); ctx.clip()
        let cg = CGGradient(colorsSpace: cs, colors: fill as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(cg, start: CGPoint(x: r.midX, y: r.maxY), end: CGPoint(x: r.midX, y: r.minY), options: [])
        ctx.restoreGState()
        ctx.addPath(p); ctx.setStrokeColor(stroke); ctx.setLineWidth(max(1, s * 0.004)); ctx.strokePath()
    }
    let cw = body.width * 0.68, ch = body.height * 0.46
    let cx = body.midX - cw / 2, cy = body.midY - ch / 2 + s * 0.02
    card(CGRect(x: cx + s * 0.05, y: cy + s * 0.105, width: cw - s * 0.10, height: ch), fill: [rgb(36, 90, 120), rgb(24, 58, 84)], stroke: rgb(80, 200, 220, 0.5))
    card(CGRect(x: cx + s * 0.025, y: cy + s * 0.052, width: cw - s * 0.05, height: ch), fill: [rgb(34, 70, 130), rgb(24, 46, 92)], stroke: rgb(90, 160, 255, 0.5))
    card(CGRect(x: cx, y: cy, width: cw, height: ch), fill: [rgb(22, 26, 34), rgb(10, 12, 16)], stroke: rgb(120, 180, 255, 0.55))

    // Title bar dots on main card
    let dotR = s * 0.011
    for (i, c) in [rgb(255, 95, 86), rgb(255, 189, 46), rgb(39, 201, 63)].enumerated() {
        ctx.setFillColor(c)
        ctx.fillEllipse(in: CGRect(x: cx + s * 0.035 + CGFloat(i) * s * 0.036, y: cy + ch - s * 0.04 - dotR, width: dotR * 2, height: dotR * 2))
    }

    // Prompt glyph "›_" with glow
    let lw = s * 0.045
    let px = cx + s * 0.085, py = cy + ch * 0.40
    let chev = CGMutablePath()
    chev.move(to: CGPoint(x: px, y: py + s * 0.06))
    chev.addLine(to: CGPoint(x: px + s * 0.065, y: py))
    chev.addLine(to: CGPoint(x: px, y: py - s * 0.06))
    let cursor = CGMutablePath()
    cursor.move(to: CGPoint(x: px + s * 0.11, y: py - s * 0.062))
    cursor.addLine(to: CGPoint(x: px + s * 0.215, y: py - s * 0.062))
    for (blur, alpha) in [(s * 0.05, 0.9), (s * 0.015, 1.0)] {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: blur, color: rgb(60, 220, 230, alpha))
        ctx.setStrokeColor(rgb(90, 230, 235)); ctx.setLineWidth(lw); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.addPath(chev); ctx.strokePath()
        ctx.addPath(cursor); ctx.strokePath()
        ctx.restoreGState()
    }
    ctx.restoreGState()

    // Top rim highlight
    ctx.saveGState()
    ctx.addPath(squircle); ctx.clip()
    ctx.addPath(squircle); ctx.setStrokeColor(rgb(255, 255, 255, 0.16)); ctx.setLineWidth(s * 0.006)
    ctx.strokePath()
    let hl = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0.10), rgb(255, 255, 255, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(hl, start: CGPoint(x: body.midX, y: body.maxY), end: CGPoint(x: body.midX, y: body.midY + body.height * 0.2), options: [])
    ctx.restoreGState()
}

func render(_ px: Int, to path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let gctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gctx
    gctx.cgContext.interpolationQuality = .high
    draw(CGFloat(px), in: gctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let specs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs { render(px, to: "\(outDir)/\(name).png") }
