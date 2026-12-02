import AppKit
import IDEmSyntax

public struct EditorTheme {
    public var isDark: Bool
    public var background: NSColor
    public var foreground: NSColor
    public var gutterBackground: NSColor
    public var gutterText: NSColor
    public var gutterCurrentText: NSColor
    public var currentLine: NSColor
    public var selection: NSColor
    public var colors: [TokenKind: NSColor]
    public var errorColor: NSColor
    public var warningColor: NSColor
    public var infoColor: NSColor
    public var addedColor: NSColor
    public var modifiedColor: NSColor
    public var deletedColor: NSColor

    public static func current(for appearance: NSAppearance) -> EditorTheme {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return dark ? .darcula : .light
    }

    private static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    /// PhpStorm New UI "Dark" editor scheme.
    public static let darcula: EditorTheme = {
        let fg = hex(0xBCBEC4)
        return EditorTheme(
            isDark: true, background: hex(0x1E1F22), foreground: fg,
            gutterBackground: hex(0x1E1F22), gutterText: hex(0x4B5059), gutterCurrentText: hex(0xA1A3AB),
            currentLine: hex(0x26282E), selection: hex(0x214283),
            colors: [
                .keyword: hex(0xCF8E6D), .type: fg, .function: hex(0x56A8F5), .variable: hex(0xC77DBB),
                .string: hex(0x6AAB73), .number: hex(0x2AACB8), .comment: hex(0x7A7E85), .operator: fg,
                .tag: hex(0xD5B778), .attribute: hex(0xBABABA), .punctuation: fg, .constant: hex(0xC77DBB),
                .annotation: hex(0xB3AE60), .escape: hex(0xCF8E6D), .heading: hex(0x56A8F5), .link: hex(0x548AF7),
                .plain: fg],
            errorColor: hex(0xF75464), warningColor: hex(0xF2C55C), infoColor: hex(0x548AF7),
            addedColor: hex(0x549159), modifiedColor: hex(0x375FAD), deletedColor: hex(0x868A91))
    }()

    /// PhpStorm New UI "Light" editor scheme.
    public static let light: EditorTheme = {
        let fg = hex(0x080808)
        return EditorTheme(
            isDark: false, background: hex(0xFFFFFF), foreground: fg,
            gutterBackground: hex(0xFFFFFF), gutterText: hex(0xAEB3C2), gutterCurrentText: hex(0x767A8A),
            currentLine: hex(0xF5F8FE), selection: hex(0xA6D2FF),
            colors: [
                .keyword: hex(0x0033B3), .type: fg, .function: hex(0x00627A), .variable: hex(0x871094),
                .string: hex(0x067D17), .number: hex(0x1750EB), .comment: hex(0x8C8C8C), .operator: fg,
                .tag: hex(0x0033B3), .attribute: hex(0x174AD4), .punctuation: fg, .constant: hex(0x871094),
                .annotation: hex(0x9E880D), .escape: hex(0x0037A6), .heading: hex(0x0033B3), .link: hex(0x2A5DB0),
                .plain: fg],
            errorColor: hex(0xE55765), warningColor: hex(0xC29E4A), infoColor: hex(0x3574F0),
            addedColor: hex(0xC9DEC1), modifiedColor: hex(0xC3D6E8), deletedColor: hex(0xC8CCD5))
    }()
}
