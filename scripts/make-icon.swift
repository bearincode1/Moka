// Renders the app icon's iconset: a cream moka pot pouring coffee that forks like a branch, on terracotta.
// Run: swift scripts/make-icon.swift [iconset-dir]   then: iconutil -c icns <iconset-dir> -o Resources/AppIcon.icns
// The geometry is the logo's 180-unit square (y down); Sources/MokaCore/MokaArtwork.swift holds the same shapes for the app.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func hex(_ v: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}
let terracotta = hex(0xD9772F), cream = hex(0xF3E7D3), creamShade = hex(0xE4D2B5), coffee = hex(0x3B2418), highlight = hex(0x7A5236)

func polygon(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: points[0].0, y: points[0].1))
    for p in points.dropFirst() { path.line(to: NSPoint(x: p.0, y: p.1)) }
    path.close()
    return path
}
/// A closed path from a start point and cubic segments, each (control1, control2, end) or a straight line (nil controls).
func blob(from start: (CGFloat, CGFloat), _ segments: [((CGFloat, CGFloat)?, (CGFloat, CGFloat)?, (CGFloat, CGFloat))]) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: start.0, y: start.1))
    for (c1, c2, end) in segments {
        if let c1, let c2 {
            path.curve(to: NSPoint(x: end.0, y: end.1), controlPoint1: NSPoint(x: c1.0, y: c1.1), controlPoint2: NSPoint(x: c2.0, y: c2.1))
        } else { path.line(to: NSPoint(x: end.0, y: end.1)) }
    }
    path.close()
    return path
}

func drawLogo(simplified: Bool, fork: Bool) {
    // Coffee first, so the spout covers the start of the stream.
    coffee.setFill()
    blob(from: (76, 56), [((62, 55), (47, 64), (47, 88)), (nil, nil, (49, 130)), ((43, 140), (45, 152), (52, 152)),
                          ((59, 152), (61, 140), (55, 130)), (nil, nil, (55, 90)), ((55, 76), (63, 67), (79, 60))]).fill()
    if fork {
        blob(from: (48, 86), [((46, 104), (28, 100), (26, 118)), ((20, 127), (22, 138), (29, 138)),
                              ((36, 138), (38, 127), (33, 118)), ((35, 108), (51, 110), (55, 96))]).fill()
    }
    if !simplified {
        blob(from: (29, 146), [((24, 153), (25, 160), (29, 160)), ((33, 160), (34, 153), (29, 146))]).fill()
        let shine = NSBezierPath()
        shine.move(to: NSPoint(x: 51, y: 84)); shine.line(to: NSPoint(x: 51, y: 120))
        shine.lineWidth = 1.5; shine.lineCapStyle = .round
        highlight.setStroke(); shine.stroke()
    }
    // The pot, 24 units right of the sketch's origin.
    let shift = NSAffineTransform(); shift.translateX(by: 24, yBy: 0); shift.concat()
    cream.setFill()
    polygon([(62, 150), (118, 150), (108, 100), (72, 100)]).fill()
    creamShade.setFill()
    polygon([(60, 52), (120, 52), (108, 96), (72, 96)]).fill()
    polygon([(60, 52), (49, 56), (63, 65)]).fill()
    cream.setFill()
    polygon([(60, 48), (120, 48), (104, 36), (76, 36)]).fill()
    NSBezierPath(ovalIn: NSRect(x: 86, y: 27, width: 8, height: 8)).fill()
    let handle = NSBezierPath()
    handle.move(to: NSPoint(x: 120, y: 58)); handle.line(to: NSPoint(x: 138, y: 58)); handle.line(to: NSPoint(x: 133, y: 92))
    handle.lineWidth = 7; handle.lineCapStyle = .round; handle.lineJoinStyle = .round
    cream.setStroke(); handle.stroke()
    if !simplified {
        let facets = NSBezierPath()
        for (a, b) in [((81, 100), (76, 150)), ((99, 100), (104, 150)), ((80, 96), (74, 52)), ((100, 96), (106, 52))] as [((CGFloat, CGFloat), (CGFloat, CGFloat))] {
            facets.move(to: NSPoint(x: a.0, y: a.1)); facets.line(to: NSPoint(x: b.0, y: b.1))
        }
        facets.lineWidth = 1.5
        coffee.withAlphaComponent(0.3).setStroke(); facets.stroke()
    }
}

func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    terracotta.setFill()
    NSBezierPath(roundedRect: rect, xRadius: s * 0.19, yRadius: s * 0.19).fill()
    // Map the 180-unit, y-down logo square onto the tile.
    let map = NSAffineTransform()
    map.translateX(by: rect.minX, yBy: rect.maxY)
    map.scaleX(by: rect.width / 180, yBy: -rect.height / 180)
    map.concat()
    drawLogo(simplified: size <= 32, fork: size > 16)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, size) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                     ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(size).write(to: out.appendingPathComponent("icon_\(name).png"))
}
