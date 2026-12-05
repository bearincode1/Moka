import AppKit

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

    /// Saves `<IDEM_SNAPSHOT_DIR>/<name>.png`; does nothing when the variable is unset.
    @MainActor public static func write(_ view: NSView, size: NSSize, dark: Bool, name: String) {
        guard let dir = ProcessInfo.processInfo.environment["IDEM_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? png(view, size: size, dark: dark).write(to: url.appendingPathComponent("\(name).png"))
    }
}

/// Selects a Roast (or PhpStorm) theme in memory for a test body, then restores the previous selection and appearance.
/// Never reads or writes any file.
public enum RoastTestTheme {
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
        try body()
    }
}
