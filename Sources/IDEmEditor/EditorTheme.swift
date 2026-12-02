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

    public static let darcula: EditorTheme = {
        let fg = hex(0xA9B7C6)
        return EditorTheme(
            isDark: true, background: hex(0x2B2B2B), foreground: fg,
            gutterBackground: hex(0x313335), gutterText: hex(0x606366), gutterCurrentText: hex(0xA4A3A3),
            currentLine: hex(0x323232), selection: hex(0x214283),
            colors: [
                .keyword: hex(0xCC7832), .type: hex(0xC5CCD6), .function: hex(0xFFC66D), .variable: hex(0x9876AA),
                .string: hex(0x6A8759), .number: hex(0x6897BB), .comment: hex(0x808080), .operator: fg,
                .tag: hex(0xE8BF6A), .attribute: hex(0xBABABA), .punctuation: fg, .constant: hex(0x9876AA),
                .annotation: hex(0xBBB529), .escape: hex(0xCC7832), .heading: hex(0xFFC66D), .link: hex(0x287BDE),
                .plain: fg],
            errorColor: hex(0xFF5555), warningColor: hex(0xE5B93E), infoColor: hex(0x5C9DF0),
            addedColor: hex(0x587C0C), modifiedColor: hex(0x3A74B8), deletedColor: hex(0xC74E4E))
    }()

    public static let light: EditorTheme = {
        let fg = hex(0x080808)
        return EditorTheme(
            isDark: false, background: hex(0xFFFFFF), foreground: fg,
            gutterBackground: hex(0xF0F0F0), gutterText: hex(0x999999), gutterCurrentText: hex(0x333333),
            currentLine: hex(0xFCFAED), selection: hex(0xA6D2FF),
            colors: [
                .keyword: hex(0x0033B3), .type: hex(0x1F5F8B), .function: hex(0x00627A), .variable: hex(0x871094),
                .string: hex(0x067D17), .number: hex(0x1750EB), .comment: hex(0x8C8C8C), .operator: fg,
                .tag: hex(0x0033B3), .attribute: hex(0x174AD4), .punctuation: fg, .constant: hex(0x871094),
                .annotation: hex(0x9E880D), .escape: hex(0x0037A6), .heading: hex(0x0033B3), .link: hex(0x006DCC),
                .plain: fg],
            errorColor: hex(0xE0302E), warningColor: hex(0xC79A00), infoColor: hex(0x2D7BD4),
            addedColor: hex(0x62B543), modifiedColor: hex(0x4C8EE0), deletedColor: hex(0xD14B4B))
    }()
}
