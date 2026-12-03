import AppKit

/// Holds the built-in and user themes, knows which one is active per appearance, and caches the resolved result.
public final class ThemeRegistry: @unchecked Sendable {
    public static let shared = ThemeRegistry()
    public static let didChange = Notification.Name("IDEmThemesDidChange")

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
            return chosen.completed(over: baseLocked(for: chosen))
        }
    }

    /// Built-in whose values fill gaps in `theme`.
    private func baseLocked(for theme: Theme) -> Theme {
        theme.isDark ? BuiltInThemes.phpstormDark : BuiltInThemes.phpstormLight
    }

    /// Tells the registry which themes the settings select (call whenever settings load or change).
    public func apply(settings: AppSettings) {
        let changed = lock.withLock { () -> Bool in
            let new = (light: settings.lightThemeID, dark: settings.darkThemeID)
            defer { _selection = new }
            return new != _selection
        }
        if changed { invalidate() }
    }

    /// The completed theme in effect for an appearance (cached).
    public func resolvedTheme(dark: Bool) -> Theme {
        if let t = lock.withLock({ resolvedThemes[dark] }) { return t }
        let id = lock.withLock { dark ? _selection.dark : _selection.light }
        let t = activeCompleted(dark: dark, id: id)
        lock.withLock { resolvedThemes[dark] = t }
        return t
    }

    /// The `ChromeTheme` in effect for an appearance (cached).
    public func resolvedChrome(dark: Bool) -> ChromeTheme {
        if let c = lock.withLock({ resolvedChrome[dark] }) { return c }
        let c = resolvedTheme(dark: dark).chromeTheme
        lock.withLock { resolvedChrome[dark] = c }
        return c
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
