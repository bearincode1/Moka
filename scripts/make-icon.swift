// Renders Resources/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
func render(_ size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.19, yRadius: s * 0.19)
    NSGradient(colors: [NSColor(red: 0.36, green: 0.22, blue: 0.85, alpha: 1), NSColor(red: 0.13, green: 0.45, blue: 0.95, alpha: 1)])!
        .draw(in: path, angle: -60)
    let para = NSMutableParagraphStyle(); para.alignment = .center
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: s * 0.30, weight: .bold),
        .foregroundColor: NSColor.white, .paragraphStyle: para]
    let text = NSAttributedString(string: "</>", attributes: attrs)
    let h = text.size().height
    text.draw(in: NSRect(x: rect.minX, y: rect.midY - h / 2 + s * 0.04, width: rect.width, height: h))
    let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: s * 0.11, weight: .semibold),
                                                .foregroundColor: NSColor.white.withAlphaComponent(0.85), .paragraphStyle: para]
    NSAttributedString(string: "IDEm", attributes: small).draw(in: NSRect(x: rect.minX, y: rect.minY + s * 0.08, width: rect.width, height: s * 0.15))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for (name, size) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                     ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(size).write(to: out.appendingPathComponent("icon_\(name).png"))
}
