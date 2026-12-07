import AppKit
import IDEmCore

extension Notification.Name {
    static let idemSettingsChanged = Notification.Name("IDEmSettingsChanged")
}

/// Global app state: settings and the project store.
@MainActor
final class AppEnvironment {
    static let shared = AppEnvironment()

    let store: ProjectStore
    /// User themes in Application Support, published to `ThemeRegistry.shared`.
    let themeStore: ThemeStore
    private(set) var settings: AppSettings

    init(store: ProjectStore = .shared) {
        self.store = store
        themeStore = ThemeStore(directory: store.baseURL.appendingPathComponent("themes", isDirectory: true), registry: .shared)
        settings = store.loadSettings()
        ThemeRegistry.shared.apply(settings: settings)
    }

    func update(_ change: (inout AppSettings) -> Void) {
        var s = settings
        change(&s)
        guard s != settings else { return }
        settings = s
        ThemeRegistry.shared.apply(settings: s)
        store.saveSettings(s)
        NotificationCenter.default.post(name: .idemSettingsChanged, object: nil)
    }

    var editorFont: NSFont {
        NSFont(name: settings.fontName, size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular) // font-sweep: allow editor font setting
    }

    var terminalFont: NSFont {
        NSFont(name: settings.fontName, size: max(10, settings.fontSize - 1))
            ?? NSFont.monospacedSystemFont(ofSize: max(10, settings.fontSize - 1), weight: .regular) // font-sweep: allow editor font setting
    }

    /// Cache directory for things shared across worktrees of one repository.
    func cacheDirectory(forRepositoryIdentity identity: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let safe = identity.unicodeScalars.reduce(into: UInt64(1469598103934665603)) { h, c in
            h = (h ^ UInt64(c.value)) &* 1099511628211
        }
        let name = (identity as NSString).deletingLastPathComponent.split(separator: "/").last.map(String.init) ?? "repo"
        let url = caches.appendingPathComponent("IDEm/index/\(name)-\(String(safe, radix: 16))", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
