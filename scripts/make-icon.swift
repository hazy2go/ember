// Renders Ember's app icon → AppIcon.iconset (then: iconutil -c icns).
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS icon grid: 824/1024 rounded square, centered, with a soft drop shadow.
    let inset = s * 100 / 1024
    let tile = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: tile, cornerWidth: tile.width * 0.225, cornerHeight: tile.width * 0.225, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.45).cgColor)
    ctx.addPath(path); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let cs = CGColorSpaceCreateDeviceRGB()
    // Deep charcoal-plum background.
    let bg = CGGradient(colorsSpace: cs, colors: [NSColor(red: 0.20, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                                                  NSColor(red: 0.06, green: 0.04, blue: 0.07, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
    // Ember glow pooling under the flame.
    let glow = CGGradient(colorsSpace: cs, colors: [NSColor(red: 1, green: 0.42, blue: 0.12, alpha: 0.75).cgColor,
                                                    NSColor(red: 1, green: 0.25, blue: 0.1, alpha: 0).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: s / 2, y: s * 0.36), startRadius: 0,
                           endCenter: CGPoint(x: s / 2, y: s * 0.36), endRadius: s * 0.42, options: [])
    // Subtle top sheen.
    let sheen = CGGradient(colorsSpace: cs, colors: [NSColor.white.withAlphaComponent(0.10).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.midY), options: [])

    // Flame: SF Symbol as a mask, filled with a yellow→orange→red gradient.
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.46, weight: .regular)
    let sym = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
    let fs = sym.size
    let fr = CGRect(x: (s - fs.width) / 2, y: (s - fs.height) / 2 - s * 0.01, width: fs.width, height: fs.height)
    var r = fr
    let cg = sym.cgImage(forProposedRect: &r, context: nil, hints: nil)!
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.06, color: NSColor(red: 1, green: 0.45, blue: 0.1, alpha: 0.9).cgColor)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.clip(to: fr, mask: cg)
    let fire = CGGradient(colorsSpace: cs, colors: [NSColor(red: 1, green: 0.93, blue: 0.55, alpha: 1).cgColor,
                                                    NSColor(red: 1, green: 0.58, blue: 0.16, alpha: 1).cgColor,
                                                    NSColor(red: 0.93, green: 0.22, blue: 0.18, alpha: 1).cgColor] as CFArray, locations: [0, 0.45, 1])!
    ctx.drawLinearGradient(fire, start: CGPoint(x: 0, y: fr.minY), end: CGPoint(x: 0, y: fr.maxY), options: [])
    ctx.endTransparencyLayer()
    ctx.restoreGState()
    ctx.restoreGState()

    // Hairline edge.
    ctx.addPath(path); ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.08).cgColor); ctx.setLineWidth(max(1, s / 512)); ctx.strokePath()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

guard CommandLine.arguments.count == 2 else { print("usage: make-icon <out.iconset>"); exit(1) }
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (pt, scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try! render(pt * scale).write(to: out.appendingPathComponent(name))
}
