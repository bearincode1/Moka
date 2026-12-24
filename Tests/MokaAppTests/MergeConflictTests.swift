import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaGitUI
@testable import MokaApp

/// Resolving conflicts above the editor, in a window on a repository in the middle of a merge.
@MainActor final class MergeConflictTests: XCTestCase {
    override func setUp() async throws {
        for k in ["Moka.conflictsShowBoth", "Moka.conflictsBothHeight"] { UserDefaults.standard.removeObject(forKey: k) }
    }
    override func tearDown() async throws { try await setUp() }

    static let base = "<?php\n\nfunction total($items)\n{\n    $sum = 0;\n    foreach ($items as $item) {\n        $sum += $item->price;\n    }\n\n    return $sum;\n}\n\nfunction tax($total)\n{\n    return $total * 0.21;\n}\n"
    static let mine = base.replacingOccurrences(of: "$item->price;", with: "$item->price * $item->units;").replacingOccurrences(of: "* 0.21", with: "* self::VAT")
    static let theirs = base.replacingOccurrences(of: "$item->price;", with: "$item->net();").replacingOccurrences(of: "* 0.21", with: "* config('shop.tax')")

    private func wait(_ what: String, _ done: () async throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end { if try await done() { return }; try await Task.sleep(for: .milliseconds(25)) }
        XCTFail("never: " + what)
    }

    private func merging(before: String = "", body: (ProjectWindowController, String, GitOperations) async throws -> Void) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("moka-merge-\(UUID())")
        let root = temp.appendingPathComponent("shop")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let path = canonicalPath(root.path), ops = GitOperations(root: path), file = path + "/Cart.php"
        for a in [["init", "-q", "-b", "main"], ["config", "user.email", "t@example.com"], ["config", "user.name", "T"], ["config", "commit.gpgsign", "false"]] { try await ops.git(a) }
        func commit(_ text: String, _ message: String) async throws {
            try text.replacingOccurrences(of: "<?php\n", with: "<?php\n" + before).write(toFile: file, atomically: true, encoding: .utf8)
            try await ops.stage(["Cart.php"]); try await ops.commit(message: message)
        }
        try await commit(Self.base, "first")
        try await ops.createBranch(name: "feature")
        try await commit(Self.theirs, "theirs")
        try await ops.checkout(branch: "main")
        try await commit(Self.mine, "mine")
        _ = try? await ops.merge(branch: "feature")
        let environment = AppEnvironment(store: ProjectStore(baseURL: temp.appendingPathComponent("app-data")))
        let c = ProjectWindowController(project: ProjectRecord(name: "shop", rootPath: path), environment: environment)
        defer { c.close() }
        await c.bootstrapTask?.value
        c.window?.setContentSize(NSSize(width: 1400, height: 900))
        c.window?.contentView?.layoutSubtreeIfNeeded()
        try await body(c, file, ops)
    }

    func testAFileIsResolvedFromItsBar() async throws {
        try await merging { c, file, ops in
            c.openFile(file)
            let section = c.editorArea(forPane: 0).conflicts, doc = try XCTUnwrap(c.current.activeDocument)
            try await wait("the bar shows by itself") { !section.isHidden }
            XCTAssertEqual(section.bar.message, "Conflict 1 of 2")
            XCTAssertEqual([section.bar.ours.title, section.bar.theirs.title], ["Take Yours", "Take Theirs"])
            XCTAssertTrue(section.bar.resolved.isHidden)
            XCTAssertNotNil(section.compared)
            XCTAssertFalse(doc.editor.lineTints.isEmpty)
            c.window?.contentView?.layoutSubtreeIfNeeded()
            if ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil, let view = c.window?.contentView {
                c.showTool(.git)
                try await Task.sleep(for: .seconds(1.5))
                for dark in [true, false] { ViewSnapshot.write(view, size: NSSize(width: 1400, height: 900), dark: dark, name: "conflicts-\(dark ? "dark" : "light")") }
            }

            section.bar.onStep?(true)
            XCTAssertEqual(section.bar.message, "Conflict 2 of 2")
            section.bar.onTake?(.theirs)
            XCTAssertEqual(section.bar.message, "Conflict 1 of 1")
            try await Task.sleep(for: .milliseconds(50))   // another click is another step to undo
            section.bar.onTake?(.ours)
            let result = Self.mine.replacingOccurrences(of: "* self::VAT", with: "* config('shop.tax')")
            XCTAssertEqual(doc.text, result)
            XCTAssertEqual(section.bar.message, "No conflicts left in this file.")
            XCTAssertFalse(section.bar.resolved.isHidden)
            XCTAssertNil(section.compared)
            XCTAssertEqual(doc.editor.lineTints, [])

            doc.editor.textView.undoManager?.undo()
            c.updateConflictBars()
            XCTAssertEqual(section.bar.message, "Conflict 1 of 1", "a choice is undone like any edit")
            doc.editor.textView.undoManager?.redo()

            await c.markResolved(doc)
            XCTAssertTrue(section.isHidden)
            let status = try await ops.status()
            XCTAssertFalse(status.contains(where: \.isConflicted))
            XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), result)
        }
    }

    /// The two versions take their room from the editor: the first conflict is still in sight in what is left.
    func testTheFirstConflictIsInSightUnderBothVersions() async throws {
        try await merging(before: String(repeating: "// a line\n", count: 20)) { c, file, _ in
            c.window?.setContentSize(NSSize(width: 1280, height: 640))
            c.window?.contentView?.layoutSubtreeIfNeeded()
            try await wait("the window looked at the repository") { c.current.gitStatus != nil }
            c.openFile(file)   // open since before the merge, at its full height
            c.current.gitStatus?.files["Cart.php"] = nil
            c.updateConflictBars()
            c.window?.contentView?.layoutSubtreeIfNeeded()
            c.openConflicts(file)
            c.window?.contentView?.layoutSubtreeIfNeeded()
            let tv = try XCTUnwrap(c.current.activeDocument).editor.textView
            let at = (tv.string as NSString).range(of: "<<<<<<<")
            let glyphs = tv.layoutManager!.glyphRange(forCharacterRange: at, actualCharacterRange: nil)
            let line = tv.layoutManager!.boundingRect(forGlyphRange: glyphs, in: tv.textContainer!).offsetBy(dx: 0, dy: tv.textContainerOrigin.y)
            XCTAssertTrue(tv.visibleRect.minY <= line.minY && tv.visibleRect.maxY >= line.maxY, "\(line) in \(tv.visibleRect)")
        }
    }

    func testBothVersionsCanBePutAway() async throws {
        let mode = FileDiffView.preferredMode
        FileDiffView.preferredMode = .unified   // two versions are next to each other whatever the reader's diffs use
        defer { FileDiffView.preferredMode = mode }
        try await merging { c, file, _ in
            try await wait("the window looked at the repository") { c.current.gitStatus != nil }
            c.current.gitStatus?.files["Cart.php"] = nil
            c.openConflicts(file)
            let section = c.editorArea(forPane: 0).conflicts
            XCTAssertFalse(section.isHidden, "without waiting for the window's own look at the repository")
            section.bar.onCompare?()
            XCTAssertNil(section.compared)
            XCTAssertFalse(MergeConflictSection.showsBoth)
            section.bar.onCompare?()
            let compared = try XCTUnwrap(section.compared)
            XCTAssertEqual(compared.titlesForTesting, ["Yours", "Theirs"])
            section.bar.onTake?(.both)
            XCTAssertEqual(section.bar.message, "Conflict 1 of 1")
            XCTAssertTrue(c.current.activeDocument!.text.contains("$item->units;\n        $sum += $item->net();\n"))
        }
    }

    func testPicturesOfTheBoxesAndTheHistory() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] != nil, "writes pictures for review and checks nothing")
        try await merging { c, file, ops in
            try await ops.abortOperation(.merge)
            try Self.theirs.replacingOccurrences(of: "<?php\n", with: "<?php\n\nnamespace Shop;\nuse Shop\\Tax;\n").write(toFile: file, atomically: true, encoding: .utf8)
            c.showTool(.git)
            c.gitPanel?.showCommitTab()
            func outline(_ v: NSView) -> NSOutlineView? { (v as? CommitOutlineView) ?? v.subviews.lazy.compactMap(outline).first }
            let list = try XCTUnwrap(c.gitPanel.flatMap(outline))
            try await wait("listed") { list.numberOfRows > 1 }
            list.selectRowIndexes([list.numberOfRows - 1], byExtendingSelection: false)
            try await wait("boxes") { c.gitDiffPreview?.diffForTesting.inclusion != nil }
            let diff = try XCTUnwrap(c.gitDiffPreview?.diffForTesting), view = try XCTUnwrap(c.window?.contentView)
            let rows = (0..<40).filter { diff.box(atRow: $0)?.stays == true }
            diff.toggleBox(atRow: rows[0], lineOnly: true)
            diff.toggleBox(atRow: rows[1])
            try await Task.sleep(for: .seconds(1.5))
            let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ViewSnapshot.write(view, size: NSSize(width: 1400, height: 900), dark: dark, name: "boxes")
            c.showHistory(ofFile: file)
            try await Task.sleep(for: .seconds(1.5))
            ViewSnapshot.write(view, size: NSSize(width: 1400, height: 900), dark: dark, name: "history")
        }
    }

    func testTheHistoryOfTheOpenFileShowsInTheLog() async throws {
        try await merging { c, file, _ in
            c.openFile(file)
            c.showFileHistory(nil)
            XCTAssertEqual(c.gitPanel?.logPanelForTests.historyPath, file)
        }
    }
}
