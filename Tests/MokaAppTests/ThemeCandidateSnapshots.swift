import XCTest
import AppKit
@testable import MokaApp
import MokaCore
@testable import MokaAgents

/// Candidate built-in themes, rendered on a whole project window for the owner to choose from. They live here, not in
/// `BuiltInThemes`, until the list is decided. Writes PNGs to `MOKA_SNAPSHOT_DIR`; asserts nothing about pixels.
@MainActor
final class ThemeCandidateSnapshots: XCTestCase {
    /// Cool slate dark theme modelled on Rex's "Midnight Tundra".
    static let tundra: Theme = {
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 14; style.gap = 6; style.windowBackground = "#0E141B"
        let text = "#C9D4DE", secondary = "#8894A0", muted = "#65717D"
        return Theme(
            id: "tundra", name: "Tundra", isDark: true,
            chrome: ["panel": "#151B21", "editor": "#121820", "border": "#2D353D", "hover": "#C9D4DE0B", "selected": "#C9D4DE18",
                     "treeSelection": "#C9D4DE18", "accent": "#8FB8D8", "text": text, "secondaryText": secondary,
                     "meadow": "#7FB88A", "marigold": "#D8B174", "tangerine": "#E0A27E", "poppy": "#D9707C", "plum": "#A58CC7",
                     "lagoon": "#6DA3CF", "rim": "#C9D4DE16", "fill": "#C9D4DE0D", "mutedText": muted, "composer": "#0E141B"],
            editor: ["background": "#121820", "foreground": text, "currentLine": "#C9D4DE0B", "selection": "#24384A",
                     "gutterText": "#4F6272", "gutterCurrentText": secondary, "errorColor": "#D9707C", "warningColor": "#D8B174",
                     "infoColor": "#6DA3CF", "addedColor": "#7FB88A", "modifiedColor": "#6DA3CF", "deletedColor": "#D9707C"],
            tokens: ["keyword": "#A58CC7", "type": "#D8B174", "function": "#8ABDE4", "variable": text, "string": "#99CFA3",
                     "number": "#E8C88F", "comment": muted, "operator": "#8CCED0", "tag": "#E88A95", "attribute": "#D8B174",
                     "punctuation": secondary, "constant": "#E8C88F", "annotation": "#BDA6DD", "escape": "#6FB5B8",
                     "heading": "#8ABDE4", "link": "#6DA3CF", "plain": text],
            style: style, source: BuiltInThemes.roastSource)
    }()

    /// Warm clay light theme modelled on Rex's "Terracotta Noon".
    static let terracotta: Theme = {
        var style = ThemeStyle()
        style.islands = true; style.cornerRadius = 14; style.gap = 6; style.windowBackground = "#EEE5DE"
        let text = "#4A382C", secondary = "#766559", muted = "#918276"
        return Theme(
            id: "terracotta", name: "Terracotta", isDark: false,
            chrome: ["panel": "#F9EFE6", "editor": "#FBF5F0", "border": "#E3D6CA", "hover": "#4A382C0C", "selected": "#4A382C17",
                     "treeSelection": "#4A382C17", "accent": "#AA4A26", "text": text, "secondaryText": secondary,
                     "meadow": "#497125", "marigold": "#896000", "tangerine": "#BE5834", "poppy": "#B24226", "plum": "#9D5680",
                     "lagoon": "#426A98", "rim": "#4A382C1F", "fill": "#4A382C0C", "mutedText": muted, "composer": "#FEFAF5"],
            editor: ["background": "#FBF5F0", "foreground": text, "currentLine": "#4A382C0A", "selection": "#F0D4B8",
                     "gutterText": "#B5A698", "gutterCurrentText": secondary, "errorColor": "#B24226", "warningColor": "#A97A16",
                     "infoColor": "#47709F", "addedColor": "#5F8A3A", "modifiedColor": "#47709F", "deletedColor": "#BD4A2D"],
            tokens: ["keyword": "#9D5680", "type": "#896000", "function": "#426A98", "variable": text, "string": "#497125",
                     "number": "#BD4A2D", "comment": muted, "operator": "#3E8570", "tag": "#BD4A2D", "attribute": "#896000",
                     "punctuation": secondary, "constant": "#BD4A2D", "annotation": "#9D5680", "escape": "#3E8570",
                     "heading": "#426A98", "link": "#426A98", "plain": text],
            style: style, source: BuiltInThemes.roastSource)
    }()

    /// PhpStorm New UI colours as islands over a translucent window: the desktop shows through the chrome.
    static func glass(_ base: Theme, id: String, name: String) -> Theme {
        var t = base
        t.id = id; t.name = name
        t.style.islands = true; t.style.cornerRadius = 12; t.style.gap = 6
        t.style.material = "underWindow"; t.style.chromeOpacity = 0.72; t.style.editorOpacity = 0.94
        return t
    }
    static let glassDark = glass(BuiltInThemes.phpstormDark, id: "moka-glass-dark", name: "Moka Glass Dark")
    static let glassLight = glass(BuiltInThemes.phpstormLight, id: "moka-glass-light", name: "Moka Glass Light")

    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []

    override func setUp() async throws {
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
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    func testCandidates() async throws {
        let candidates = [BuiltInThemes.darkRoast, BuiltInThemes.lightRoast, Self.tundra, Self.terracotta, Self.glassDark, Self.glassLight]
        let registry = ThemeRegistry.shared
        let saved = registry.selection, savedUser = registry.userThemes, savedAppearance = NSApplication.shared.appearance
        defer {
            registry.userThemes = savedUser
            var s = AppSettings(); s.lightThemeID = saved.light; s.darkThemeID = saved.dark
            registry.apply(settings: s)
            NSApp.appearance = savedAppearance
        }
        RoastTestTheme.registerRepoFonts()
        registry.userThemes = savedUser + [Self.tundra, Self.terracotta, Self.glassDark, Self.glassLight]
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
        }
    }
}
