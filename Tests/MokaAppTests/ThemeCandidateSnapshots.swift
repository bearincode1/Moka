import XCTest
import AppKit
@testable import MokaApp
import MokaCore
@testable import MokaAgents

/// Every built-in theme rendered on a whole project window. Writes PNGs to `MOKA_SNAPSHOT_DIR`; asserts nothing about pixels.
@MainActor
final class ThemeCandidateSnapshots: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
        root = canonicalPath(NSTemporaryDirectory() + "theme-candidates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        try """
        <?php

        namespace App\\Cart;

        /** Sums a cart and applies the bundle discount. */
        final class Cart
        {
            private const TAX = 1.21;

            public function __construct(private array $lines = []) {}

            public function total(): float
            {
                $sum = 0;
                foreach ($this->lines as $line) {
                    $sum += $line->price * $line->quantity; // net
                }
                return round($sum * self::TAX, 2);
            }
        }

        """.write(toFile: root + "/src/Cart.php", atomically: true, encoding: .utf8)
        try "# Shop\n".write(toFile: root + "/README.md", atomically: true, encoding: .utf8)
        record = ProjectRecord(name: "shop", rootPath: root)
    }

    override func tearDown() async throws {
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey, c.agentsSourcesKey, c.agentsListModeKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []
        guard let record else { return }   // skipped before anything was set up
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    func testCandidates() async throws {
        let candidates = [BuiltInThemes.darkRoast, BuiltInThemes.lightRoast, BuiltInThemes.tundra, BuiltInThemes.terracotta, BuiltInThemes.glassDark, BuiltInThemes.glassLight]
        let registry = ThemeRegistry.shared
        let saved = registry.selection, savedUser = registry.userThemes, savedAppearance = NSApplication.shared.appearance
        defer {
            registry.userThemes = savedUser
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            registry.apply(settings: s)
            NSApp.appearance = savedAppearance
        }
        RoastTestTheme.registerRepoFonts()
        for theme in candidates {
            var s = AppSettings()
            if theme.isDark { s.darkThemeID = theme.id } else { s.lightThemeID = theme.id }
            registry.apply(settings: s)
            NSApp.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
            let c = ProjectWindowController(project: record)
            controllers.append(c)
            let content = try XCTUnwrap(c.window?.contentView)
            let size = NSSize(width: 1280, height: 800)
            c.window?.setContentSize(size)
            await c.bootstrapTask?.value
            c.showTool(.project)
            c.openFile(root + "/src/Cart.php")
            ThemeApplier.reapplyAll()
            for _ in 0..<10 { content.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            ViewSnapshot.write(content, size: size, dark: theme.isDark, name: "theme-\(theme.id)")
            if let window = c.window {
                window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 716), display: true)
                for _ in 0..<5 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
                ViewSnapshot.writeWindow(window, dark: theme.isDark, name: "window-\(theme.id)")
            }
        }
    }

    /// The same window at its minimum size and at interface sizes 11 and 16, light and dark Roast.
    func testSizes() async throws {
        let registry = ThemeRegistry.shared
        let saved = registry.selection, savedAppearance = NSApplication.shared.appearance, savedInterface = UITokens.interface
        defer {
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            registry.apply(settings: s)
            NSApp.appearance = savedAppearance
            UITokens.interface = savedInterface
        }
        RoastTestTheme.registerRepoFonts()
        let cases: [(String, Double, NSSize)] = [("min", 13, NSSize(width: 700, height: 420)), ("ui11", 11, NSSize(width: 1280, height: 716)),
                                                 ("ui16", 16, NSSize(width: 1280, height: 716)), ("wide", 13, NSSize(width: 1440, height: 900))]
        for theme in [BuiltInThemes.lightRoast, BuiltInThemes.darkRoast] {
            for (label, ui, size) in cases {
                var s = AppSettings()
                if theme.isDark { s.darkThemeID = theme.id } else { s.lightThemeID = theme.id }
                registry.apply(settings: s)
                UITokens.interface = UITokens.Interface(settingsFamily: s.interfaceFontFamily, size: ui)
                NSApp.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
                let c = ProjectWindowController(project: record)
                controllers.append(c)
                await c.bootstrapTask?.value
                c.showTool(.project)
                c.openFile(root + "/src/Cart.php")
                ThemeApplier.reapplyAll()
                guard let window = c.window else { continue }
                window.setFrame(NSRect(origin: .zero, size: size), display: true)
                for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
                ViewSnapshot.writeWindow(window, dark: theme.isDark, name: "size-\(label)-\(theme.id)")
                c.close()
            }
        }
    }
    /// The workspace tools that take the centre (Reviews, Tasks, Recipes), light and dark Roast.
    func testWorkspaceTools() async throws {
        let registry = ThemeRegistry.shared
        let saved = registry.selection, savedAppearance = NSApplication.shared.appearance
        defer {
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            registry.apply(settings: s)
            NSApp.appearance = savedAppearance
        }
        RoastTestTheme.registerRepoFonts()
        for theme in [BuiltInThemes.lightRoast, BuiltInThemes.darkRoast] {
            for tool in [StatusBar.Tool.review, .taskManager, .workflows] {
                var s = AppSettings()
                if theme.isDark { s.darkThemeID = theme.id } else { s.lightThemeID = theme.id }
                registry.apply(settings: s)
                NSApp.appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
                let c = ProjectWindowController(project: record)
                controllers.append(c)
                await c.bootstrapTask?.value
                c.showTool(tool)
                ThemeApplier.reapplyAll()
                guard let window = c.window else { continue }
                window.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 716), display: true)
                for _ in 0..<6 { window.contentView?.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
                ViewSnapshot.writeWindow(window, dark: theme.isDark, name: "workspace-\(tool.rawValue)-\(theme.id)")
                let radius = CGFloat(registry.resolvedStyle(dark: theme.isDark, settings: c.environment.settings).cornerRadius)
                if tool == .taskManager { XCTAssertEqual(c.taskManagerController?.panel.cornerRadius, radius) }
                if tool == .review, let review = c.reviewPanel { XCTAssertEqual((review.listPaneForTesting as? ThemedView)?.cornerRadius, radius) }
                c.close()
            }
        }
    }
}
