import Foundation

/// The painted backdrop recipe of a Roast theme. Geometry values are expressed at the 1280x800 reference window
/// size; the renderer scales them with the window height.
public struct RoastBackdrop: Equatable, Sendable {
    public struct Stop: Equatable, Sendable {
        public var color: String
        public var location: Double
        public init(color: String, location: Double) { self.color = color; self.location = location }
    }
    /// A soft elliptical glow in unit coordinates (y up); `color` is `#RRGGBBAA`.
    public struct Glow: Equatable, Sendable {
        public var color: String
        public var centerX: Double, centerY: Double, radiusX: Double, radiusY: Double
        public init(color: String, centerX: Double, centerY: Double, radiusX: Double, radiusY: Double) {
            self.color = color; self.centerX = centerX; self.centerY = centerY; self.radiusX = radiusX; self.radiusY = radiusY
        }
    }

    /// Base gradient stops (three), drawn at `gradientAngle` degrees.
    public var gradient: [Stop]
    public var gradientAngle: Double = 165
    public var glows: [Glow]
    /// Arc band colours, inner to outer.
    public var arcBands: [String]
    public var arcOpacity: Double
    /// Inner radius as a fraction of window height: 0.375 = 300 pt at 800 pt height.
    public var arcInnerRadius: Double = 0.375
    /// Band width in points at 800 pt window height.
    public var arcBandWidth: Double = 30
    /// Arc centre offset from the window's bottom-left corner, in points at 1280x800, y UP (AppKit/unflipped):
    /// x = 190 is 190 right of the left edge, y = 60 is 60 above the bottom edge. Scale with height / 800.
    public var arcCenter: (x: Double, y: Double) = (190, 60)
    /// Gaussian blur radius in points at 800 pt window height.
    public var arcBlur: Double = 26

    public static func == (a: RoastBackdrop, b: RoastBackdrop) -> Bool {
        a.gradient == b.gradient && a.gradientAngle == b.gradientAngle && a.glows == b.glows && a.arcBands == b.arcBands
            && a.arcOpacity == b.arcOpacity && a.arcInnerRadius == b.arcInnerRadius && a.arcBandWidth == b.arcBandWidth
            && a.arcCenter == b.arcCenter && a.arcBlur == b.arcBlur
    }

    public static let bands = ["#6E93B0", "#9A7896", "#B87A72", "#C49270", "#C8AE74", "#88A87A"]

    static let dark = RoastBackdrop(
        gradient: [.init(color: "#221C18", location: 0), .init(color: "#171411", location: 0.55),
                   .init(color: "#19151A", location: 1)],
        glows: [.init(color: "#506E8C38", centerX: 1.0, centerY: 1.0, radiusX: 0.60, radiusY: 0.55),
                .init(color: "#78507333", centerX: 0.65, centerY: 0.0, radiusX: 0.55, radiusY: 0.60)],
        arcBands: bands, arcOpacity: 0.30)

    static let light = RoastBackdrop(
        gradient: [.init(color: "#F2E9DC", location: 0), .init(color: "#ECE2D4", location: 0.55),
                   .init(color: "#EBE2E4", location: 1)],
        glows: [.init(color: "#5078A024", centerX: 1.0, centerY: 1.0, radiusX: 0.60, radiusY: 0.55),
                .init(color: "#965F8C1F", centerX: 0.65, centerY: 0.0, radiusX: 0.55, radiusY: 0.60)],
        arcBands: bands, arcOpacity: 0.38)
}

/// The Folio II type families: Fraunces for editorial headings, Instrument Sans for the interface, IBM Plex Mono for
/// code and technical names. All three are bundled in Resources/Fonts.
public struct RoastFonts: Equatable, Sendable {
    public var heading = UITokens.headingFamily
    public var ui = UITokens.interfaceDefaultFamily
    public var mono = UITokens.monoFamily
    public init() {}
}

/// The Folio II presentation: one design (layout, type, icons, artwork, wording) shared by every theme, built-in or
/// imported. Themes only change colours. The type keeps its historical name because every surface already branches
/// on it; the "Roast" layout those branches select is now the only one.
public struct RoastStyle: Equatable, Sendable {
    public let isDark: Bool
    /// Kept for the painted backdrop renderer and its tests. Folio II draws a matte frame, so the window no longer
    /// installs it (see `WindowVibrancy`).
    public let backdrop: RoastBackdrop
    public let fonts: RoastFonts

    /// Every theme gets the Folio presentation, so this never returns nil. It stays optional so the call sites that
    /// read it keep compiling while they are folded into the single layout.
    public static func `for`(_ theme: Theme) -> RoastStyle? {
        RoastStyle(isDark: theme.isDark, backdrop: theme.isDark ? .dark : .light, fonts: RoastFonts())
    }
}
