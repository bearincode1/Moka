import AppKit
import CoreImage

/// Paints the Roast window backdrop: a diagonal gradient, two soft glows and a blurred rainbow arc rising from behind
/// the lower-left corner. The result is rendered once per (size, scale, recipe) and reused by `draw(_:)`.
@MainActor
public final class PaintedBackdropView: NSView {
    private struct CacheKey: Equatable { var size: CGSize; var scale: CGFloat; var backdrop: RoastBackdrop }

    public var backdrop: RoastBackdrop {
        didSet {
            guard backdrop != oldValue else { return }
            cache = nil
            needsDisplay = true
        }
    }

    private var cache: (key: CacheKey, image: CGImage)?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public init(backdrop: RoastBackdrop) {
        self.backdrop = backdrop
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isOpaque: Bool { true }
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let image: CGImage
        switch Self.drawSource(inLiveResize: inLiveResize, hasCache: cache != nil) {
        case .cachedStretched: image = cache!.image
        case .render: image = renderedImage(for: bounds.size, scale: window?.backingScaleFactor ?? 2)
        }
        ctx.draw(image, in: bounds)
    }

    /// Where `draw(_:)` takes its image from.
    enum DrawSource: Equatable { case render, cachedStretched }

    /// During a live resize the last image is stretched to the new bounds (a render costs tens of ms); the exact image is
    /// rendered once when the resize ends. Without any cached image there is nothing to stretch, so it renders.
    static func drawSource(inLiveResize: Bool, hasCache: Bool) -> DrawSource {
        inLiveResize && hasCache ? .cachedStretched : .render
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        needsDisplay = true   // inLiveResize is false now, so this draw renders once at the final size
    }

    func renderedImage(for size: CGSize, scale: CGFloat) -> CGImage {
        let key = CacheKey(size: size, scale: scale, backdrop: backdrop)
        if let cache, cache.key == key { return cache.image }
        let image = render(size: size, scale: scale)
        cache = (key, image)
        return image
    }

    // MARK: - Rendering

    private func render(size: CGSize, scale: CGFloat) -> CGImage {
        let w = max(1, Int((size.width * scale).rounded())), h = max(1, Int((size.height * scale).rounded()))
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: info)!
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let k = (size.height / 800) * scale   // points-at-800-height to pixels

        drawGradient(in: ctx, rect: rect, space: space)
        drawGlows(in: ctx, rect: rect, space: space)
        if let arc = arcImage(width: w, height: h, k: k, space: space) {
            ctx.setAlpha(CGFloat(backdrop.arcOpacity))
            ctx.draw(arc, in: rect)
            ctx.setAlpha(1)
        }
        return ctx.makeImage()!
    }

    private func cgColor(_ hex: String, _ space: CGColorSpace) -> CGColor {
        let c = ThemeColor.parse(hex) ?? NSColor.clear.usingColorSpace(.sRGB)!
        return CGColor(colorSpace: space, components: [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent])!
    }

    private func drawGradient(in ctx: CGContext, rect: CGRect, space: CGColorSpace) {
        let stops = backdrop.gradient
        guard !stops.isEmpty,
              let g = CGGradient(colorsSpace: space, colors: stops.map { cgColor($0.color, space) } as CFArray,
                                 locations: stops.map { CGFloat($0.location) })
        else { return }
        // CSS-style angle: 0 = towards the top, clockwise. The line length makes the corners hit 0 % and 100 %.
        let a = backdrop.gradientAngle * .pi / 180
        let dx = CGFloat(sin(a)), dy = CGFloat(cos(a))   // y up
        let len = abs(rect.width * dx) + abs(rect.height * dy)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        ctx.drawLinearGradient(g, start: CGPoint(x: c.x - dx * len / 2, y: c.y - dy * len / 2),
                               end: CGPoint(x: c.x + dx * len / 2, y: c.y + dy * len / 2),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private func drawGlows(in ctx: CGContext, rect: CGRect, space: CGColorSpace) {
        for glow in backdrop.glows {
            let c = cgColor(glow.color, space)
            let clear = c.copy(alpha: 0)!
            guard let g = CGGradient(colorsSpace: space, colors: [c, clear] as CFArray, locations: [0, 1]) else { continue }
            ctx.saveGState()
            ctx.translateBy(x: rect.width * CGFloat(glow.centerX), y: rect.height * CGFloat(glow.centerY))
            ctx.scaleBy(x: rect.width * CGFloat(glow.radiusX), y: rect.height * CGFloat(glow.radiusY))
            ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
            ctx.restoreGState()
        }
    }

    /// The arc as its own layer: concentric annuli, blurred with clamped edges and cropped back to the bitmap.
    private func arcImage(width: Int, height: Int, k: CGFloat, space: CGColorSpace) -> CGImage? {
        guard !backdrop.arcBands.isEmpty else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let layer = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let centre = CGPoint(x: CGFloat(backdrop.arcCenter.x) * k, y: CGFloat(backdrop.arcCenter.y) * k)
        let band = CGFloat(backdrop.arcBandWidth) * k
        let inner = CGFloat(backdrop.arcInnerRadius) * CGFloat(height)
        layer.setLineWidth(band)
        for (i, hex) in backdrop.arcBands.enumerated() {
            let r = inner + band * (CGFloat(i) + 0.5)
            layer.setStrokeColor(cgColor(hex, space))
            layer.strokeEllipse(in: CGRect(x: centre.x - r, y: centre.y - r, width: 2 * r, height: 2 * r))
        }
        guard let raw = layer.makeImage() else { return nil }
        let radius = backdrop.arcBlur * Double(k)
        guard radius > 0, let blur = CIFilter(name: "CIGaussianBlur") else { return raw }
        blur.setValue(CIImage(cgImage: raw).clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = blur.outputImage?.cropped(to: rect) else { return raw }
        return ciContext.createCGImage(out, from: rect, format: .RGBA8, colorSpace: space) ?? raw
    }
}
