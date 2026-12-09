import XCTest
import AppKit
import SwiftUI
import MokaCore
@testable import MokaGit
@testable import MokaApp

/// Renders the surfaces that have no snapshot of their own, under Dark Roast, Light Roast and Moka Dark, so the look
/// can be reviewed side by side. Writes PNGs to `MOKA_SNAPSHOT_DIR`; asserts nothing about pixels.
@MainActor
final class LookAuditSnapshots: XCTestCase {
    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil,
                          "writes pictures for review and checks nothing: set MOKA_SNAPSHOT_DIR to run it")
    }

    static let variants: [(tag: String, dark: Bool, roast: Bool)] = [("dark-roast", true, true), ("light-roast", false, true), ("moka-dark", true, false)]

    private func settle(_ view: NSView?) {
        for _ in 0..<6 { RunLoop.current.run(until: Date().addingTimeInterval(0.05)); view?.layoutSubtreeIfNeeded() }
    }

    private func shoot(_ view: NSView, _ size: NSSize, dark: Bool, _ name: String) {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = view
        settle(view)
        ViewSnapshot.write(view, size: size, dark: dark, name: name)
        w.contentView = nil
        w.close()
    }

    func testSettingsPages() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("audit-themes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                var settings = AppSettings()
                let registry = ThemeRegistry()
                let store = ThemeStore(directory: dir, registry: registry)
                let appearance = AppearanceModel(store: store, registry: registry, readSettings: { settings },
                                                 writeSettings: { $0(&settings) }, reapply: {})
                appearance.refresh()
                let model = SettingsModel()
                for d in SettingsDestination.allCases {
                    let host = NSHostingView(rootView: SettingsView(model: model, appearance: appearance, destination: d))
                    shoot(host, NSSize(width: 800, height: 560), dark: v.dark, "audit-settings-\(d)-\(v.tag)")
                }
            }
        }
    }

    func testWelcome() {
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let model = WelcomeModel()   // seeded here: never reads the user's recent projects
                model.recents = [ProjectRecord(name: "shop", rootPath: "/Users/me/projects/shop"),
                                 ProjectRecord(name: "billing-api", rootPath: "/Users/me/projects/billing-api")]
                let host = NSHostingView(rootView: WelcomeView(model: model, open: { _ in }, browse: {}))
                shoot(host, NSSize(width: 760, height: 460), dark: v.dark, "audit-welcome-\(v.tag)")
            }
        }
    }

    func testBottomTools() {
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let find = ResultsPanel(frame: .zero)
                find.show(title: "Find in project", root: "/p", results: [
                    ResultLine(path: "/p/src/Cart.php", line: 11, column: 8, length: 5, text: "        $total = $this->sum();"),
                    ResultLine(path: "/p/src/Cart.php", line: 40, column: 15, length: 5, text: "        return $total * 1.21;"),
                    ResultLine(path: "/p/src/Order.php", line: 3, column: 4, length: 5, text: "    $total = 0;")])
                shoot(find, NSSize(width: 900, height: 260), dark: v.dark, "audit-find-\(v.tag)")

                let tests = TestResultsPanel(frame: .zero)
                let suite = TestNode(name: "CartTest"); suite.isSuiteFlag = true
                let ok = TestNode(name: "testSum"); ok.time = 0.02
                let bad = TestNode(name: "testDiscount"); bad.status = .failed; bad.message = "Failed asserting that 9 matches 10"
                suite.children = [ok, bad]
                tests.begin(command: "vendor/bin/phpunit", root: "/p")
                tests.appendOutput("PHPUnit 11.0\n\nF.\n\nFAILURES!\n")
                tests.finish(roots: [suite], exitCode: 1, elapsed: 1.2)
                shoot(tests, NSSize(width: 900, height: 260), dark: v.dark, "audit-tests-\(v.tag)")

                let structure = StructurePanel(frame: .zero)
                let loc = SourceLocation(path: "/p/src/Cart.php", range: TextRange(start: TextPosition(line: 1, character: 0), end: TextPosition(line: 1, character: 4)))
                structure.update(symbols: [
                    SymbolInfo(name: "Cart", qualifiedName: "App\\Cart", kind: .class, location: loc),
                    SymbolInfo(name: "sum", qualifiedName: "App\\Cart::sum", kind: .method, location: loc),
                    SymbolInfo(name: "TAX", qualifiedName: "App\\Cart::TAX", kind: .constant, location: loc)])
                shoot(structure, NSSize(width: 280, height: 260), dark: v.dark, "audit-structure-\(v.tag)")

                shoot(StatusBar(), NSSize(width: 900, height: 28), dark: v.dark, "audit-statusbar-\(v.tag)")
            }
        }
    }

    func testNewWorktreeSheet() {
        for v in Self.variants {
            RoastTestTheme.with(dark: v.dark, roast: v.roast) {
                let repo = GitRepository(worktreeRoot: "/p", commonDir: "/p/.git", mainWorktreePath: "/p")
                let model = NewWorktreeModel(repo: repo, settings: ProjectSettings(), localBranches: ["main", "dev"],
                                             remoteBranches: ["origin/main"], base: "main", usedBranches: [])
                let host = NSHostingView(rootView: NewWorktreeView(model: model))
                shoot(host, host.fittingSize, dark: v.dark, "audit-newworktree-\(v.tag)")
            }
        }
    }
}
