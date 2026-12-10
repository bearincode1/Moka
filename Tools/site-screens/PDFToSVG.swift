// Turns one page of a PDF drawn by AppKit / Core Graphics into SVG: shapes stay shapes, text stays text.
// The PDF is the app's own drawing commands, so the SVG holds what the app drew and nothing else.
import Foundation
import CoreGraphics
import ImageIO
import CoreText

public final class PDFToSVG {
    // MARK: what comes out

    private enum Kind {
        case plain
        case picture(id: String, t: CGAffineTransform, opacity: CGFloat)
        case fillRect(RGB, opacity: CGFloat)
    }
    private enum Node {
        case item(svg: String, clip: [Int], bbox: CGRect, kind: Kind)
        case open(String, clip: [Int]?, bbox: CGRect)
        case close
    }
    private enum ClipShape {
        case rect(CGRect)
        case path(d: String, evenOdd: Bool, bbox: CGRect, hull: [CGPoint]?)
    }
    private struct RGB: Equatable {
        var r: CGFloat, g: CGFloat, b: CGFloat
        var hex: String {
            func c(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
            let (R, G, B) = (c(r), c(g), c(b))
            if R >> 4 == R & 15, G >> 4 == G & 15, B >> 4 == B & 15 { return String(format: "#%x%x%x", R & 15, G & 15, B & 15) }
            return String(format: "#%02x%02x%02x", R, G, B)
        }
    }
    private struct Space { var cg: CGColorSpace?; var n: Int; var pattern = false }

    private final class Font {
        var css = "", ascent: CGFloat = 1.02, descent: CGFloat = 0.3
        var postScript = "", web = true
        var program: CTFont?            // the font as stored in the PDF, 1000 units to the em
        var cidToGID: [UInt8]?
        var glyphs: [Int: String] = [:] // code to the id of its outline; "" draws nothing
        var codeGlyph: [Int: Int] = [:] // the program's own table: code to glyph
        var cidGlyph: [Int: Int]?       // for a CFF program keyed by character id
        var twoByte = false
        var toUnicode: [Int: String]?
        var encoding: String.Encoding?
        var first = 0, widths: [CGFloat] = [], defaultWidth: CGFloat = 0.6
        var cidWidths: [Int: CGFloat] = [:]
        func width(_ code: Int) -> CGFloat {
            if twoByte { return cidWidths[code] ?? defaultWidth }
            let i = code - first
            return i >= 0 && i < widths.count && widths[i] > 0 ? widths[i] : defaultWidth
        }
        func text(_ code: Int) -> String {
            if let t = toUnicode { if let s = t[code] { return s }; if encoding == nil { return "" } }
            if let e = encoding, code < 256, let s = String(bytes: [UInt8(code)], encoding: e) { return s }
            return ""
        }
    }

    private struct GState {
        var ctm: CGAffineTransform
        var fill = RGB(r: 0, g: 0, b: 0), stroke = RGB(r: 0, g: 0, b: 0)
        var fillSpace = Space(cg: nil, n: 1), strokeSpace = Space(cg: nil, n: 1)
        var fillPattern = false, strokePattern = false
        var fa: CGFloat = 1, sa: CGFloat = 1
        var lw: CGFloat = 1, cap = 0, join = 0, miter: CGFloat = 10
        var dash: [CGFloat] = [], dashPhase: CGFloat = 0
        var clip: [Int] = []
        var mask: String?
        var font: Font?
        var fs: CGFloat = 1, tc: CGFloat = 0, tw: CGFloat = 0, tz: CGFloat = 1, tl: CGFloat = 0, rise: CGFloat = 0
        var tr = 0
    }

    private enum Seg { case move(CGPoint), line(CGPoint), curve(CGPoint, CGPoint, CGPoint), close }

    private struct Piece { var text: String; var cls: String; var fill: String; var opacity: CGFloat }
    private struct Line {
        var pieces: [Piece]; var m: CGAffineTransform; var end: CGPoint; var clip: [Int]; var mask: String?
        var ascent: CGFloat; var descent: CGFloat
    }

    private var nodes: [Node] = []
    private var clipDefs: [ClipShape] = []
    private var clipLookup: [String: Int] = [:]
    private var usedClips = Set<Int>()
    private var defs: [String] = []
    private var classes: [String: String] = [:], classOrder: [String] = []
    private var images: [String: String] = [:]
    private var pixels: [String: (w: Int, h: Int, rgba: [UInt8])] = [:]
    private var outlines: [String: CTFont?] = [:]
    private var maskCount = 0
    /// Things seen in the PDF, and things that could not be carried over (those start with "!").
    public private(set) var notes: [String: Int] = [:]

    private var gs: GState
    private var stack: [GState] = []
    private var segs: [Seg] = [], cur = CGPoint.zero, sub = CGPoint.zero
    private var pendingClip: Bool?
    private var tm = CGAffineTransform.identity, tlm = CGAffineTransform.identity
    private var line: Line?
    private var recentText = Set<String>()
    private struct Shadow { var dx: CGFloat, dy: CGFloat, sigma: CGFloat, colour: RGB, alpha: CGFloat }
    private struct Mark { var tag: String; var actual: String?; var used = false; var start = 0; var shadow: Shadow?; var clip: [Int]? }
    private var marks: [Mark] = []
    private var filters: [String: String] = [:]
    private var fonts: [Int: Font] = [:], spaces: [Int: Space] = [:]
    private var pageResources: CGPDFDictionaryRef?
    private let size: CGSize
    private let precision: Int
    private let captureScale: CGFloat
    private let shapes: Bool
    /// The space a pattern is measured in: the page's, or that of the form being drawn.
    private var baseCTM = CGAffineTransform.identity
    private var gradients: [String: String] = [:]
    // characters as shapes: one outline per distinct glyph, placed by <use>
    private var glyphDefs: [String] = []
    private var glyphByData: [String: String] = [:]
    private var glyphBox: [String: CGRect] = [:]
    private struct ShapeLine {
        var m: CGAffineTransform, inv: CGAffineTransform
        var fill: String, opacity: CGFloat, clip: [Int], mask: String?
        var uses: [(id: String, x: CGFloat)] = []
        var again: [(id: String, x: CGFloat)] = []   // drawn a second time in the same place
        var seen = Set<String>()
        var box = CGRect.null
    }
    private var shapeLine: ShapeLine?
    private var lineCount = 0

    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    // MARK: entry

    /// `shapes`: draw every character as its outline, so the SVG needs no font and looks the same wherever it is shown.
    public static func convert(_ data: Data, precision: Int = 2, label: String? = nil, shapes: Bool = false) -> (svg: String, notes: [String: Int])? {
        guard let provider = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(provider), let page = doc.page(at: 1) else { return nil }
        let box = page.getBoxRect(.mediaBox)
        var k: CGFloat = 1
        if let info = doc.info {
            var t: CGPDFStringRef?
            if CGPDFDictionaryGetString(info, "Title", &t), let t, let title = CGPDFStringCopyTextString(t) as String?, title.hasPrefix("scale="),
               let v = Double(title.dropFirst(6)), v > 0 { k = CGFloat(v) }
        }
        let c = PDFToSVG(box: box, scale: k, precision: precision, shapes: shapes)
        if let d = page.dictionary { var r: CGPDFDictionaryRef?; if CGPDFDictionaryGetDictionary(d, "Resources", &r) { c.pageResources = r } }
        let cs = CGPDFContentStreamCreateWithPage(page)
        c.scan(cs)
        CGPDFContentStreamRelease(cs)
        c.flushLine()
        return (c.document(label: label), c.notes)
    }

    private init(box: CGRect, scale k: CGFloat, precision: Int, shapes: Bool) {
        size = CGSize(width: box.width / k, height: box.height / k)
        self.precision = precision
        self.shapes = shapes
        captureScale = k
        gs = GState(ctm: CGAffineTransform(a: 1 / k, b: 0, c: 0, d: -1 / k, tx: -box.minX / k, ty: box.maxY / k))
        baseCTM = gs.ctm
    }

    private func scan(_ cs: CGPDFContentStreamRef) {
        let scanner = CGPDFScannerCreate(cs, Self.table, Unmanaged.passUnretained(self).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
    }

    private func note(_ s: String) { notes[s, default: 0] += 1 }

    // MARK: numbers and strings

    private func n(_ v: CGFloat, _ p: Int? = nil) -> String {
        let p = p ?? precision
        let m = pow(10, Double(p))
        var r = (Double(v) * m).rounded() / m
        if r == 0 { r = 0 }
        if r == r.rounded(), abs(r) < 1e15 { return String(Int(r)) }
        var s = String(format: "%.\(p)f", r)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasPrefix("0.") { s.removeFirst() } else if s.hasPrefix("-0.") { s = "-" + s.dropFirst(2) }
        return s
    }

    private func esc(_ s: String) -> String {
        var o = ""
        for u in s.unicodeScalars {
            switch u {
            case "&": o += "&amp;"
            case "<": o += "&lt;"
            case ">": o += "&gt;"
            case "\"": o += "&quot;"
            default: if u.value < 32 && u != "\t" { o += " " } else { o.unicodeScalars.append(u) }
            }
        }
        return o
    }

    // MARK: dictionaries

    private func name(_ d: CGPDFDictionaryRef, _ k: String) -> String? {
        var p: UnsafePointer<CChar>?
        return CGPDFDictionaryGetName(d, k, &p) ? p.map { String(cString: $0) } : nil
    }
    private func num(_ d: CGPDFDictionaryRef, _ k: String) -> CGFloat? { var v: CGPDFReal = 0; return CGPDFDictionaryGetNumber(d, k, &v) ? CGFloat(v) : nil }
    private func int(_ d: CGPDFDictionaryRef, _ k: String) -> Int? { var v: CGPDFInteger = 0; return CGPDFDictionaryGetInteger(d, k, &v) ? Int(v) : nil }
    private func bool(_ d: CGPDFDictionaryRef, _ k: String) -> Bool? { var v: CGPDFBoolean = 0; return CGPDFDictionaryGetBoolean(d, k, &v) ? v != 0 : nil }
    private func dict(_ d: CGPDFDictionaryRef, _ k: String) -> CGPDFDictionaryRef? { var v: CGPDFDictionaryRef?; return CGPDFDictionaryGetDictionary(d, k, &v) ? v : nil }
    private func array(_ d: CGPDFDictionaryRef, _ k: String) -> CGPDFArrayRef? { var v: CGPDFArrayRef?; return CGPDFDictionaryGetArray(d, k, &v) ? v : nil }
    private func stream(_ d: CGPDFDictionaryRef, _ k: String) -> CGPDFStreamRef? { var v: CGPDFStreamRef?; return CGPDFDictionaryGetStream(d, k, &v) ? v : nil }
    private func object(_ d: CGPDFDictionaryRef, _ k: String) -> CGPDFObjectRef? { var v: CGPDFObjectRef?; return CGPDFDictionaryGetObject(d, k, &v) ? v : nil }
    private func nums(_ a: CGPDFArrayRef) -> [CGFloat] {
        (0..<CGPDFArrayGetCount(a)).compactMap { var v: CGPDFReal = 0; return CGPDFArrayGetNumber(a, $0, &v) ? CGFloat(v) : nil }
    }
    private func bytes(_ s: CGPDFStreamRef) -> (Data, CGPDFDataFormat) {
        var fmt = CGPDFDataFormat.raw
        return ((CGPDFStreamCopyData(s, &fmt) as Data?) ?? Data(), fmt)
    }
    private func resource(_ scanner: CGPDFScannerRef, _ category: String, _ name: String) -> CGPDFObjectRef? {
        CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), category, name)
    }

    // MARK: operands

    private func pop(_ s: CGPDFScannerRef) -> CGFloat { var v: CGPDFReal = 0; CGPDFScannerPopNumber(s, &v); return CGFloat(v) }
    private func popName(_ s: CGPDFScannerRef) -> String? { var p: UnsafePointer<CChar>?; return CGPDFScannerPopName(s, &p) ? p.map { String(cString: $0) } : nil }
    private func popAll(_ s: CGPDFScannerRef) -> [CGFloat] {
        var out: [CGFloat] = []; var v: CGPDFReal = 0
        while CGPDFScannerPopNumber(s, &v) { out.insert(CGFloat(v), at: 0) }
        return out
    }
    private func popMatrix(_ s: CGPDFScannerRef) -> CGAffineTransform {
        let f = pop(s), e = pop(s), d = pop(s), c = pop(s), b = pop(s), a = pop(s)
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
    }

    // MARK: paths

    private func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(gs.ctm) }
    private var scale: CGFloat { abs(gs.ctm.a * gs.ctm.d - gs.ctm.b * gs.ctm.c).squareRoot() }

    private func pathD(_ segs: [Seg]) -> String {
        var d = ""
        for s in segs {
            switch s {
            case .move(let p): d += "M\(n(p.x)) \(n(p.y))"
            case .line(let p): d += "L\(n(p.x)) \(n(p.y))"
            case .curve(let a, let b, let c): d += "C\(n(a.x)) \(n(a.y)) \(n(b.x)) \(n(b.y)) \(n(c.x)) \(n(c.y))"
            case .close: d += "Z"
            }
        }
        return d
    }

    private func points(_ segs: [Seg]) -> [CGPoint] {
        var out: [CGPoint] = []
        for s in segs {
            switch s {
            case .move(let p), .line(let p): out.append(p)
            case .curve(let a, let b, let c): out += [a, b, c]
            case .close: break
            }
        }
        return out
    }

    private func bounds(_ pts: [CGPoint]) -> CGRect {
        guard let f = pts.first else { return .null }
        var (x0, y0, x1, y1) = (f.x, f.y, f.x, f.y)
        for p in pts { x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y) }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The path as an upright rectangle, when that is all it is.
    private func asRect(_ segs: [Seg]) -> CGRect? {
        var pts: [CGPoint] = []
        for (i, s) in segs.enumerated() {
            switch s {
            case .move(let p): if i != 0 { return nil }; pts.append(p)
            case .line(let p): pts.append(p)
            case .curve: return nil
            case .close: if i != segs.count - 1 { return nil }
            }
        }
        if pts.count == 5, abs(pts[4].x - pts[0].x) < 0.005, abs(pts[4].y - pts[0].y) < 0.005 { pts.removeLast() }
        guard pts.count == 4 else { return nil }
        let r = bounds(pts)
        guard r.width > 0, r.height > 0 else { return nil }
        for (i, p) in pts.enumerated() {
            let onX = abs(p.x - r.minX) < 0.005 || abs(p.x - r.maxX) < 0.005, onY = abs(p.y - r.minY) < 0.005 || abs(p.y - r.maxY) < 0.005
            guard onX, onY else { return nil }
            let q = pts[(i + 1) % 4]
            guard abs(p.x - q.x) < 0.005 || abs(p.y - q.y) < 0.005 else { return nil }
        }
        return r
    }

    /// The outline as a polygon when the shape is convex (so "is this box inside it" is a cheap, exact question).
    private func convexHull(_ segs: [Seg]) -> [CGPoint]? {
        var poly: [CGPoint] = []; var last = CGPoint.zero; var moves = 0
        for s in segs {
            switch s {
            case .move(let p): moves += 1; if moves > 1 { return nil }; poly.append(p); last = p
            case .line(let p): poly.append(p); last = p
            case .curve(let a, let b, let c):
                for i in 1...8 {
                    let t = CGFloat(i) / 8, u = 1 - t
                    poly.append(CGPoint(x: u*u*u*last.x + 3*u*u*t*a.x + 3*u*t*t*b.x + t*t*t*c.x, y: u*u*u*last.y + 3*u*u*t*a.y + 3*u*t*t*b.y + t*t*t*c.y))
                }
                last = c
            case .close: break
            }
        }
        var clean: [CGPoint] = []
        for p in poly where clean.last.map({ hypot($0.x - p.x, $0.y - p.y) > 0.01 }) ?? true { clean.append(p) }
        if let f = clean.first, let l = clean.last, clean.count > 1, hypot(f.x - l.x, f.y - l.y) <= 0.01 { clean.removeLast() }
        guard clean.count >= 3 else { return nil }
        var sign: CGFloat = 0
        for i in 0..<clean.count {
            let a = clean[i], b = clean[(i + 1) % clean.count], c = clean[(i + 2) % clean.count]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if abs(cross) < 1e-6 { continue }
            if sign == 0 { sign = cross > 0 ? 1 : -1 } else if (cross > 0 ? 1 : -1) != sign { return nil }
        }
        return sign == 0 ? nil : clean
    }

    private func inside(_ hull: [CGPoint], _ r: CGRect) -> Bool {
        for p in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)] {
            var sign: CGFloat = 0
            for i in 0..<hull.count {
                let a = hull[i], b = hull[(i + 1) % hull.count]
                let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
                if abs(cross) < 1e-6 { continue }
                if sign == 0 { sign = cross > 0 ? 1 : -1 } else if (cross > 0 ? 1 : -1) != sign { return false }
            }
        }
        return true
    }

    private func clipID(_ shape: ClipShape) -> Int {
        let key: String
        switch shape {
        case .rect(let r): key = "r\(n(r.minX)) \(n(r.minY)) \(n(r.width)) \(n(r.height))"
        case .path(let d, let eo, _, _): key = (eo ? "e" : "p") + d
        }
        if let i = clipLookup[key] { return i }
        clipDefs.append(shape)
        clipLookup[key] = clipDefs.count - 1
        return clipDefs.count - 1
    }

    private func applyPendingClip() {
        guard let evenOdd = pendingClip else { return }
        pendingClip = nil
        guard !segs.isEmpty else { return }
        let id: Int
        if let r = asRect(segs) { id = clipID(.rect(r)) }
        else { id = clipID(.path(d: pathD(segs), evenOdd: evenOdd, bbox: bounds(points(segs)), hull: convexHull(segs))) }
        if !gs.clip.contains(id) { gs.clip.append(id) }
    }

    private func paint(fill: Bool, evenOdd: Bool = false, stroke: Bool, close: Bool = false) {
        if close { segs.append(.close) }
        defer { applyPendingClip(); segs = [] }
        guard !segs.isEmpty else { return }
        var doFill = fill, doStroke = stroke
        if doFill, gs.fillPattern { note("! pattern fill"); doFill = false }
        if doStroke, gs.strokePattern { note("! pattern stroke"); doStroke = false }
        if doFill, gs.fa <= 0 { doFill = false }
        if doStroke, gs.sa <= 0 || gs.lw * scale <= 0 { doStroke = false }
        guard doFill || doStroke else { return }
        flushLine()
        var a = ""
        if doFill {
            a += " fill=\"\(gs.fill.hex)\""
            if gs.fa < 1 { a += " fill-opacity=\"\(n(gs.fa, 3))\"" }
            if evenOdd { a += " fill-rule=\"evenodd\"" }
        } else { a += " fill=\"none\"" }
        var grow: CGFloat = 0
        if doStroke {
            let w = gs.lw * scale
            grow = w * max(1, gs.join == 0 ? gs.miter / 2 : 1)
            a += " stroke=\"\(gs.stroke.hex)\""
            if abs(w - 1) > 0.0005 { a += " stroke-width=\"\(n(w, 3))\"" }
            if gs.sa < 1 { a += " stroke-opacity=\"\(n(gs.sa, 3))\"" }
            if gs.cap == 1 { a += " stroke-linecap=\"round\"" } else if gs.cap == 2 { a += " stroke-linecap=\"square\"" }
            if gs.join == 1 { a += " stroke-linejoin=\"round\"" } else if gs.join == 2 { a += " stroke-linejoin=\"bevel\"" }
            else if abs(gs.miter - 4) > 0.01 { a += " stroke-miterlimit=\"\(n(gs.miter))\"" }
            if !gs.dash.isEmpty, gs.dash.contains(where: { $0 > 0 }) {
                a += " stroke-dasharray=\"\(gs.dash.map { n($0 * scale) }.joined(separator: " "))\""
                if gs.dashPhase != 0 { a += " stroke-dashoffset=\"\(n(gs.dashPhase * scale))\"" }
            }
        }
        let box = bounds(points(segs)).insetBy(dx: -grow, dy: -grow)
        if let r = asRect(segs), !doStroke || segs.contains(where: { if case .close = $0 { return true } else { return false } }) {
            emit("<rect x=\"\(n(r.minX))\" y=\"\(n(r.minY))\" width=\"\(n(r.width))\" height=\"\(n(r.height))\"\(a)/>", box,
                 doFill && !doStroke && !evenOdd ? .fillRect(gs.fill, opacity: gs.fa) : .plain)
        } else {
            emit("<path d=\"\(pathD(segs))\"\(a)/>", box)
        }
        recentText.removeAll()
    }

    private func emit(_ svg: String, _ bbox: CGRect, _ kind: Kind = .plain) {
        nodes.append(.item(svg: gs.mask.map { "<g mask=\"url(#\($0))\">\(svg)</g>" } ?? svg, clip: gs.clip, bbox: bbox, kind: gs.mask == nil ? kind : .plain))
    }

    /// How many times smaller a picture can be kept before it shows: a glow or a blur loses nothing at a fraction of its size.
    private func softFactor(_ img: CGImage, _ w: Int, _ h: Int) -> CGFloat {
        func draw(_ image: CGImage, _ cw: Int, _ ch: Int) -> (CGContext, CGImage)? {
            guard let ctx = CGContext(data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4, space: Self.srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: cw, height: ch))
            guard let out = ctx.makeImage() else { return nil }
            return (ctx, out)
        }
        guard let (full, _) = draw(img, w, h), let a = full.data else { return 1 }
        let ref = UnsafeBufferPointer(start: a.assumingMemoryBound(to: UInt8.self), count: w * h * 4)
        for f in [16, 8, 4, 2] as [CGFloat] {
            let sw = Int((CGFloat(w) / f).rounded()), sh = Int((CGFloat(h) / f).rounded())
            guard sw >= 16, sh >= 16, let (_, small) = draw(img, sw, sh), let (back, _) = draw(small, w, h), let bp = back.data else { continue }
            let got = UnsafeBufferPointer(start: bp.assumingMemoryBound(to: UInt8.self), count: w * h * 4)
            var over = 0, worst = 0
            for i in 0..<(w * h * 4) {
                let d = abs(Int(ref[i]) - Int(got[i]))
                if d > 3 { over += 1 }
                if d > worst { worst = d }
            }
            if worst <= 10, over * 2000 <= w * h * 4 { return f }
        }
        return 1
    }

    private func pictureDef(_ rgba: [UInt8], _ w: Int, _ h: Int, shrink: CGFloat = 1, findSoft: Bool = false) -> String? {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              var out = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: Self.srgb,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        var shrink = shrink, lossy = false
        if findSoft, w * h >= 160 * 160 {
            let f = softFactor(out, w, h)
            if f > 1 {
                note("soft picture, kept \(Int(f)) times smaller")
                lossy = !stride(from: 3, to: rgba.count, by: 4).contains { rgba[$0] != 255 }
                shrink = max(shrink, f)
            }
        }
        if shrink > 1 {
            let sw = max(1, Int((CGFloat(w) / shrink).rounded())), sh = max(1, Int((CGFloat(h) / shrink).rounded()))
            if let ctx = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4, space: Self.srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(out, in: CGRect(x: 0, y: 0, width: sw, height: sh))
                if let small = ctx.makeImage() { out = small }
            }
        }
        let png = NSMutableData()
        if lossy, let ctx = CGContext(data: nil, width: out.width, height: out.height, bitsPerComponent: 8, bytesPerRow: out.width * 4, space: Self.srgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            ctx.draw(out, in: CGRect(x: 0, y: 0, width: out.width, height: out.height))
            if let flat = ctx.makeImage() { out = flat } else { lossy = false }
        } else { lossy = false }
        guard let dest = CGImageDestinationCreateWithData(png as CFMutableData, (lossy ? "public.jpeg" : "public.png") as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, out, lossy ? [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary : nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let b64 = (lossy ? "data:image/jpeg;base64," : "data:image/png;base64,") + (png as Data).base64EncodedString()
        if let hit = images[b64] { return hit }
        let id = "i\(images.count + 1)"
        images[b64] = id
        pixels[id] = (w, h, rgba)
        defs.append("<image id=\"\(id)\" width=\"1\" height=\"1\" preserveAspectRatio=\"none\" href=\"\(b64)\"/>")
        return id
    }

    private func pictureUse(_ id: String, _ t: CGAffineTransform, _ opacity: CGFloat) -> String {
        "<use href=\"#\(id)\" transform=\"matrix(\(n(t.a, 4)) \(n(t.b, 4)) \(n(t.c, 4)) \(n(t.d, 4)) \(n(t.tx)) \(n(t.ty)))\"" + (opacity < 1 ? " opacity=\"\(n(opacity, 3))\"" : "") + "/>"
    }

    /// AppKit tints a glyph by drawing it and then filling its box "source atop". A PDF cannot say "source atop", so the
    /// capture holds a picture followed by a plain filled box. Here the pair becomes what was meant: the picture in that colour.
    private func collapseTint(from start: Int) {
        guard nodes.count == start + 2,
              case .item(_, let clip, let box, .picture(let id, let t, let opacity)) = nodes[start],
              case .item(_, _, let rbox, .fillRect(let tint, let ta)) = nodes[start + 1],
              rbox.insetBy(dx: -0.75, dy: -0.75).contains(box), let px = pixels[id] else { return }
        var rgba = px.rgba
        let c = [tint.r, tint.g, tint.b].map { min(max($0, 0), 1) * 255 }
        for i in 0..<(px.w * px.h) {
            for ch in 0..<3 { rgba[i * 4 + ch] = UInt8((c[ch] * ta + CGFloat(rgba[i * 4 + ch]) * (1 - ta)).rounded()) }
        }
        guard let tinted = pictureDef(rgba, px.w, px.h) else { return }
        nodes.removeLast(2)
        nodes.append(.item(svg: pictureUse(tinted, t, opacity), clip: clip, bbox: box, kind: .picture(id: tinted, t: t, opacity: opacity)))
        note("glyph tinted by the app")
    }

    // MARK: colour

    private func space(named name: String, _ scanner: CGPDFScannerRef) -> Space {
        switch name {
        case "DeviceGray", "G", "CalGray": return Space(cg: nil, n: 1)
        case "DeviceRGB", "RGB", "CalRGB": return Space(cg: nil, n: 3)
        case "DeviceCMYK", "CMYK": return Space(cg: nil, n: 4)
        case "Pattern": return Space(cg: nil, n: 0, pattern: true)
        default: break
        }
        guard let obj = resource(scanner, "ColorSpace", name) else { note("! unknown colour space"); return Space(cg: nil, n: 3) }
        return space(obj, scanner)
    }

    private func space(_ obj: CGPDFObjectRef, _ scanner: CGPDFScannerRef?) -> Space {
        let key = unsafeBitCast(obj, to: Int.self)
        if let hit = spaces[key] { return hit }
        var out = Space(cg: nil, n: 3)
        var nm: UnsafePointer<CChar>?, arr: CGPDFArrayRef?
        if CGPDFObjectGetValue(obj, .name, &nm), let nm {
            switch String(cString: nm) {
            case "DeviceGray", "CalGray": out = Space(cg: nil, n: 1)
            case "DeviceCMYK": out = Space(cg: nil, n: 4)
            case "Pattern": out = Space(cg: nil, n: 0, pattern: true)
            default: out = Space(cg: nil, n: 3)
            }
        } else if CGPDFObjectGetValue(obj, .array, &arr), let arr, CGPDFArrayGetCount(arr) > 0 {
            var kind: UnsafePointer<CChar>?
            CGPDFArrayGetName(arr, 0, &kind)
            switch kind.map({ String(cString: $0) }) ?? "" {
            case "ICCBased":
                var s: CGPDFStreamRef?
                if CGPDFArrayGetStream(arr, 1, &s), let s, let d = CGPDFStreamGetDictionary(s) {
                    out.n = int(d, "N") ?? 3
                    let (data, _) = bytes(s)
                    if let cg = CGColorSpace(iccData: data as CFData), cg.numberOfComponents == out.n { out.cg = cg }
                }
            case "CalGray": out = Space(cg: nil, n: 1)
            case "Pattern": out = Space(cg: nil, n: 0, pattern: true)
            case "Indexed", "Separation", "DeviceN", "Lab": note("! colour space \(String(cString: kind!))"); out = Space(cg: nil, n: 1)
            default: out = Space(cg: nil, n: 3)
            }
        }
        spaces[key] = out
        return out
    }

    private func colour(_ c: [CGFloat], _ sp: Space) -> RGB {
        if let cg = sp.cg, c.count == cg.numberOfComponents, let col = CGColor(colorSpace: cg, components: c + [1]),
           let s = col.converted(to: Self.srgb, intent: .defaultIntent, options: nil), let k = s.components, k.count >= 3 {
            return RGB(r: k[0], g: k[1], b: k[2])
        }
        switch c.count {
        case 1: return RGB(r: c[0], g: c[0], b: c[0])
        case 3: return RGB(r: c[0], g: c[1], b: c[2])
        case 4: return RGB(r: (1 - c[0]) * (1 - c[3]), g: (1 - c[1]) * (1 - c[3]), b: (1 - c[2]) * (1 - c[3]))
        default: return RGB(r: 0, g: 0, b: 0)
        }
    }

    private func setColour(_ s: CGPDFScannerRef, stroke: Bool) {
        // a failed pop still takes the operand, so only ask for a name where the colour space says there is one
        if (stroke ? gs.strokeSpace : gs.fillSpace).pattern { _ = popName(s); if stroke { gs.strokePattern = true } else { gs.fillPattern = true }; return }
        let c = popAll(s)
        if stroke { gs.stroke = colour(c, gs.strokeSpace); gs.strokePattern = gs.strokeSpace.pattern }
        else { gs.fill = colour(c, gs.fillSpace); gs.fillPattern = gs.fillSpace.pattern }
    }

    private func setDevice(_ c: [CGFloat], stroke: Bool) {
        let sp = Space(cg: nil, n: c.count)
        if stroke { gs.strokeSpace = sp; gs.stroke = colour(c, sp); gs.strokePattern = false }
        else { gs.fillSpace = sp; gs.fill = colour(c, sp); gs.fillPattern = false }
    }

    // MARK: gradients

    /// A PDF function of one number, as something that can be asked for its values.
    private func function(_ o: CGPDFObjectRef) -> ((CGFloat) -> [CGFloat])? {
        var d: CGPDFDictionaryRef?, st: CGPDFStreamRef?, arr: CGPDFArrayRef?
        if CGPDFObjectGetValue(o, .stream, &st), let st { d = CGPDFStreamGetDictionary(st) }
        else if CGPDFObjectGetValue(o, .array, &arr), let arr {
            // one function for each output
            var parts: [(CGFloat) -> [CGFloat]] = []
            for i in 0..<CGPDFArrayGetCount(arr) {
                var e: CGPDFObjectRef?
                guard CGPDFArrayGetObject(arr, i, &e), let e, let f = function(e) else { return nil }
                parts.append(f)
            }
            return { x in parts.flatMap { $0(x) } }
        } else if !CGPDFObjectGetValue(o, .dictionary, &d) { return nil }
        guard let d else { return nil }
        let domain = array(d, "Domain").map(nums) ?? [0, 1]
        guard domain.count >= 2 else { return nil }
        func held(_ x: CGFloat) -> CGFloat { min(max(x, domain[0]), domain[1]) }
        switch int(d, "FunctionType") {
        case 0:
            guard let st, let count = (array(d, "Size").map(nums) ?? []).first.map({ Int($0) }), count > 0 else { return nil }
            let bits = int(d, "BitsPerSample") ?? 8
            let range = array(d, "Range").map(nums) ?? []
            let outs = max(1, range.count / 2)
            let data = [UInt8](bytes(st).0)
            guard bits == 8 || bits == 16, data.count >= count * outs * bits / 8 else { return nil }
            let decode = array(d, "Decode").map(nums) ?? range
            let encode = array(d, "Encode").map(nums) ?? [0, CGFloat(count - 1)]
            return { x in
                var e = domain[1] > domain[0] ? encode[0] + (held(x) - domain[0]) / (domain[1] - domain[0]) * (encode[1] - encode[0]) : 0
                e = min(max(e, 0), CGFloat(count - 1))
                let i0 = Int(e.rounded(.down)), i1 = min(i0 + 1, count - 1), f = e - CGFloat(i0)
                return (0..<outs).map { k in
                    func sample(_ i: Int) -> CGFloat {
                        bits == 8 ? CGFloat(data[i * outs + k]) / 255 : CGFloat(Int(data[(i * outs + k) * 2]) << 8 | Int(data[(i * outs + k) * 2 + 1])) / 65535
                    }
                    let v = sample(i0) * (1 - f) + sample(i1) * f
                    let lo = decode.count > 2 * k + 1 ? decode[2 * k] : 0, hi = decode.count > 2 * k + 1 ? decode[2 * k + 1] : 1
                    return lo + v * (hi - lo)
                }
            }
        case 2:
            let c0 = array(d, "C0").map(nums) ?? [0], c1 = array(d, "C1").map(nums) ?? [1], power = num(d, "N") ?? 1
            guard c0.count == c1.count else { return nil }
            return { x in let t = pow(held(x), power); return zip(c0, c1).map { $0 + t * ($1 - $0) } }
        case 3:
            guard let fs = array(d, "Functions") else { return nil }
            let limits = array(d, "Bounds").map(nums) ?? [], encode = array(d, "Encode").map(nums) ?? []
            var parts: [(CGFloat) -> [CGFloat]] = []
            for i in 0..<CGPDFArrayGetCount(fs) {
                var e: CGPDFObjectRef?
                guard CGPDFArrayGetObject(fs, i, &e), let e, let f = function(e) else { return nil }
                parts.append(f)
            }
            guard !parts.isEmpty else { return nil }
            return { x in
                let x = held(x)
                var k = 0
                while k < limits.count, x >= limits[k] { k += 1 }
                k = min(k, parts.count - 1)
                let lo = k == 0 ? domain[0] : limits[k - 1], hi = k < limits.count ? limits[k] : domain[1]
                let e0 = encode.count > 2 * k + 1 ? encode[2 * k] : 0, e1 = encode.count > 2 * k + 1 ? encode[2 * k + 1] : 1
                return parts[k](e0 + (hi > lo ? (x - lo) / (hi - lo) : 0) * (e1 - e0))
            }
        default: return nil
        }
    }

    /// The SVG gradient for a PDF shading, laid out in the space the shading is measured in.
    private func gradient(_ d: CGPDFDictionaryRef, _ scanner: CGPDFScannerRef?, space m: CGAffineTransform) -> String? {
        let type = int(d, "ShadingType") ?? 0
        guard type == 2 || type == 3, let c = array(d, "Coords").map(nums), c.count == (type == 2 ? 4 : 6),
              let fo = object(d, "Function"), let f = function(fo) else { return nil }
        var sp = Space(cg: nil, n: 3)
        if let o = object(d, "ColorSpace") { sp = space(o, scanner) }
        let dom = array(d, "Domain").map(nums) ?? [0, 1]
        var extend = [false, false]
        if let e = array(d, "Extend") {
            for i in 0..<min(2, CGPDFArrayGetCount(e)) { var v: CGPDFBoolean = 0; if CGPDFArrayGetBoolean(e, i, &v) { extend[i] = v != 0 } }
        }
        // the colours along the way, then only as many stops as it takes to say them
        let steps = 256
        let all: [(t: CGFloat, c: RGB)] = (0...steps).map { i in
            let t = CGFloat(i) / CGFloat(steps)
            return (t, colour(f(dom[0] + t * ((dom.count > 1 ? dom[1] : 1) - dom[0])), sp))
        }
        var keep = [Bool](repeating: false, count: all.count)
        keep[0] = true; keep[steps] = true
        var todo = [(0, steps)]
        while let (a, b) = todo.popLast() {
            guard b > a + 1 else { continue }
            var worst: CGFloat = 0, at = a
            for i in (a + 1)..<b {
                let u = (all[i].t - all[a].t) / (all[b].t - all[a].t)
                func off(_ k: KeyPath<RGB, CGFloat>) -> CGFloat { abs(all[a].c[keyPath: k] + u * (all[b].c[keyPath: k] - all[a].c[keyPath: k]) - all[i].c[keyPath: k]) }
                let e = max(off(\.r), off(\.g), off(\.b))
                if e > worst { worst = e; at = i }
            }
            if worst > 1.0 / 255 { keep[at] = true; todo.append((a, at)); todo.append((at, b)) }
        }
        var stops = ""
        if !extend[0] { stops += "<stop offset=\"0\" stop-color=\"\(all[0].c.hex)\" stop-opacity=\"0\"/>" }
        for (i, p) in all.enumerated() where keep[i] { stops += "<stop offset=\"\(n(p.t, 4))\" stop-color=\"\(p.c.hex)\"/>" }
        if !extend[1] { stops += "<stop offset=\"1\" stop-color=\"\(all[steps].c.hex)\" stop-opacity=\"0\"/>" }
        let t = "gradientTransform=\"matrix(\(n(m.a, 5)) \(n(m.b, 5)) \(n(m.c, 5)) \(n(m.d, 5)) \(n(m.tx, 3)) \(n(m.ty, 3)))\""
        func v(_ x: CGFloat) -> String { n(x, 4) }
        let body = type == 2
            ? "<linearGradient id=\"@\" gradientUnits=\"userSpaceOnUse\" x1=\"\(v(c[0]))\" y1=\"\(v(c[1]))\" x2=\"\(v(c[2]))\" y2=\"\(v(c[3]))\" \(t)>\(stops)</linearGradient>"
            : "<radialGradient id=\"@\" gradientUnits=\"userSpaceOnUse\" fx=\"\(v(c[0]))\" fy=\"\(v(c[1]))\" fr=\"\(v(c[2]))\" cx=\"\(v(c[3]))\" cy=\"\(v(c[4]))\" r=\"\(v(c[5]))\" \(t)>\(stops)</radialGradient>"
        if let hit = gradients[body] { return hit }
        let id = "G\(gradients.count + 1)"
        gradients[body] = id
        defs.append(body.replacingOccurrences(of: "id=\"@\"", with: "id=\"\(id)\""))
        return id
    }

    /// What the clips in force leave of the picture.
    private func clipBounds(_ chain: [Int]) -> CGRect {
        var r = CGRect(origin: .zero, size: size)
        for id in chain {
            switch clipDefs[id] {
            case .rect(let c): r = r.intersection(c)
            case .path(_, _, let b, _): r = r.intersection(b)
            }
        }
        return r
    }

    /// "sh": the gradient, over everything the clips leave.
    private func shade(_ s: CGPDFScannerRef) {
        guard let nm = popName(s), let obj = resource(s, "Shading", nm) else { return }
        var d: CGPDFDictionaryRef?, st: CGPDFStreamRef?
        if CGPDFObjectGetValue(obj, .stream, &st), let st { d = CGPDFStreamGetDictionary(st) } else { CGPDFObjectGetValue(obj, .dictionary, &d) }
        guard let d, let id = gradient(d, s, space: gs.ctm) else { note("! gradient of a kind that is not carried over"); return }
        flushLine()
        let r = clipBounds(gs.clip)
        guard !r.isNull, !r.isEmpty, gs.fa > 0 else { return }
        emit("<rect x=\"\(n(r.minX))\" y=\"\(n(r.minY))\" width=\"\(n(r.width))\" height=\"\(n(r.height))\" fill=\"url(#\(id))\"" + (gs.fa < 1 ? " fill-opacity=\"\(n(gs.fa, 3))\"" : "") + "/>", r)
        note("gradient")
        recentText.removeAll()
    }

    // MARK: graphics state dictionary

    private func extGState(_ s: CGPDFScannerRef) {
        guard let nm = popName(s), let obj = resource(s, "ExtGState", nm) else { return }
        var d: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(obj, .dictionary, &d), let d else { return }
        if let v = num(d, "ca") { gs.fa = v }
        if let v = num(d, "CA") { gs.sa = v }
        if let v = num(d, "LW") { gs.lw = v }
        if let v = int(d, "LC") { gs.cap = v }
        if let v = int(d, "LJ") { gs.join = v }
        if let v = num(d, "ML") { gs.miter = v }
        if let bm = name(d, "BM"), bm != "Normal", bm != "Compatible" { note("! blend mode \(bm)") }
        if let m = name(d, "SMask") { if m == "None" { gs.mask = nil } }
        else if let m = dict(d, "SMask"), let g = stream(m, "G") {
            flushLine()
            let saved = (nodes, gs, stack, segs, pendingClip, line, recentText, marks)
            nodes = []; gs.clip = []; gs.mask = nil; gs.fa = 1; gs.sa = 1; stack = []; segs = []; pendingClip = nil; line = nil
            form(g, parent: CGPDFScannerGetContentStream(s))
            flushLine()
            let body = serialize(nodes)
            (nodes, gs, stack, segs, pendingClip, line, recentText, marks) = saved
            maskCount += 1
            let id = "m\(maskCount)"
            let alpha = name(m, "S") == "Alpha"
            defs.append("<mask id=\"\(id)\" maskUnits=\"userSpaceOnUse\" x=\"0\" y=\"0\" width=\"\(n(size.width))\" height=\"\(n(size.height))\"\(alpha ? " mask-type=\"alpha\"" : "")>\(body)</mask>")
            gs.mask = id
            note("soft mask")
        }
    }

    // MARK: shadows

    /// CoreGraphics writes a shadow twice: as its values (colour, offset, blur) and, for readers that ignore those, as pixels.
    private func shadow(_ o: CGPDFObjectRef, _ s: CGPDFScannerRef) -> Shadow? {
        var d: CGPDFDictionaryRef?
        var p: UnsafePointer<CChar>?
        if CGPDFObjectGetValue(o, .name, &p), let p {
            guard let r = resource(s, "Properties", String(cString: p)), CGPDFObjectGetValue(r, .dictionary, &d) else { return nil }
        } else if !CGPDFObjectGetValue(o, .dictionary, &d) { return nil }
        guard let d, let st = dict(d, "Style"), name(st, "Subtype") == "Shadow", let c = array(st, "Color").map(nums), !c.isEmpty else { return nil }
        let off = array(st, "Offset").map(nums) ?? []
        let comps = Array(c.dropLast())
        var rgb = RGB(r: 0, g: 0, b: 0)
        if let cs = object(st, "ColorSpace") { rgb = colour(comps, space(cs, s)) }
        else if comps.count == 3 { rgb = RGB(r: comps[0], g: comps[1], b: comps[2]) }
        else if comps.count == 1 { rgb = RGB(r: comps[0], g: comps[0], b: comps[0]) }
        // offset and blur are in points whatever the scale of the capture; the blur is twice the deviation
        return Shadow(dx: off.count > 0 ? off[0] : 0, dy: off.count > 1 ? -off[1] : 0, sigma: (num(st, "Radius") ?? 0) / 2, colour: rgb, alpha: c.last ?? 1)
    }

    private var inShadowPixels: Bool {
        guard let k = marks.lastIndex(where: { $0.tag == "AAPL:StyleContent" }), k > 0 else { return false }
        return marks[k - 1].shadow != nil
    }

    private func endMark() {
        guard let m = marks.popLast() else { return }
        if m.tag == "AAPL:StyleContent", marks.last?.shadow != nil {
            flushLine()
            if m.start < nodes.count { nodes.removeSubrange(m.start...) }      // the pixels; the filter draws the shadow instead
        } else if let sh = m.shadow {
            flushLine()
            guard nodes.count > m.start else { return }
            var box = CGRect.null
            for node in nodes[m.start...] { if case .item(_, _, let b, _) = node { box = box.union(b) } }
            let pad = sh.sigma * 3 + 2
            var region = CGRect(origin: .zero, size: size)
            if !box.isNull, !box.isInfinite {
                region = box.insetBy(dx: -pad, dy: -pad).union(box.offsetBy(dx: sh.dx, dy: sh.dy).insetBy(dx: -pad, dy: -pad)).intersection(region).integral
            }
            guard !region.isNull, !region.isEmpty else { return }
            let key = "\(region)|\(n(sh.dx)) \(n(sh.dy)) \(n(sh.sigma))|\(sh.colour.hex)|\(n(sh.alpha, 3))"
            let id: String
            if let hit = filters[key] { id = hit } else {
                id = "f\(filters.count + 1)"
                filters[key] = id
                defs.append("<filter id=\"\(id)\" filterUnits=\"userSpaceOnUse\" x=\"\(n(region.minX))\" y=\"\(n(region.minY))\" width=\"\(n(region.width))\" height=\"\(n(region.height))\" color-interpolation-filters=\"sRGB\">"
                    + "<feDropShadow dx=\"\(n(sh.dx))\" dy=\"\(n(sh.dy))\" stdDeviation=\"\(n(sh.sigma))\" flood-color=\"\(sh.colour.hex)\" flood-opacity=\"\(n(sh.alpha, 3))\"/></filter>")
            }
            nodes.insert(.open("<g filter=\"url(#\(id))\">", clip: m.clip, bbox: region), at: m.start)
            nodes.append(.close)
            note("shadow, as a filter")
        }
    }

    // MARK: images and forms

    private func xobject(_ s: CGPDFScannerRef) {
        guard let nm = popName(s), let obj = resource(s, "XObject", nm) else { return }
        var st: CGPDFStreamRef?
        guard CGPDFObjectGetValue(obj, .stream, &st), let st, let d = CGPDFStreamGetDictionary(st) else { return }
        flushLine()
        if let k = marks.indices.last, marks[k].shadow != nil, marks[k].clip == nil { marks[k].clip = gs.clip }
        if name(d, "Subtype") == "Image" { if !inShadowPixels { image(st, d) } }
        else if name(d, "Subtype") == "Form" {
            let group = dict(d, "Group") != nil && (gs.fa < 1 || gs.mask != nil)
            stack.append(gs)
            if group {
                var tag = "<g"
                if gs.fa < 1 { tag += " opacity=\"\(n(gs.fa, 3))\"" }
                if let m = gs.mask { tag += " mask=\"url(#\(m))\"" }
                nodes.append(.open(tag + ">", clip: nil, bbox: .infinite))
                gs.fa = 1; gs.sa = 1; gs.mask = nil
                note("transparency group")
            }
            let start = nodes.count
            form(st, parent: CGPDFScannerGetContentStream(s))
            flushLine()
            collapseTint(from: start)
            if group { nodes.append(.close) }
            gs = stack.removeLast()
        }
        recentText.removeAll()
    }

    private func form(_ st: CGPDFStreamRef, parent: CGPDFContentStreamRef) {
        guard let d = CGPDFStreamGetDictionary(st) else { return }
        if let m = array(d, "Matrix").map(nums), m.count == 6 {
            gs.ctm = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]).concatenating(gs.ctm)
        }
        if let b = array(d, "BBox").map(nums), b.count == 4 {
            let saved = (segs, pendingClip)
            segs = [.move(P(b[0], b[1])), .line(P(b[2], b[1])), .line(P(b[2], b[3])), .line(P(b[0], b[3])), .close]
            pendingClip = false
            applyPendingClip()
            (segs, pendingClip) = saved
        }
        guard let res = dict(d, "Resources") ?? pageResources else { return }
        let (savedTm, savedTlm, savedSegs, savedPending) = (tm, tlm, segs, pendingClip)
        segs = []; pendingClip = nil
        let cs = CGPDFContentStreamCreateWithStream(st, res, parent)
        scan(cs)
        CGPDFContentStreamRelease(cs)
        (tm, tlm, segs, pendingClip) = (savedTm, savedTlm, savedSegs, savedPending)
    }

    private func gray8(_ st: CGPDFStreamRef, _ w: Int, _ h: Int) -> [UInt8]? {
        guard let d = CGPDFStreamGetDictionary(st) else { return nil }
        let mw = int(d, "Width") ?? 0, mh = int(d, "Height") ?? 0, bpc = int(d, "BitsPerComponent") ?? 8
        let (data, fmt) = bytes(st)
        guard mw > 0, mh > 0, fmt == .raw, bpc == 8 || bpc == 16, data.count >= mw * mh * bpc / 8 else { return nil }
        var info = CGImageAlphaInfo.none.rawValue
        if bpc == 16 { info |= CGBitmapInfo.byteOrder16Big.rawValue }
        guard let provider = CGDataProvider(data: data as CFData),
              let img = CGImage(width: mw, height: mh, bitsPerComponent: bpc, bitsPerPixel: bpc, bytesPerRow: mw * bpc / 8, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = mw == w && mh == h ? .none : .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = ctx.data else { return nil }
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: w * h))
    }

    private func image(_ st: CGPDFStreamRef, _ d: CGPDFDictionaryRef) {
        let w = int(d, "Width") ?? 0, h = int(d, "Height") ?? 0, bpc = int(d, "BitsPerComponent") ?? 8
        let (data, fmt) = bytes(st)
        guard w > 0, h > 0 else { return }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        let stencil = bool(d, "ImageMask") ?? false
        if stencil {
            let rowBytes = (w + 7) / 8
            guard fmt == .raw, data.count >= rowBytes * h else { note("! image mask"); return }
            let invert = (array(d, "Decode").map(nums) ?? [0, 1]).first == 1
            let c = [UInt8((min(max(gs.fill.r, 0), 1) * 255).rounded()), UInt8((min(max(gs.fill.g, 0), 1) * 255).rounded()), UInt8((min(max(gs.fill.b, 0), 1) * 255).rounded())]
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                for y in 0..<h { for x in 0..<w {
                    let bit = (raw[y * rowBytes + x / 8] >> (7 - UInt8(x % 8))) & 1
                    let on = (bit == 0) != invert
                    let o = (y * w + x) * 4
                    rgba[o] = c[0]; rgba[o + 1] = c[1]; rgba[o + 2] = c[2]; rgba[o + 3] = on ? 255 : 0
                } }
            }
        } else {
            var source: CGImage?
            if fmt == .jpegEncoded || fmt == .JPEG2000 {
                if let src = CGImageSourceCreateWithData(data as CFData, nil) { source = CGImageSourceCreateImageAtIndex(src, 0, nil) }
            } else {
                var sp = Space(cg: nil, n: 3)
                if let o = object(d, "ColorSpace") { sp = space(o, nil) }
                let cg = sp.cg ?? (sp.n == 1 ? CGColorSpaceCreateDeviceGray() : sp.n == 4 ? CGColorSpaceCreateDeviceCMYK() : Self.srgb)
                let row = (w * sp.n * bpc + 7) / 8
                var info = CGImageAlphaInfo.none.rawValue
                if bpc == 16 { info |= CGBitmapInfo.byteOrder16Big.rawValue }
                if data.count >= row * h, let provider = CGDataProvider(data: data as CFData) {
                    source = CGImage(width: w, height: h, bitsPerComponent: bpc, bitsPerPixel: bpc * sp.n, bytesPerRow: row, space: cg,
                                     bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
                }
            }
            guard let source, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: Self.srgb,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { note("! image not decoded"); return }
            ctx.interpolationQuality = .none
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let p = ctx.data else { return }
            let px = UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: w * h * 4)
            for i in 0..<(w * h) { rgba[i * 4] = px[i * 4]; rgba[i * 4 + 1] = px[i * 4 + 1]; rgba[i * 4 + 2] = px[i * 4 + 2] }
            if let sm = stream(d, "SMask") {
                if let a = gray8(sm, w, h) { for i in 0..<(w * h) { rgba[i * 4 + 3] = a[i] } } else { note("! image alpha") }
            }
        }
        let soft = marks.contains { $0.tag == "AAPL:StyleContent" }
        guard let id = pictureDef(rgba, w, h, shrink: soft ? captureScale : 1, findSoft: true) else { return }
        note(soft ? "shadow, kept as a soft picture" : "picture")
        let t = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1).concatenating(gs.ctm)
        let box = bounds([CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)].map { $0.applying(t) })
        emit(pictureUse(id, t, gs.fa), box, .picture(id: id, t: t, opacity: gs.fa))
    }

    // MARK: text

    private func font(_ s: CGPDFScannerRef, _ nm: String) -> Font? {
        guard let obj = resource(s, "Font", nm) else { return nil }
        let key = unsafeBitCast(obj, to: Int.self)
        if let hit = fonts[key] { return hit }
        var d: CGPDFDictionaryRef?
        guard CGPDFObjectGetValue(obj, .dictionary, &d), let d else { return nil }
        let f = Font()
        var ps = name(d, "BaseFont") ?? "Unknown"
        var desc = dict(d, "FontDescriptor")
        if name(d, "Subtype") == "Type0" {
            f.twoByte = true
            if let a = array(d, "DescendantFonts") {
                var dd: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(a, 0, &dd), let dd {
                    desc = dict(dd, "FontDescriptor") ?? desc
                    if let map = stream(dd, "CIDToGIDMap") { f.cidToGID = [UInt8](bytes(map).0) }
                    f.defaultWidth = (num(dd, "DW") ?? 1000) / 1000
                    if let wa = array(dd, "W") {
                        var i = 0; let count = CGPDFArrayGetCount(wa)
                        while i < count {
                            var first: CGPDFInteger = 0
                            guard CGPDFArrayGetInteger(wa, i, &first) else { break }
                            var list: CGPDFArrayRef?
                            if i + 1 < count, CGPDFArrayGetArray(wa, i + 1, &list), let list {
                                for (k, w) in nums(list).enumerated() { f.cidWidths[Int(first) + k] = w / 1000 }
                                i += 2
                            } else {
                                var last: CGPDFInteger = 0; var w: CGPDFReal = 0
                                guard i + 2 < count, CGPDFArrayGetInteger(wa, i + 1, &last), CGPDFArrayGetNumber(wa, i + 2, &w) else { break }
                                if last >= first, last - first < 70000 { for c in Int(first)...Int(last) { f.cidWidths[c] = CGFloat(w) / 1000 } }
                                i += 3
                            }
                        }
                    }
                }
            }
        } else {
            f.first = int(d, "FirstChar") ?? 0
            if let w = array(d, "Widths") { f.widths = nums(w).map { $0 / 1000 } }
            switch name(d, "Encoding") {
            case "WinAnsiEncoding": f.encoding = .windowsCP1252
            case "MacRomanEncoding": f.encoding = .macOSRoman
            default:
                if let e = dict(d, "Encoding") {
                    f.encoding = name(e, "BaseEncoding") == "WinAnsiEncoding" ? .windowsCP1252 : .macOSRoman
                    if array(e, "Differences") != nil { note("! font encoding differences") }
                }
            }
        }
        if let desc {
            if let a = num(desc, "Ascent"), a > 0 { f.ascent = a / 1000 }
            if let de = num(desc, "Descent"), de < 0 { f.descent = -de / 1000 }
            if let nm = name(desc, "FontName") { ps = nm }
            if let mw = num(desc, "MaxWidth"), mw > 0, !f.twoByte, f.widths.isEmpty { f.defaultWidth = mw / 1000 }
        }
        if let tu = stream(d, "ToUnicode") { f.toUnicode = cmap(String(decoding: bytes(tu).0, as: UTF8.self)) }
        else if f.encoding == nil { f.encoding = .macOSRoman; if !shapes { note("! font without a character map") } }
        if shapes, let desc {
            for key in ["FontFile2", "FontFile3", "FontFile"] {
                guard let st = stream(desc, key) else { continue }
                let data = bytes(st).0
                guard let provider = CGDataProvider(data: data as CFData), let cg = CGFont(provider) else { continue }
                f.program = CTFontCreateWithGraphicsFont(cg, 1000, nil, nil)
                if f.twoByte { if key == "FontFile3" { f.cidGlyph = Self.cffCharset(data) } }
                else if let table = cg.table(for: 0x636d6170) as Data? { f.codeGlyph = Self.charMap(table) }
                break
            }
            if f.program == nil { note("! font \(ps) has no program in the PDF") }
        }
        f.postScript = ps.split(separator: "+").last.map(String.init) ?? ps
        f.css = css(ps)
        f.web = f.css.contains("JetBrains Mono")
        note("font \(ps.split(separator: "+").last.map(String.init) ?? ps)")
        fonts[key] = f
        return f
    }

    /// The code-to-text table of a font, from its ToUnicode map.
    private func cmap(_ text: String) -> [Int: String] {
        var out: [Int: String] = [:]
        func hexTokens(_ s: Substring) -> [[UInt8]] {
            var toks: [[UInt8]] = []; var cur: [UInt8]?; var half: UInt8?
            for ch in s.utf8 {
                if ch == UInt8(ascii: "<") { cur = []; half = nil }
                else if ch == UInt8(ascii: ">") { if let c = cur { toks.append(c) }; cur = nil }
                else if cur != nil {
                    let v: UInt8
                    switch ch {
                    case 48...57: v = ch - 48
                    case 65...70: v = ch - 55
                    case 97...102: v = ch - 87
                    default: continue
                    }
                    if let h = half { cur!.append(h << 4 | v); half = nil } else { half = v }
                }
            }
            return toks
        }
        func code(_ b: [UInt8]) -> Int { b.reduce(0) { $0 << 8 | Int($1) } }
        func str(_ b: [UInt8]) -> String {
            var units: [UInt16] = []
            var i = 0
            while i + 1 < b.count { units.append(UInt16(b[i]) << 8 | UInt16(b[i + 1])); i += 2 }
            return String(decoding: units, as: UTF16.self)
        }
        var rest = text[...]
        while let r = rest.range(of: "beginbfchar") {
            guard let e = rest.range(of: "endbfchar", range: r.upperBound..<rest.endIndex) else { break }
            let t = hexTokens(rest[r.upperBound..<e.lowerBound])
            var i = 0
            while i + 1 < t.count { out[code(t[i])] = str(t[i + 1]); i += 2 }
            rest = rest[e.upperBound...]
        }
        rest = text[...]
        while let r = rest.range(of: "beginbfrange") {
            guard let e = rest.range(of: "endbfrange", range: r.upperBound..<rest.endIndex) else { break }
            for row in rest[r.upperBound..<e.lowerBound].split(separator: "\n") {
                let t = hexTokens(row)
                guard t.count >= 3 else { continue }
                let lo = code(t[0]), hi = code(t[1])
                guard hi >= lo, hi - lo < 70000 else { continue }
                if row.contains("[") {
                    for (k, b) in t.dropFirst(2).enumerated() where lo + k <= hi { out[lo + k] = str(b) }
                } else {
                    var units: [UInt16] = []
                    var i = 0
                    while i + 1 < t[2].count { units.append(UInt16(t[2][i]) << 8 | UInt16(t[2][i + 1])); i += 2 }
                    guard !units.isEmpty else { continue }
                    for c in lo...hi {
                        var u = units
                        u[u.count - 1] = u[u.count - 1] &+ UInt16(c - lo)
                        out[c] = String(decoding: u, as: UTF16.self)
                    }
                }
            }
            rest = rest[e.upperBound...]
        }
        return out
    }

    private func css(_ postScript: String) -> String {
        var nm = postScript
        if let plus = nm.firstIndex(of: "+"), nm.distance(from: nm.startIndex, to: plus) == 6 { nm = String(nm[nm.index(after: plus)...]) }
        let parts = nm.split(separator: "-", maxSplits: 1).map(String.init)
        let base = parts.first ?? nm, style = (parts.count > 1 ? parts[1] : "Regular").lowercased()
        var weight = 400
        for (k, w) in [("thin", 100), ("hairline", 100), ("extralight", 200), ("ultralight", 200), ("semibold", 600), ("demibold", 600), ("extrabold", 800),
                       ("ultrabold", 800), ("light", 300), ("medium", 500), ("bold", 700), ("black", 900), ("heavy", 900)] where style.contains(k) { weight = w; break }
        let italic = style.contains("italic") || style.contains("oblique")
        let family: String
        switch base {
        case "JetBrainsMono", "JetBrainsMonoNL": family = "'JetBrains Mono',ui-monospace,Menlo,monospace"
        case "IBMPlexMono": family = "'IBM Plex Mono',ui-monospace,monospace"
        case "InstrumentSans": family = "'Instrument Sans',system-ui,sans-serif"
        case "Fraunces": family = "Fraunces,Georgia,serif"
        case "Menlo", "SFMono", ".SFNSMono", "Monaco": family = "ui-monospace,'SF Mono',Menlo,monospace"
        default:
            if base.hasPrefix(".SF") || base.hasPrefix(".AppleSystem") || base.hasPrefix("SFPro") || base.hasPrefix(".Helvetica") {
                family = "system-ui,-apple-system,'Helvetica Neue',sans-serif"
            } else {
                var spaced = ""
                for ch in base { if ch.isUppercase, let l = spaced.last, l.isLowercase { spaced.append(" ") }; spaced.append(ch) }
                family = "'\(spaced)',system-ui,sans-serif"
            }
        }
        return "\(italic ? "italic " : "")\(weight) {size}px \(family)"
    }

    private func cls(_ css: String) -> String {
        if let c = classes[css] { return c }
        var i = classOrder.count, name = ""
        repeat { name = String(UnicodeScalar(UInt8(97 + i % 26))) + name; i = i / 26 - 1 } while i >= 0
        classes[css] = name
        classOrder.append(css)
        return name
    }

    private func outlineFont(_ f: Font) -> CTFont? {
        if let hit = outlines[f.postScript] { return hit }
        let font = CTFontCreateWithName(f.postScript as CFString, 1000, nil)
        let ok = (CTFontCopyPostScriptName(font) as String) == f.postScript
        if !ok, !shapes { note("! font \(f.postScript) is not on this Mac, its text is left as text") }
        outlines[f.postScript] = ok ? font : nil
        return ok ? font : nil
    }

    /// Text in a font the page will not have (a system fallback for one odd character): its glyphs, as shapes.
    private func showOutlined(_ f: Font, _ font: CTFont, _ b: UnsafeBufferPointer<UInt8>) {
        flushLine()
        var d = "", box = CGRect.null
        var i = 0
        let actual: String? = marks.lastIndex(where: { $0.actual != nil }).flatMap { k in
            defer { marks[k].used = true }
            return marks[k].used ? "" : marks[k].actual
        }
        var first = true
        while i < b.count {
            var code = Int(b[i]); i += 1
            if f.twoByte, i < b.count { code = code << 8 | Int(b[i]); i += 1 }
            let text = actual.map { first ? $0 : "" } ?? f.text(code)
            first = false
            let m = CGAffineTransform(a: gs.fs * gs.tz / 1000, b: 0, c: 0, d: gs.fs / 1000, tx: 0, ty: gs.rise).concatenating(tm).concatenating(gs.ctm)
            var units = Array(text.utf16)
            var glyphs = [CGGlyph](repeating: 0, count: units.count)
            if !units.isEmpty, CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count), let g = glyphs.first, g != 0 {
                var t = m
                if let path = CTFontCreatePathForGlyph(font, g, &t) {
                    path.applyWithBlock { e in
                        let p = e.pointee.points
                        switch e.pointee.type {
                        case .moveToPoint: d += "M\(self.n(p[0].x)) \(self.n(p[0].y))"
                        case .addLineToPoint: d += "L\(self.n(p[0].x)) \(self.n(p[0].y))"
                        case .addQuadCurveToPoint: d += "Q\(self.n(p[0].x)) \(self.n(p[0].y)) \(self.n(p[1].x)) \(self.n(p[1].y))"
                        case .addCurveToPoint: d += "C\(self.n(p[0].x)) \(self.n(p[0].y)) \(self.n(p[1].x)) \(self.n(p[1].y)) \(self.n(p[2].x)) \(self.n(p[2].y))"
                        case .closeSubpath: d += "Z"
                        @unknown default: break
                        }
                    }
                    box = box.union(path.boundingBoxOfPath)
                }
            } else if !text.isEmpty, text != " " { note("! a character has no shape in \(f.postScript)") }
            var tx = f.width(code) * gs.fs + gs.tc
            if !f.twoByte, code == 32 { tx += gs.tw }
            tm = CGAffineTransform(translationX: tx * gs.tz, y: 0).concatenating(tm)
        }
        guard !d.isEmpty, gs.tr != 3, gs.tr != 7 else { return }
        emit("<path d=\"\(d)\" fill=\"\(gs.fill.hex)\"" + (gs.fa < 1 ? " fill-opacity=\"\(n(gs.fa, 3))\"" : "") + "/>", box)
        note("characters from \(f.postScript), drawn as shapes")
    }

    private func show(_ str: CGPDFStringRef) {
        guard let f = gs.font else { return }
        let len = CGPDFStringGetLength(str)
        guard len > 0, let p = CGPDFStringGetBytePtr(str) else { return }
        let b = UnsafeBufferPointer(start: p, count: len)
        if shapes { showShapes(f, b); return }
        if !f.web, let font = outlineFont(f) { showOutlined(f, font, b); return }
        let start = CGAffineTransform(a: gs.fs * gs.tz, b: 0, c: 0, d: gs.fs, tx: 0, ty: gs.rise).concatenating(tm).concatenating(gs.ctm)
        var text = ""
        var i = 0
        while i < len {
            var code = Int(b[i]); i += 1
            if f.twoByte, i < len { code = code << 8 | Int(b[i]); i += 1 }
            text += f.text(code)
            var tx = f.width(code) * gs.fs + gs.tc
            if !f.twoByte, code == 32 { tx += gs.tw }
            tm = CGAffineTransform(translationX: tx * gs.tz, y: 0).concatenating(tm)
        }
        if let k = marks.lastIndex(where: { $0.actual != nil }) {
            text = marks[k].used ? "" : (marks[k].actual ?? "")
            marks[k].used = true
        }
        let end = CGPoint(x: 0, y: gs.rise).applying(tm).applying(gs.ctm)
        guard gs.tr != 3, gs.tr != 7 else { return }
        if gs.tr != 0 { note("! text drawn as an outline") }
        if gs.fillPattern { note("! pattern text") }
        let size = hypot(start.c, start.d)
        guard size > 0 else { return }
        let piece = Piece(text: text, cls: cls(f.css.replacingOccurrences(of: "{size}", with: n(size, 3))), fill: gs.fill.hex, opacity: gs.fa)
        if var l = line, l.clip == gs.clip, l.mask == gs.mask,
           abs(l.m.a - start.a) < 1e-4, abs(l.m.b - start.b) < 1e-4, abs(l.m.c - start.c) < 1e-4, abs(l.m.d - start.d) < 1e-4,
           hypot(l.end.x - start.tx, l.end.y - start.ty) < 0.02 * size + 0.02 {
            if let last = l.pieces.last, last.cls == piece.cls, last.fill == piece.fill, last.opacity == piece.opacity { l.pieces[l.pieces.count - 1].text += piece.text }
            else { l.pieces.append(piece) }
            l.end = end
            line = l
        } else {
            flushLine()
            line = Line(pieces: [piece], m: start, end: end, clip: gs.clip, mask: gs.mask, ascent: f.ascent, descent: f.descent)
        }
    }

    private func pathData(_ path: CGPath, _ p: Int) -> String {
        var d = ""
        path.applyWithBlock { e in
            let q = e.pointee.points
            switch e.pointee.type {
            case .moveToPoint: d += "M\(self.n(q[0].x, p)) \(self.n(q[0].y, p))"
            case .addLineToPoint: d += "L\(self.n(q[0].x, p)) \(self.n(q[0].y, p))"
            case .addQuadCurveToPoint: d += "Q\(self.n(q[0].x, p)) \(self.n(q[0].y, p)) \(self.n(q[1].x, p)) \(self.n(q[1].y, p))"
            case .addCurveToPoint: d += "C\(self.n(q[0].x, p)) \(self.n(q[0].y, p)) \(self.n(q[1].x, p)) \(self.n(q[1].y, p)) \(self.n(q[2].x, p)) \(self.n(q[2].y, p))"
            case .closeSubpath: d += "Z"
            @unknown default: break
            }
        }
        return d
    }

    /// The outline of one character of a font, kept once however often it is drawn. nil: it draws nothing.
    private func glyphID(_ f: Font, _ code: Int) -> String? {
        if let hit = f.glyphs[code] { return hit.isEmpty ? nil : hit }
        var path: CGPath?, found = false
        if let p = f.program {
            // the font as the PDF holds it knows exactly which glyph each code is, ligatures and alternates included
            var g = 0
            if !f.twoByte { g = f.codeGlyph[code] ?? f.codeGlyph[0xF000 + code] ?? 0 }
            else if let map = f.cidToGID { if code * 2 + 1 < map.count { g = Int(map[code * 2]) << 8 | Int(map[code * 2 + 1]) } }
            else if let cids = f.cidGlyph { g = cids[code] ?? 0 }
            else { g = code }
            if g > 0, g < CTFontGetGlyphCount(p) { path = CTFontCreatePathForGlyph(p, CGGlyph(g), nil); found = true }
        }
        if !found {
            var units = Array(f.text(code).utf16)
            for font in [outlineFont(f), f.program].compactMap({ $0 }) where !found && !units.isEmpty {
                var gl = [CGGlyph](repeating: 0, count: units.count)
                if CTFontGetGlyphsForCharacters(font, &units, &gl, units.count), gl[0] != 0 { path = CTFontCreatePathForGlyph(font, gl[0], nil); found = true }
            }
        }
        if !found {
            let t = f.text(code)
            if t.isEmpty || !t.allSatisfy({ $0.isWhitespace }) { note("! a character has no shape in \(f.postScript)") }
        }
        var id = ""
        if let path, !path.isEmpty {
            let d = pathData(path, 0)
            if let hit = glyphByData[d] { id = hit } else {
                id = "g\(glyphByData.count + 1)"
                glyphByData[d] = id
                glyphBox[id] = path.boundingBoxOfPath
                glyphDefs.append("<path id=\"\(id)\" d=\"\(d)\"/>")
            }
        }
        f.glyphs[code] = id
        return id.isEmpty ? nil : id
    }

    /// A TrueType program's character table, as code to glyph. A PDF's simple font finds its glyphs through this.
    private static func charMap(_ t: Data) -> [Int: Int] {
        let b = [UInt8](t)
        func u16(_ o: Int) -> Int { o >= 0 && o + 1 < b.count ? Int(b[o]) << 8 | Int(b[o + 1]) : 0 }
        func u32(_ o: Int) -> Int { u16(o) << 16 | u16(o + 2) }
        var best = (rank: -1, off: 0)
        for i in 0..<u16(2) {
            let rec = 4 + i * 8, platform = u16(rec), encoding = u16(rec + 2)
            let rank = platform == 1 && encoding == 0 ? 3 : platform == 3 && encoding == 0 ? 2 : platform == 3 && encoding == 1 ? 1 : 0
            if rank > best.rank { best = (rank, u32(rec + 4)) }
        }
        guard best.rank >= 0 else { return [:] }
        let off = best.off
        var map: [Int: Int] = [:]
        switch u16(off) {
        case 0:
            for c in 0..<256 where off + 6 + c < b.count && b[off + 6 + c] != 0 { map[c] = Int(b[off + 6 + c]) }
        case 6:
            let first = u16(off + 6)
            for k in 0..<u16(off + 8) { let g = u16(off + 10 + 2 * k); if g != 0 { map[first + k] = g } }
        case 4:
            let x2 = u16(off + 6), endAt = off + 14, startAt = endAt + x2 + 2, deltaAt = startAt + x2, rangeAt = deltaAt + x2
            for sg in 0..<(x2 / 2) {
                let end = u16(endAt + 2 * sg), start = u16(startAt + 2 * sg), delta = u16(deltaAt + 2 * sg), ro = u16(rangeAt + 2 * sg)
                guard start != 0xFFFF, end >= start else { continue }
                for c in start...end {
                    var g = ro == 0 ? (c + delta) & 0xFFFF : u16(rangeAt + 2 * sg + ro + 2 * (c - start))
                    if ro != 0, g != 0 { g = (g + delta) & 0xFFFF }
                    if g != 0 { map[c] = g }
                }
            }
        default: break
        }
        return map
    }

    /// A CFF program keyed by character id: which glyph each id is (its "charset").
    private static func cffCharset(_ data: Data) -> [Int: Int]? {
        let b = [UInt8](data)
        guard b.count > 4 else { return nil }
        func u(_ o: Int, _ n: Int) -> Int { var v = 0; for k in 0..<n { v = v << 8 | (o + k < b.count ? Int(b[o + k]) : 0) }; return v }
        /// Where an index ends, and where each of its entries lies.
        func index(_ at: Int) -> (end: Int, items: [(Int, Int)]) {
            let count = u(at, 2)
            guard count > 0 else { return (at + 2, []) }
            let size = u(at + 2, 1), base = at + 3 + (count + 1) * size - 1
            var items: [(Int, Int)] = []
            for i in 0..<count { items.append((base + u(at + 3 + i * size, size), base + u(at + 3 + (i + 1) * size, size))) }
            return (items.last?.1 ?? at + 2, items)
        }
        let names = index(u(2, 1))
        let top = index(names.end)
        guard let (from, to) = top.items.first else { return nil }
        var operands: [Int] = [], charset = 0, charStrings = 0
        var i = from
        while i < to {
            let c = Int(b[i])
            switch c {
            case 32...246: operands.append(c - 139); i += 1
            case 247...250: operands.append((c - 247) * 256 + u(i + 1, 1) + 108); i += 2
            case 251...254: operands.append(-(c - 251) * 256 - u(i + 1, 1) - 108); i += 2
            case 28: operands.append(Int(Int16(bitPattern: UInt16(u(i + 1, 2))))); i += 3
            case 29: operands.append(Int(Int32(bitPattern: UInt32(u(i + 1, 4))))); i += 5
            case 30:
                i += 1
                while i < to, b[i] & 0x0f != 0x0f, b[i] >> 4 != 0x0f { i += 1 }
                i += 1; operands.append(0)
            default:
                var op = c; i += 1
                if c == 12 { op = 1200 + u(i, 1); i += 1 }
                if op == 15 { charset = operands.last ?? 0 } else if op == 17 { charStrings = operands.last ?? 0 }
                operands = []
            }
        }
        guard charset > 2, charStrings > 0 else { return nil }
        let glyphs = u(charStrings, 2)
        var map: [Int: Int] = [:], g = 1, at = charset + 1
        switch u(charset, 1) {
        case 0: while g < glyphs { map[u(at, 2)] = g; g += 1; at += 2 }
        case 1, 2:
            let wide = u(charset, 1) == 2
            while g < glyphs, at < b.count {
                let first = u(at, 2), left = u(at + 2, wide ? 2 : 1)
                for k in 0...left where g < glyphs { map[first + k] = g; g += 1 }
                at += wide ? 4 : 3
            }
        default: return nil
        }
        return map
    }

    private func showShapes(_ f: Font, _ b: UnsafeBufferPointer<UInt8>) {
        let visible = gs.tr != 3 && gs.tr != 7 && gs.fa > 0
        var i = 0
        while i < b.count {
            var code = Int(b[i]); i += 1
            if f.twoByte, i < b.count { code = code << 8 | Int(b[i]); i += 1 }
            if visible, let id = glyphID(f, code) {
                let g = CGAffineTransform(a: gs.fs * gs.tz / 1000, b: 0, c: 0, d: gs.fs / 1000, tx: 0, ty: gs.rise).concatenating(tm).concatenating(gs.ctm)
                place(id, g)
            }
            var tx = f.width(code) * gs.fs + gs.tc
            if !f.twoByte, code == 32 { tx += gs.tw }
            tm = CGAffineTransform(translationX: tx * gs.tz, y: 0).concatenating(tm)
        }
    }

    /// Adds one glyph to the line being gathered when it sits on the same baseline in the same style, else starts a new line.
    private func place(_ id: String, _ g: CGAffineTransform) {
        let fill = gs.fill.hex
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 1e-7 + 1e-4 * abs(a) }
        if var l = shapeLine, l.fill == fill, l.opacity == gs.fa, l.clip == gs.clip, l.mask == gs.mask,
           near(l.m.a, g.a), near(l.m.b, g.b), near(l.m.c, g.c), near(l.m.d, g.d) {
            let p = CGPoint(x: g.tx, y: g.ty).applying(l.inv)
            if abs(p.y) < 1 {
                if l.seen.insert("\(id)@\(Int((p.x * 10).rounded()))").inserted {
                    l.uses.append((id, p.x))
                    if let gb = glyphBox[id] { l.box = l.box.union(gb.offsetBy(dx: p.x, dy: 0).applying(l.m)) }
                } else { l.again.append((id, p.x)) }
                shapeLine = l
                return
            }
        }
        flushLine()
        var l = ShapeLine(m: g, inv: g.inverted(), fill: fill, opacity: gs.fa, clip: gs.clip, mask: gs.mask)
        l.uses = [(id, 0)]
        l.seen = ["\(id)@0"]
        if let gb = glyphBox[id] { l.box = gb.applying(g) }
        shapeLine = l
    }

    private func flushShapeLine() {
        guard let l = shapeLine else { return }
        shapeLine = nil
        guard !l.uses.isEmpty else { return }
        let m = l.m
        let head = " transform=\"matrix(\(n(m.a, 5)) \(n(m.b, 5)) \(n(m.c, 5)) \(n(m.d, 5)) \(n(m.tx)) \(n(m.ty)))\" fill=\"\(l.fill)\"" + (l.opacity < 1 ? " fill-opacity=\"\(n(l.opacity, 3))\"" : "")
        func group(_ uses: [(id: String, x: CGFloat)], id: String?) -> String {
            var g = "<g" + (id.map { " id=\"\($0)\"" } ?? "") + head + ">"
            for u in uses { g += abs(u.x) < 0.05 ? "<use href=\"#\(u.id)\"/>" : "<use href=\"#\(u.id)\" x=\"\(n(u.x, 1))\"/>" }
            return g + "</g>"
        }
        // AppKit draws a label's text twice, on the screen too: where the ink is see-through the second pass shows, so it stays
        var svg: String
        if l.again.isEmpty { svg = group(l.uses, id: nil) }
        else if l.again.count == l.uses.count, Set(l.again.map { "\($0.id)@\(Int(($0.x * 10).rounded()))" }).count == l.uses.count {
            lineCount += 1
            svg = group(l.uses, id: "t\(lineCount)") + "<use href=\"#t\(lineCount)\"/>"
            note("text drawn twice in the same place, as the app does")
        } else {
            svg = group(l.uses, id: nil) + group(l.again, id: nil)
            note("some characters drawn twice in the same place, as the app does")
        }
        nodes.append(.item(svg: l.mask.map { "<g mask=\"url(#\($0))\">\(svg)</g>" } ?? svg, clip: l.clip, bbox: l.box.isNull ? .infinite : l.box, kind: .plain))
        note("text lines, as shapes")
    }

    private func flushLine() {
        flushShapeLine()
        guard let l = line else { return }
        line = nil
        var pieces = l.pieces.filter { !$0.text.isEmpty }
        guard pieces.contains(where: { !$0.text.allSatisfy { $0 == " " } }) else { return }
        // trailing blanks draw nothing
        while let last = pieces.last, last.text.allSatisfy({ $0 == " " }) { pieces.removeLast() }
        let m = l.m, size = hypot(m.c, m.d)
        let upright = abs(m.b) < 1e-4 && abs(m.c) < 1e-4 && m.a > 0 && m.d < 0 && abs(m.a / size - 1) < 1e-3
        let key = "\(n(m.tx)),\(n(m.ty)),\(n(m.a, 3)),\(n(m.b, 3)),\(n(m.c, 3)),\(n(m.d, 3))|" + pieces.map { "\($0.cls)\($0.fill)\($0.opacity)\($0.text)" }.joined(separator: "\u{1}")
            + "|\(l.clip)|\(l.mask ?? "")"
        if !recentText.insert(key).inserted { note("text drawn twice in the same place, as the app does") }
        func attrs(_ p: Piece) -> String { " class=\"\(p.cls)\" fill=\"\(p.fill)\"" + (p.opacity < 1 ? " fill-opacity=\"\(n(p.opacity, 3))\"" : "") }
        var body = ""
        let first = pieces[0]
        if pieces.count == 1 { body = esc(first.text) }
        else {
            for (i, p) in pieces.enumerated() {
                if i == 0 { body += esc(p.text); continue }
                var a = ""
                if p.cls != first.cls { a += " class=\"\(p.cls)\"" }
                if p.fill != first.fill { a += " fill=\"\(p.fill)\"" }
                if p.opacity != first.opacity { a += " fill-opacity=\"\(n(p.opacity, 3))\"" }
                body += a.isEmpty ? esc(p.text) : "<tspan\(a)>\(esc(p.text))</tspan>"
            }
        }
        let svg: String, box: CGRect
        if upright {
            svg = "<text x=\"\(n(m.tx))\" y=\"\(n(m.ty))\"\(attrs(first))>\(body)</text>"
            box = CGRect(x: min(m.tx, l.end.x), y: m.ty - l.ascent * size, width: abs(l.end.x - m.tx), height: (l.ascent + l.descent) * size)
        } else {
            svg = "<text transform=\"matrix(\(n(m.a / size, 4)) \(n(m.b / size, 4)) \(n(-m.c / size, 4)) \(n(-m.d / size, 4)) \(n(m.tx)) \(n(m.ty)))\"\(attrs(first))>\(body)</text>"
            box = .infinite
            note("text at an angle")
        }
        nodes.append(.item(svg: l.mask.map { "<g mask=\"url(#\($0))\">\(svg)</g>" } ?? svg, clip: l.clip, bbox: box, kind: .plain))
        note("text lines")
    }

    // MARK: writing it out

    private func serialize(_ nodes: [Node]) -> String {
        var out = "", open: [Int] = [], floors: [Int] = []
        func closeTo(_ k: Int) { while open.count > k { out += "</g>"; open.removeLast() } }
        /// The clips that still matter for something with this box; nil when nothing of it is left.
        func effective(_ chain: [Int], _ bbox: CGRect) -> [Int]? {
            var rect: CGRect?, paths: [Int] = []
            for id in chain {
                switch clipDefs[id] {
                case .rect(let r): rect = rect.map { $0.intersection(r) } ?? r
                case .path(_, _, let pb, let hull):
                    if let hull, !bbox.isInfinite, inside(hull, bbox) { continue }
                    if !bbox.isInfinite, !pb.intersects(bbox) { continue }
                    if !paths.contains(id) { paths.append(id) }
                }
            }
            var eff = paths
            if let r = rect {
                if r.isNull || r.isEmpty { return nil }                       // clipped away entirely
                if !bbox.isInfinite, !r.intersects(bbox) { return nil }
                if bbox.isInfinite || !r.insetBy(dx: -0.01, dy: -0.01).contains(bbox) { eff.append(clipID(.rect(r))) }
            }
            return eff
        }
        func enter(_ eff: [Int]) {
            let base = floors.last ?? 0
            var k = 0
            while base + k < open.count, k < eff.count, open[base + k] == eff[k] { k += 1 }
            closeTo(base + k)
            for id in eff[k...] { out += "<g clip-path=\"url(#c\(id))\">"; open.append(id); usedClips.insert(id) }
        }
        var skipDepth = 0
        for node in nodes {
            switch node {
            case .open(let tag, let clip, let bbox):
                if skipDepth > 0 { skipDepth += 1; continue }
                if let clip {
                    guard let eff = effective(clip, bbox) else { skipDepth = 1; continue }
                    enter(eff)
                } else { closeTo(floors.last ?? 0) }
                out += tag
                floors.append(open.count)
            case .close:
                if skipDepth > 0 { skipDepth -= 1; continue }
                closeTo(floors.last ?? 0)
                out += "</g>"
                if !floors.isEmpty { floors.removeLast() }
            case .item(let svg, let chain, let bbox, _):
                if skipDepth > 0 { continue }
                guard let eff = effective(chain, bbox) else { continue }
                enter(eff)
                out += svg
            }
        }
        closeTo(0)
        return out
    }

    private func document(label: String?) -> String {
        let body = serialize(nodes)
        var head = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(n(size.width)) \(n(size.height))\" width=\"\(n(size.width))\" height=\"\(n(size.height))\""
        if let label { head += " role=\"img\" aria-label=\"\(esc(label))\"" }
        head += ">"
        var style = body.contains("<text") ? "text{white-space:pre}" : ""
        for css in classOrder where body.contains("class=\"\(classes[css]!)\"") { style += ".\(classes[css]!){font:\(css)}" }
        var d = ""
        for id in usedClips.sorted() {
            switch clipDefs[id] {
            case .rect(let r): d += "<clipPath id=\"c\(id)\"><rect x=\"\(n(r.minX))\" y=\"\(n(r.minY))\" width=\"\(n(r.width))\" height=\"\(n(r.height))\"/></clipPath>"
            case .path(let p, let eo, _, _): d += "<clipPath id=\"c\(id)\"><path d=\"\(p)\"\(eo ? " clip-rule=\"evenodd\"" : "")/></clipPath>"
            }
        }
        let rest = defs.filter { !$0.hasPrefix("<image ") }.joined()
        for def in defs where def.hasPrefix("<image ") {
            guard let a = def.range(of: "id=\""), let b = def.range(of: "\"", range: a.upperBound..<def.endIndex) else { continue }
            let ref = "\"#" + def[a.upperBound..<b.lowerBound] + "\""
            if body.contains(ref) || rest.contains(ref) { d += def }
        }
        d += rest
        for g in glyphDefs {
            guard let a = g.range(of: "id=\""), let b = g.range(of: "\"", range: a.upperBound..<g.endIndex) else { continue }
            if body.contains("\"#" + g[a.upperBound..<b.lowerBound] + "\"") || rest.contains("\"#" + g[a.upperBound..<b.lowerBound] + "\"") { d += g }
        }
        return head + (style.isEmpty ? "" : "<style>\(style)</style>") + (d.isEmpty ? "" : "<defs>\(d)</defs>") + body + "</svg>\n"
    }

    // MARK: the operators

    private static func me(_ info: UnsafeMutableRawPointer?) -> PDFToSVG { Unmanaged<PDFToSVG>.fromOpaque(info!).takeUnretainedValue() }

    private static let table: CGPDFOperatorTableRef = {
        let t = CGPDFOperatorTableCreate()!
        // graphics state
        CGPDFOperatorTableSetCallback(t, "q") { _, i in let m = me(i); m.stack.append(m.gs) }
        CGPDFOperatorTableSetCallback(t, "Q") { _, i in let m = me(i); if let g = m.stack.popLast() { m.gs = g } }
        CGPDFOperatorTableSetCallback(t, "cm") { s, i in let m = me(i); m.gs.ctm = m.popMatrix(s).concatenating(m.gs.ctm) }
        CGPDFOperatorTableSetCallback(t, "w") { s, i in let m = me(i); m.gs.lw = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "J") { s, i in let m = me(i); m.gs.cap = Int(m.pop(s)) }
        CGPDFOperatorTableSetCallback(t, "j") { s, i in let m = me(i); m.gs.join = Int(m.pop(s)) }
        CGPDFOperatorTableSetCallback(t, "M") { s, i in let m = me(i); m.gs.miter = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "d") { s, i in
            let m = me(i); m.gs.dashPhase = m.pop(s)
            var a: CGPDFArrayRef?
            m.gs.dash = CGPDFScannerPopArray(s, &a) ? (a.map(m.nums) ?? []) : []
        }
        CGPDFOperatorTableSetCallback(t, "gs") { s, i in me(i).extGState(s) }
        // paths
        CGPDFOperatorTableSetCallback(t, "m") { s, i in let m = me(i); let y = m.pop(s), x = m.pop(s); m.segs.append(.move(m.P(x, y))); m.cur = CGPoint(x: x, y: y); m.sub = m.cur }
        CGPDFOperatorTableSetCallback(t, "l") { s, i in let m = me(i); let y = m.pop(s), x = m.pop(s); m.segs.append(.line(m.P(x, y))); m.cur = CGPoint(x: x, y: y) }
        CGPDFOperatorTableSetCallback(t, "c") { s, i in
            let m = me(i); let y3 = m.pop(s), x3 = m.pop(s), y2 = m.pop(s), x2 = m.pop(s), y1 = m.pop(s), x1 = m.pop(s)
            m.segs.append(.curve(m.P(x1, y1), m.P(x2, y2), m.P(x3, y3))); m.cur = CGPoint(x: x3, y: y3)
        }
        CGPDFOperatorTableSetCallback(t, "v") { s, i in
            let m = me(i); let y3 = m.pop(s), x3 = m.pop(s), y2 = m.pop(s), x2 = m.pop(s)
            m.segs.append(.curve(m.P(m.cur.x, m.cur.y), m.P(x2, y2), m.P(x3, y3))); m.cur = CGPoint(x: x3, y: y3)
        }
        CGPDFOperatorTableSetCallback(t, "y") { s, i in
            let m = me(i); let y3 = m.pop(s), x3 = m.pop(s), y1 = m.pop(s), x1 = m.pop(s)
            m.segs.append(.curve(m.P(x1, y1), m.P(x3, y3), m.P(x3, y3))); m.cur = CGPoint(x: x3, y: y3)
        }
        CGPDFOperatorTableSetCallback(t, "h") { _, i in let m = me(i); m.segs.append(.close); m.cur = m.sub }
        CGPDFOperatorTableSetCallback(t, "re") { s, i in
            let m = me(i); let h = m.pop(s), w = m.pop(s), y = m.pop(s), x = m.pop(s)
            m.segs += [.move(m.P(x, y)), .line(m.P(x + w, y)), .line(m.P(x + w, y + h)), .line(m.P(x, y + h)), .close]
            m.cur = CGPoint(x: x, y: y); m.sub = m.cur
        }
        // painting
        CGPDFOperatorTableSetCallback(t, "S") { _, i in me(i).paint(fill: false, stroke: true) }
        CGPDFOperatorTableSetCallback(t, "s") { _, i in me(i).paint(fill: false, stroke: true, close: true) }
        CGPDFOperatorTableSetCallback(t, "f") { _, i in me(i).paint(fill: true, stroke: false) }
        CGPDFOperatorTableSetCallback(t, "F") { _, i in me(i).paint(fill: true, stroke: false) }
        CGPDFOperatorTableSetCallback(t, "f*") { _, i in me(i).paint(fill: true, evenOdd: true, stroke: false) }
        CGPDFOperatorTableSetCallback(t, "B") { _, i in me(i).paint(fill: true, stroke: true) }
        CGPDFOperatorTableSetCallback(t, "B*") { _, i in me(i).paint(fill: true, evenOdd: true, stroke: true) }
        CGPDFOperatorTableSetCallback(t, "b") { _, i in me(i).paint(fill: true, stroke: true, close: true) }
        CGPDFOperatorTableSetCallback(t, "b*") { _, i in me(i).paint(fill: true, evenOdd: true, stroke: true, close: true) }
        CGPDFOperatorTableSetCallback(t, "n") { _, i in let m = me(i); m.applyPendingClip(); m.segs = [] }
        CGPDFOperatorTableSetCallback(t, "W") { _, i in me(i).pendingClip = false }
        CGPDFOperatorTableSetCallback(t, "W*") { _, i in me(i).pendingClip = true }
        CGPDFOperatorTableSetCallback(t, "sh") { s, i in me(i).shade(s) }
        // colour
        CGPDFOperatorTableSetCallback(t, "cs") { s, i in let m = me(i); if let nm = m.popName(s) { m.gs.fillSpace = m.space(named: nm, s); m.gs.fill = RGB(r: 0, g: 0, b: 0); m.gs.fillPattern = m.gs.fillSpace.pattern } }
        CGPDFOperatorTableSetCallback(t, "CS") { s, i in let m = me(i); if let nm = m.popName(s) { m.gs.strokeSpace = m.space(named: nm, s); m.gs.stroke = RGB(r: 0, g: 0, b: 0); m.gs.strokePattern = m.gs.strokeSpace.pattern } }
        CGPDFOperatorTableSetCallback(t, "sc") { s, i in me(i).setColour(s, stroke: false) }
        CGPDFOperatorTableSetCallback(t, "scn") { s, i in me(i).setColour(s, stroke: false) }
        CGPDFOperatorTableSetCallback(t, "SC") { s, i in me(i).setColour(s, stroke: true) }
        CGPDFOperatorTableSetCallback(t, "SCN") { s, i in me(i).setColour(s, stroke: true) }
        CGPDFOperatorTableSetCallback(t, "g") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: false) }
        CGPDFOperatorTableSetCallback(t, "G") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: true) }
        CGPDFOperatorTableSetCallback(t, "rg") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: false) }
        CGPDFOperatorTableSetCallback(t, "RG") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: true) }
        CGPDFOperatorTableSetCallback(t, "k") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: false) }
        CGPDFOperatorTableSetCallback(t, "K") { s, i in let m = me(i); m.setDevice(m.popAll(s), stroke: true) }
        // pictures and nested drawings
        CGPDFOperatorTableSetCallback(t, "Do") { s, i in me(i).xobject(s) }
        CGPDFOperatorTableSetCallback(t, "EI") { _, i in me(i).note("! inline picture") }
        // text
        CGPDFOperatorTableSetCallback(t, "BT") { _, i in let m = me(i); m.tm = .identity; m.tlm = .identity }
        CGPDFOperatorTableSetCallback(t, "Tc") { s, i in let m = me(i); m.gs.tc = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "Tw") { s, i in let m = me(i); m.gs.tw = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "Tz") { s, i in let m = me(i); m.gs.tz = m.pop(s) / 100 }
        CGPDFOperatorTableSetCallback(t, "TL") { s, i in let m = me(i); m.gs.tl = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "Tr") { s, i in let m = me(i); m.gs.tr = Int(m.pop(s)) }
        CGPDFOperatorTableSetCallback(t, "Ts") { s, i in let m = me(i); m.gs.rise = m.pop(s) }
        CGPDFOperatorTableSetCallback(t, "Tf") { s, i in let m = me(i); m.gs.fs = m.pop(s); if let nm = m.popName(s) { m.gs.font = m.font(s, nm) } }
        CGPDFOperatorTableSetCallback(t, "Tm") { s, i in let m = me(i); m.tm = m.popMatrix(s); m.tlm = m.tm }
        CGPDFOperatorTableSetCallback(t, "Td") { s, i in let m = me(i); let y = m.pop(s), x = m.pop(s); m.tlm = CGAffineTransform(translationX: x, y: y).concatenating(m.tlm); m.tm = m.tlm }
        CGPDFOperatorTableSetCallback(t, "TD") { s, i in let m = me(i); let y = m.pop(s), x = m.pop(s); m.gs.tl = -y; m.tlm = CGAffineTransform(translationX: x, y: y).concatenating(m.tlm); m.tm = m.tlm }
        CGPDFOperatorTableSetCallback(t, "T*") { _, i in let m = me(i); m.tlm = CGAffineTransform(translationX: 0, y: -m.gs.tl).concatenating(m.tlm); m.tm = m.tlm }
        CGPDFOperatorTableSetCallback(t, "Tj") { s, i in var str: CGPDFStringRef?; if CGPDFScannerPopString(s, &str), let str { me(i).show(str) } }
        CGPDFOperatorTableSetCallback(t, "'") { s, i in
            let m = me(i); var str: CGPDFStringRef?
            m.tlm = CGAffineTransform(translationX: 0, y: -m.gs.tl).concatenating(m.tlm); m.tm = m.tlm
            if CGPDFScannerPopString(s, &str), let str { m.show(str) }
        }
        CGPDFOperatorTableSetCallback(t, "\"") { s, i in
            let m = me(i); var str: CGPDFStringRef?
            let ok = CGPDFScannerPopString(s, &str)
            m.gs.tc = m.pop(s); m.gs.tw = m.pop(s)
            m.tlm = CGAffineTransform(translationX: 0, y: -m.gs.tl).concatenating(m.tlm); m.tm = m.tlm
            if ok, let str { m.show(str) }
        }
        CGPDFOperatorTableSetCallback(t, "TJ") { s, i in
            let m = me(i); var a: CGPDFArrayRef?
            guard CGPDFScannerPopArray(s, &a), let a else { return }
            for k in 0..<CGPDFArrayGetCount(a) {
                var str: CGPDFStringRef?; var v: CGPDFReal = 0
                if CGPDFArrayGetString(a, k, &str), let str { m.show(str) }
                else if CGPDFArrayGetNumber(a, k, &v) { m.tm = CGAffineTransform(translationX: -CGFloat(v) / 1000 * m.gs.fs * m.gs.tz, y: 0).concatenating(m.tm) }
            }
        }
        // marked content: the real characters behind a ligature are given as ActualText
        CGPDFOperatorTableSetCallback(t, "BMC") { s, i in let m = me(i); m.flushLine(); m.marks.append(Mark(tag: m.popName(s) ?? "", start: m.nodes.count)) }
        CGPDFOperatorTableSetCallback(t, "BDC") { s, i in
            let m = me(i); var o: CGPDFObjectRef?; var actual: String?; var shadow: Shadow?
            if CGPDFScannerPopObject(s, &o), let o {
                var d: CGPDFDictionaryRef?
                if CGPDFObjectGetValue(o, .dictionary, &d), let d {
                    var str: CGPDFStringRef?
                    if CGPDFDictionaryGetString(d, "ActualText", &str), let str { actual = CGPDFStringCopyTextString(str) as String? }
                }
                shadow = m.shadow(o, s)
            }
            let tag = m.popName(s) ?? ""
            if tag == "AAPL:Style" { m.flushLine() } else { shadow = nil }
            m.marks.append(Mark(tag: tag, actual: actual, start: m.nodes.count, shadow: shadow))
        }
        CGPDFOperatorTableSetCallback(t, "EMC") { _, i in me(i).endMark() }
        return t
    }()
}
