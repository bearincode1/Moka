import CoreGraphics
import QuartzCore

/// Which loading drawing a view shows, chosen from its shorter side.
public enum MokaLoadingVariant: Equatable, Sendable {
    /// Under 24 pt: one coffee drop falling into a small pool.
    case drop
    /// 24 to under 48 pt: the pot heating, lid rattling, steam rising.
    case pot
    /// 48 pt and up: the pot pouring coffee that forks and drips.
    case pour

    public static func forSide(_ side: CGFloat) -> MokaLoadingVariant {
        if side < 24 { return .drop }
        return side < 48 ? .pot : .pour
    }

    public var loopDuration: CFTimeInterval {
        switch self {
        case .drop: return 1.2
        case .pot: return 1.5
        case .pour: return 4
        }
    }
}

/// The logo's shapes in a 180×180 square, origin top-left, y down. `scripts/make-icon.swift` draws the same shapes for
/// the app icon. The coffee is drawn before the pot, so the spout covers the start of the stream.
public enum MokaArtwork {
    public static let unit: CGFloat = 180
    /// The right end of the lid, which the lid rattles about.
    public static let lidPivot = CGPoint(x: 144, y: 48)

    public static let potLower: CGPath = polygon([(86, 150), (142, 150), (132, 100), (96, 100)])
    /// The upper chamber and the spout.
    public static let potUpper: CGPath = {
        let path = CGMutablePath()
        path.addPath(polygon([(84, 52), (144, 52), (132, 96), (96, 96)]))
        path.addPath(polygon([(84, 52), (73, 56), (87, 65)]))
        return path
    }()
    /// The lid and its knob.
    public static let lid: CGPath = {
        let path = CGMutablePath()
        path.addPath(polygon([(84, 48), (144, 48), (128, 36), (100, 36)]))
        path.addEllipse(in: CGRect(x: 110, y: 27, width: 8, height: 8))
        return path
    }()
    /// Open path, stroked at `handleWidth` with round caps and joins.
    public static let handle: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 144, y: 58)); path.addLine(to: CGPoint(x: 162, y: 58)); path.addLine(to: CGPoint(x: 157, y: 92))
        return path
    }()
    public static let handleWidth: CGFloat = 7

    public static let stream: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 76, y: 56))
        path.addCurve(to: CGPoint(x: 47, y: 88), control1: CGPoint(x: 62, y: 55), control2: CGPoint(x: 47, y: 64))
        path.addLine(to: CGPoint(x: 49, y: 130))
        path.addCurve(to: CGPoint(x: 52, y: 152), control1: CGPoint(x: 43, y: 140), control2: CGPoint(x: 45, y: 152))
        path.addCurve(to: CGPoint(x: 55, y: 130), control1: CGPoint(x: 59, y: 152), control2: CGPoint(x: 61, y: 140))
        path.addLine(to: CGPoint(x: 55, y: 90))
        path.addCurve(to: CGPoint(x: 79, y: 60), control1: CGPoint(x: 55, y: 76), control2: CGPoint(x: 63, y: 67))
        path.closeSubpath()
        return path
    }()
    /// The left fork of the stream.
    public static let rivulet: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 48, y: 86))
        path.addCurve(to: CGPoint(x: 26, y: 118), control1: CGPoint(x: 46, y: 104), control2: CGPoint(x: 28, y: 100))
        path.addCurve(to: CGPoint(x: 29, y: 138), control1: CGPoint(x: 20, y: 127), control2: CGPoint(x: 22, y: 138))
        path.addCurve(to: CGPoint(x: 33, y: 118), control1: CGPoint(x: 36, y: 138), control2: CGPoint(x: 38, y: 127))
        path.addCurve(to: CGPoint(x: 55, y: 96), control1: CGPoint(x: 35, y: 108), control2: CGPoint(x: 51, y: 110))
        path.closeSubpath()
        return path
    }()
    public static let looseDrop: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 29, y: 146))
        path.addCurve(to: CGPoint(x: 29, y: 160), control1: CGPoint(x: 24, y: 153), control2: CGPoint(x: 25, y: 160))
        path.addCurve(to: CGPoint(x: 29, y: 146), control1: CGPoint(x: 33, y: 160), control2: CGPoint(x: 34, y: 153))
        path.closeSubpath()
        return path
    }()

    /// Three open wisps above the lid, in the pot's own position, stroked at `steamWidth` with round caps.
    public static let steam: [CGPath] = [100, 114, 128].map { (x: CGFloat) in
        let path = CGMutablePath()
        path.move(to: CGPoint(x: x, y: 22))
        path.addQuadCurve(to: CGPoint(x: x, y: 6), control: CGPoint(x: x - 7, y: 14))
        return path
    }
    public static let steamWidth: CGFloat = 4

    /// The drop variant's teardrop, centred on x = 90. Drawn large: this variant is shown at 12 to 23 pt.
    public static let fallingDrop: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 90, y: 14))
        path.addCurve(to: CGPoint(x: 90, y: 116), control1: CGPoint(x: 52, y: 70), control2: CGPoint(x: 56, y: 116))
        path.addCurve(to: CGPoint(x: 90, y: 14), control1: CGPoint(x: 124, y: 116), control2: CGPoint(x: 128, y: 70))
        path.closeSubpath()
        return path
    }()
    /// The drop variant's pool.
    public static let poolCentre = CGPoint(x: 90, y: 158)
    public static let pool: CGPath = CGPath(ellipseIn: CGRect(x: 40, y: 148, width: 100, height: 20), transform: nil)

    private static func polygon(_ points: [(CGFloat, CGFloat)]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        path.closeSubpath()
        return path
    }
}
