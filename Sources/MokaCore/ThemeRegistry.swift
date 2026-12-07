import AppKit

/// Holds the built-in and user themes, knows which one is active per appearance, and caches the resolved result.
public final class ThemeRegistry: @unchecked Sendable {
    public static let shared = ThemeRegistry()
    /// Posted by `invalidate()` on the calling thread, which is the main thread in the app. Views that draw their own
    /// colours are redrawn by `ThemeApplier.reapplyAll` (the window sweep), not by a bare `invalidate()`.
    public static let didChange = Notification.Name("MokaThemesDidChange")

    private let lock = NSLock()
    private var _builtIns = BuiltInThemes.all
    private var _userThemes: [Theme] = []
    private var _selection = (light: BuiltInThemes.lightID, dark: BuiltInThemes.darkID)
    private var _generation = 0
    private var resolvedThemes: [Bool: Theme] = [:]
    private var resolvedChrome: [Bool: ChromeTheme] = [:]

    public init() {}

    public var builtIns: [Theme] {
        get { lock.withLock { _builtIns } }
        set { lock.withLock { _builtIns = newValue }; invalidate() }
    }
    public var userThemes: [Theme] {
        get { lock.withLock { _userThemes } }
        set { lock.withLock { _userThemes = newValue }; invalidate() }
    }
    /// Increases every time the registry is invalidated; lets other modules key their own caches.
    public var generation: Int { lock.withLock { _generation } }

    /// Built-ins followed by user themes; a user theme shadows a built-in with the same id.
    public var all: [Theme] { lock.withLock { allLocked() } }

    private func allLocked() -> [Theme] {
        let userIDs = Set(_userThemes.map(\.id))
        return _builtIns.filter { !userIDs.contains($0.id) } + _userThemes
    }

    public func theme(id: String) -> Theme? { lock.withLock { allLocked().first { $0.id == id } } }

    /// The theme chosen for an appearance; an unknown id falls back to that appearance's built-in default.
    public func active(dark: Bool, settings: AppSettings) -> Theme {
        activeCompleted(dark: dark, id: dark ? settings.darkThemeID : settings.lightThemeID)
    }

    private func activeCompleted(dark: Bool, id: String) -> Theme {
        lock.withLock {
            let all = allLocked()
            let fallbackID = BuiltInThemes.defaultID(dark: dark)
            let fallback = all.first { $0.id == fallbackID } ?? (dark ? BuiltInThemes.phpstormDark : BuiltInThemes.phpstormLight)
            let chosen = all.first { $0.id == id } ?? fallback
            return ThemeDerivation.complete(chosen)
        }
    }

    /// The theme ids currently selected for light and dark appearance.
    public var selection: (light: String, dark: String) { lock.withLock { _selection } }

    /// Tells the registry which themes the settings select (call whenever settings load or change).
    public func apply(settings: AppSettings) {
        let changed = lock.withLock { () -> Bool in
            let new = (light: settings.lightThemeID, dark: settings.darkThemeID)
            defer { _selection = new }
            return new != _selection
        }
        if changed { invalidate() }
    }

    /// Test hook: runs after a resolution is computed and before it is stored.
    var _afterComputeHook: (() -> Void)?

    /// The completed theme in effect for an appearance (cached).
    public func resolvedTheme(dark: Bool) -> Theme {
        let (cached, gen, id) = lock.withLock { (resolvedThemes[dark], _generation, dark ? _selection.dark : _selection.light) }
        if let cached { return cached }
        let t = activeCompleted(dark: dark, id: id)
        _afterComputeHook?()
        // Store only if nothing invalidated the registry while computing; otherwise the value may be stale.
        lock.withLock { if _generation == gen { resolvedThemes[dark] = t } }
        return t
    }

    /// The `ChromeTheme` in effect for an appearance (cached).
    public func resolvedChrome(dark: Bool) -> ChromeTheme {
        let (cached, gen) = lock.withLock { (resolvedChrome[dark], _generation) }
        if let cached { return cached }
        let c = resolvedTheme(dark: dark).chromeTheme.withReadableSecondary()
        lock.withLock { if _generation == gen { resolvedChrome[dark] = c } }
        return c
    }

    /// Slider ranges for the style overrides (also applied to theme values).
    public static let cornerRadiusRange = 0.0...24.0
    public static let gapRange = 0.0...12.0
    public static let opacityRange = 0.5...1.0
    /// Background materials a theme or the settings may name.
    public static let materials = ["none", "sidebar", "underWindow", "headerView", "popover"]

    /// The style in effect for an appearance: each settings override wins over the active theme's value, field by field.
    public func resolvedStyle(dark: Bool, settings: AppSettings) -> ThemeStyle {
        var s = resolvedTheme(dark: dark).style
        if let v = settings.islandsOverride { s.islands = v }
        if let v = settings.cornerRadiusOverride { s.cornerRadius = v }
        if let v = settings.gapOverride { s.gap = v }
        if let v = settings.materialOverride { s.material = v }
        if let v = settings.chromeOpacityOverride { s.chromeOpacity = v }
        if let v = settings.editorOpacityOverride { s.editorOpacity = v }
        if !Self.materials.contains(s.material) { s.material = "none" }
        s.chromeOpacity = min(max(s.chromeOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        s.editorOpacity = min(max(s.editorOpacity, Self.opacityRange.lowerBound), Self.opacityRange.upperBound)
        s.cornerRadius = min(max(s.cornerRadius, Self.cornerRadiusRange.lowerBound), Self.cornerRadiusRange.upperBound)
        s.gap = min(max(s.gap, Self.gapRange.lowerBound), Self.gapRange.upperBound)
        return s
    }

    /// Drops cached resolutions and tells observers to redraw.
    public func invalidate() {
        lock.withLock {
            _generation += 1
            resolvedThemes = [:]
            resolvedChrome = [:]
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
