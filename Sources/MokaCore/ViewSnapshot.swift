import AppKit
import CoreText

/// Renders a view to a PNG (2x) so a look can be reviewed without running the app.
public enum ViewSnapshot {
    @MainActor public static func png(_ view: NSView, size: NSSize, dark: Bool) -> Data {
        view.frame = NSRect(origin: .zero, size: size)
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.layoutSubtreeIfNeeded()
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return Data() }
        rep.size = size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    /// Saves `<MOKA_SNAPSHOT_DIR>/<name>.png`; does nothing when the variable is unset. Failures go to stderr.
    @MainActor public static func write(_ view: NSView, size: NSSize, dark: Bool, name: String) {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let data = png(view, size: size, dark: dark)
            guard !data.isEmpty else { warn("snapshot '\(name)' rendered no image"); return }
            try data.write(to: url.appendingPathComponent("\(name).png"))
        } catch {
            warn("snapshot '\(name)' failed: \(error)")
        }
    }

    /// Saves the whole window, title bar and toolbar included, as `<MOKA_SNAPSHOT_DIR>/<name>.png` (2x).
    @MainActor public static func writeWindow(_ window: NSWindow, dark: Bool, name: String) {
        guard let dir = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"], !dir.isEmpty,
              let frameView = window.contentView?.superview else { return }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        frameView.layoutSubtreeIfNeeded()
        let size = frameView.bounds.size
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: rep)
        _ = size
        do {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try rep.representation(using: .png, properties: [:])?.write(to: url.appendingPathComponent("\(name).png"))
        } catch { warn("window snapshot '\(name)' failed: \(error)") }
    }

    static func warn(_ message: String) {
        FileHandle.standardError.write(Data("ViewSnapshot: \(message)\n".utf8))
    }
}

/// Selects a Roast (or PhpStorm) theme in memory for a test body, then restores the previous selection and appearance.
/// Initialises `NSApplication.shared`. Never writes any file; for Roast it only reads the repo's bundled fonts.
public enum RoastTestTheme {
    private static let fontsRegistered: Void = {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Fonts")
        let fonts = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension.lowercased() == "ttf" }
        // The result is ignored on purpose: a font already registered (by the app or an earlier call) reports an error,
        // which is harmless. Missing fonts are caught by the family guard in `with`.
        CTFontManagerRegisterFontURLs(fonts as CFArray, .process, true, nil)
    }()

    /// Registers every .ttf in the repo's Resources/Fonts for this process (once). The app registers them at launch,
    /// so test processes need this to get the Roast families instead of the system font.
    public static func registerRepoFonts() { _ = fontsRegistered }

    @MainActor public static func with(dark: Bool, roast: Bool, _ body: () throws -> Void) rethrows {
        let app = NSApplication.shared
        let savedAppearance = app.appearance
        let saved = ThemeRegistry.shared.selection
        defer {
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            ThemeRegistry.shared.apply(settings: s)
            app.appearance = savedAppearance
        }
        var s = AppSettings()
        s.lightThemeID = roast ? BuiltInThemes.lightRoastID : BuiltInThemes.lightID
        s.darkThemeID = roast ? BuiltInThemes.darkRoastID : BuiltInThemes.darkID
        ThemeRegistry.shared.apply(settings: s)
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        registerRepoFonts()
        let want = UITokens.current.uiFamily
        if UI.Font.ui(12).familyName != want {
            ViewSnapshot.warn("WARNING: font family '\(want ?? "nil")' is not available; snapshots will use the system font")
        }
        try body()
    }
}
