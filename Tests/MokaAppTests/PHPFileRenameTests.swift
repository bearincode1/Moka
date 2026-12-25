import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// Renaming a PHP file or a folder: the list of what changes with it, making the changes, and going back.
@MainActor final class PHPFileRenameTests: XCTestCase {
    private var root = ""
    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory()) + "/moka-rename-\(UUID().uuidString)"
        try put("composer.json", #"{"autoload":{"psr-4":{"App\\":"src/"}},"autoload-dev":{"psr-4":{"App\\Tests\\":"tests/"}}}"#)
        try put("src/Shop/Cart.php", "<?php\nnamespace App\\Shop;\n\nfinal class Cart\n{\n    public function add(Line $l): Cart { return $this; }\n}\n")
        try put("src/Shop/Line.php", "<?php\nnamespace App\\Shop;\n\nclass Line\n{\n    public ?Cart $cart = null;\n}\n")
        try put("src/Pay.php", "<?php\nnamespace App;\n\nuse App\\Shop\\Cart;\n\nfunction pay(Cart $c) {}\n")
        try put("config/services.yaml", "services:\n    App\\Shop\\Cart: ~\n")
        try put("vendor/x/X.php", "<?php\nuse App\\Shop\\Cart;\n")
        try put("notes.md", "App\\Shop\\Cart\n")
    }
    override func tearDown() async throws { try? FileManager.default.removeItem(atPath: root) }

    private func put(_ rel: String, _ text: String) throws {
        try FileManager.default.createDirectory(atPath: (root + "/" + rel as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: root + "/" + rel, atomically: true, encoding: .utf8)
    }
    private func read(_ rel: String) -> String? { try? String(contentsOfFile: root + "/" + rel, encoding: .utf8) }
    private func exists(_ rel: String) -> Bool { FileManager.default.fileExists(atPath: root + "/" + rel) }
    private func plan(_ old: String, _ new: String, open: [String: String] = [:]) -> [String] {
        PHPFileRename.changes(from: root + "/" + old, to: root + "/" + new, root: root, excluded: [".git"], open: open).map {
            "\($0.match.path.dropFirst(root.count + 1)):\($0.match.line + 1) \(($0.match.text as NSString).substring(with: NSRange(location: $0.match.column, length: $0.match.length)))>\($0.newText)"
        }
    }

    func testTheListOfAFile() {
        XCTAssertEqual(plan("src/Shop/Cart.php", "src/Shop/Basket.php"),
                       ["src/Shop/Cart.php:4 Cart>Basket", "src/Shop/Cart.php:6 Cart>Basket", "config/services.yaml:2 App\\Shop\\Cart>App\\Shop\\Basket",
                        "src/Pay.php:4 App\\Shop\\Cart>App\\Shop\\Basket", "src/Pay.php:6 Cart>Basket", "src/Shop/Line.php:6 Cart>Basket"])
        XCTAssertEqual(plan("src/Shop/Cart.php", "src/Cart.php"),
                       ["src/Shop/Cart.php:2 App\\Shop>App", "src/Shop/Cart.php:6 Line>Shop\\Line", "config/services.yaml:2 App\\Shop\\Cart>App\\Cart",
                        "src/Pay.php:4 App\\Shop\\Cart>App\\Cart", "src/Shop/Line.php:2 >\n\nuse App\\Cart;"])
    }

    func testTheListOfAFolder() {
        XCTAssertEqual(plan("src/Shop", "src/Store"),
                       ["src/Shop/Cart.php:2 App\\Shop>App\\Store", "src/Shop/Line.php:2 App\\Shop>App\\Store", "config/services.yaml:2 App\\Shop\\Cart>App\\Store\\Cart",
                        "src/Pay.php:4 App\\Shop\\Cart>App\\Store\\Cart"])
    }

    /// Composer lets a namespace be in several folders.
    func testANeighbourInAnotherFolder() throws {
        try put("composer.json", #"{"autoload":{"psr-4":{"App\\":["src/","more/"]}}}"#)
        try put("more/Shop/Line.php", try XCTUnwrap(read("src/Shop/Line.php")))
        try FileManager.default.removeItem(atPath: root + "/src/Shop/Line.php")
        XCTAssertTrue(plan("src/Shop/Cart.php", "src/Cart.php").contains("src/Shop/Cart.php:6 Line>Shop\\Line"))
    }

    func testWhatChangesNoClass() throws {
        try put("src/helpers.php", "<?php\nfunction helpers() {}\n")
        XCTAssertEqual(plan("src/helpers.php", "src/functions.php"), [])
        XCTAssertEqual(plan("src/Shop/Cart.php", "src/Shop/Cart.php.bak"), [])
        XCTAssertEqual(plan("src/Shop/Cart.php", "src/Shop/old-cart.php"), [], "not the name of a class")
        XCTAssertEqual(plan("notes.md", "Cart.md"), [])
    }

    func testAnOpenFileIsReadFromItsEditor() {
        let text = "<?php\nnamespace App;\n\nnew Shop\\Cart;\n"
        XCTAssertEqual(plan("src/Shop/Cart.php", "src/Shop/Basket.php", open: [root + "/src/Pay.php": text]).filter { $0.hasPrefix("src/Pay") }, ["src/Pay.php:4 Shop\\Cart>Shop\\Basket"])
    }

    func testTheClassUnderTheCaret() {
        let text = "<?php\nclass Cart {}\nclass Other {}\nnew Cart;"
        XCTAssertTrue(PHPFileRename.isClassOfItsFile("Cart", at: 1, in: text, path: "/p/Cart.php"))
        XCTAssertFalse(PHPFileRename.isClassOfItsFile("Cart", at: 3, in: text, path: "/p/Cart.php"))
        XCTAssertFalse(PHPFileRename.isClassOfItsFile("Other", at: 2, in: text, path: "/p/Cart.php"))
    }

    // MARK: In the window

    private func window() async -> ProjectWindowController {
        let c = ProjectWindowController(project: ProjectRecord(name: "shop", rootPath: root), environment: AppEnvironment(store: ProjectStore(baseURL: URL(fileURLWithPath: root + "/.data"))))
        await c.bootstrapTask?.value
        return c
    }
    private func wait(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done(), what)
    }

    func testRenamingAndGoingBack() async throws {
        let c = await window()
        defer { c.close() }
        let old = root + "/src/Shop/Cart.php", new = root + "/src/Billing/Basket.php"
        c.openFile(root + "/src/Pay.php"); c.openFile(old)
        let doc = try XCTUnwrap(c.current.document(for: old)), before = ["src/Shop/Cart.php", "src/Shop/Line.php", "src/Pay.php", "config/services.yaml"].map(read)
        c.rename(old, to: new)
        await c.renameTask?.value
        XCTAssertEqual(c.findPanel.statusForTesting, "Rename Cart.php to \(new.dropFirst(root.count + 1)): 9 changes in 4 files")
        XCTAssertEqual(c.findPanel.replaceTitleForTesting, "Rename")
        XCTAssertTrue(exists("src/Shop/Cart.php")); XCTAssertEqual(doc.text, before[0], "nothing yet")
        let yaml = try XCTUnwrap(c.findPanel.rowsForTesting.firstIndex { $0.contains("services.yaml") })
        c.findPanel.tickForTesting(row: yaml)

        c.findPanel.replaceForTesting()
        try await wait("renamed") { self.exists("src/Billing/Basket.php") && c.findPanel.statusForTesting.hasPrefix("Renamed") }
        XCTAssertEqual(c.findPanel.statusForTesting, "Renamed Cart.php to src/Billing/Basket.php: 8 changes in 3 files.")
        XCTAssertFalse(exists("src/Shop/Cart.php"))
        XCTAssertEqual(read("src/Billing/Basket.php"), "<?php\nnamespace App\\Billing;\n\nuse App\\Shop\\Line;\n\nfinal class Basket\n{\n    public function add(Line $l): Basket { return $this; }\n}\n")
        XCTAssertEqual(read("src/Pay.php"), "<?php\nnamespace App;\n\nuse App\\Billing\\Basket;\n\nfunction pay(Basket $c) {}\n")
        XCTAssertEqual(read("src/Shop/Line.php"), "<?php\nnamespace App\\Shop;\n\nuse App\\Billing\\Basket;\n\nclass Line\n{\n    public ?Basket $cart = null;\n}\n")
        XCTAssertEqual(read("config/services.yaml"), before[3], "left out")
        XCTAssertTrue(c.current.document(for: new) === doc, "its tab stays")
        XCTAssertEqual(doc.text, read("src/Billing/Basket.php")); XCTAssertFalse(doc.isDirty)
        XCTAssertEqual(c.current.panes.current, new); XCTAssertEqual(c.current.panes.tabs(in: 0).count, 2)
        XCTAssertFalse(c.findPanel.canReplaceForTesting, "once")

        c.findPanel.undoForTesting()
        try await wait("undone") { c.findPanel.statusForTesting.hasPrefix("Undone") }
        XCTAssertEqual(["src/Shop/Cart.php", "src/Shop/Line.php", "src/Pay.php", "config/services.yaml"].map(read), before)
        XCTAssertFalse(exists("src/Billing"), "the folder was made for it")
        XCTAssertEqual(doc.path, old); XCTAssertEqual(doc.text, before[0])
    }

    /// Any file: what is open of it is still that file, with its edits.
    func testAPlainRenameKeepsTheTabAndItsEdits() async throws {
        let c = await window()
        defer { c.close() }
        c.openFile(root + "/notes.md")
        let doc = try XCTUnwrap(c.current.activeDocument)
        doc.change(to: "more\n")
        c.breakpoints = [doc.path: [0]]
        defer { c.breakpoints = [:] }
        c.rename(root + "/notes.md", to: root + "/docs/read.md")
        await c.renameTask?.value
        XCTAssertFalse(exists("notes.md"))
        XCTAssertEqual(doc.path, root + "/docs/read.md"); XCTAssertEqual(doc.text, "more\n")
        XCTAssertEqual(c.breakpoints, [doc.path: [0]])
        c.save(doc)
        XCTAssertEqual(read("docs/read.md"), "more\n"); XCTAssertFalse(exists("notes.md"), "not made again")
    }

    func testAnotherFileIsNeverWrittenOver() async throws {
        let c = await window()
        defer { c.close() }
        let line = read("src/Shop/Line.php"), old = root + "/src/Shop/Cart.php"
        c.rename(old, to: root + "/src/Shop/Line.php")
        await c.renameTask?.value
        XCTAssertTrue(exists("src/Shop/Cart.php")); XCTAssertEqual(read("src/Shop/Line.php"), line)
        c.rename(old, to: root + "/src/Shop/Basket.php")
        await c.renameTask?.value
        try put("src/Shop/Basket.php", "mine")
        c.findPanel.replaceForTesting()
        XCTAssertTrue(c.findPanel.statusForTesting.hasPrefix("Not renamed"), c.findPanel.statusForTesting)
        XCTAssertEqual(read("src/Shop/Basket.php"), "mine"); XCTAssertTrue(read("src/Pay.php")!.contains("Shop\\Cart"))
    }

    func testSnapshots() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let p = ResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
                p.propose(.init(verb: "Rename", doing: "", done: "", apply: { _ in }, undo: { _ in }), title: "Rename Cart.php to Billing/Basket.php: 9 changes in 4 files", root: root,
                          changes: PHPFileRename.changes(from: root + "/src/Shop/Cart.php", to: root + "/src/Billing/Basket.php", root: root, excluded: [], open: [:]))
                let dock = ToolDock(anchor: .bottom)
                dock.fill = { $0.editor }
                dock.show(.find, view: p)
                let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                w.contentView = dock
                dock.layoutSubtreeIfNeeded()
                ViewSnapshot.write(dock, size: NSSize(width: 900, height: 480), dark: dark, name: "rename-\(dark ? "dark" : "light")")
                w.close()
            }
        }
    }
}
