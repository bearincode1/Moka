import AppKit

/// Runs a closure whenever the theme changes (`ThemeRegistry.didChange`) or the owning view is told its appearance
/// changed (`appearanceChanged()`, from `viewDidChangeEffectiveAppearance`). The owner keeps it as a property; it removes
/// its notification observer on deinit.
@MainActor public final class RoastAppearanceObserver {
    private let onChange: @MainActor () -> Void
    private var token: NSObjectProtocol?

    public init(_ onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        token = NotificationCenter.default.addObserver(forName: ThemeRegistry.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onChange() }
        }
    }

    /// Call from `viewDidChangeEffectiveAppearance()`.
    public func appearanceChanged() { onChange() }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}
