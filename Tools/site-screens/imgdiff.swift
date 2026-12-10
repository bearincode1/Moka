// imgdiff a.png b.png [diff.png]   how far apart are two pictures of the same thing
import Foundation
import CoreGraphics
import ImageIO

func load(_ path: String) -> (px: [UInt8], w: Int, h: Int)? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = img.width, h = img.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (px, w, h)
}
let a = CommandLine.arguments
guard a.count >= 3, let A = load(a[1]), let B = load(a[2]) else { print("usage: imgdiff a.png b.png [diff.png]"); exit(1) }
guard A.w == B.w, A.h == B.h else { print("sizes differ: \(A.w)x\(A.h) vs \(B.w)x\(B.h)"); exit(2) }
// where the first picture is see-through there is nothing to compare with
func alpha(_ path: String) -> [UInt8]? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    var px = [UInt8](repeating: 0, count: img.width * img.height * 4)
    let ctx = CGContext(data: &px, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    return stride(from: 3, to: px.count, by: 4).map { px[$0] }
}
let solid = alpha(a[1]) ?? []
var sum = 0.0, over24 = 0, over64 = 0, skipped = 0
var out = [UInt8](repeating: 255, count: A.w * A.h * 4)
for i in 0..<(A.w * A.h) {
    if i < solid.count, solid[i] < 250 { skipped += 1; out[i * 4] = 200; out[i * 4 + 1] = 200; out[i * 4 + 2] = 255; continue }
    var d = 0
    for c in 0..<3 { d = max(d, abs(Int(A.px[i * 4 + c]) - Int(B.px[i * 4 + c]))) }
    sum += Double(d)
    if d > 24 { over24 += 1 }
    if d > 64 { over64 += 1 }
    let g = UInt8(255 - min(255, d * 3))
    out[i * 4] = 255; out[i * 4 + 1] = g; out[i * 4 + 2] = g
}
let n = Double(max(1, A.w * A.h - skipped))
print(String(format: "mean difference %.2f / 255   pixels off by more than 24: %.2f%%   by more than 64: %.2f%%", sum / n, Double(over24) / n * 100, Double(over64) / n * 100)
      + (skipped > 0 ? String(format: "   (%.1f%% of the first picture is see-through, not compared)", Double(skipped) / Double(A.w * A.h) * 100) : ""))
if a.count > 3 {
    let ctx = CGContext(data: &out, width: A.w, height: A.h, bitsPerComponent: 8, bytesPerRow: A.w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: a[3]) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); _ = CGImageDestinationFinalize(dest)
}
