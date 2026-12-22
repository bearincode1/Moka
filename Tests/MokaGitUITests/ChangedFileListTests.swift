import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaGitUI

/// The one list of changed files, beside every diff that has several.
@MainActor final class ChangedFileListTests: XCTestCase {
    override func setUp() async throws {
        _ = NSApplication.shared
        for key in ["Moka.reviewFilesWidth", "Moka.reviewNotesHeight"] { UserDefaults.standard.removeObject(forKey: key) }
    }
    override func tearDown() async throws { try await setUp() }

    private func list() -> ChangedFileList {
        let list = ChangedFileList(frame: NSRect(x: 0, y: 0, width: 280, height: 300))
        list.show([
            ChangedFileGroup(title: "Last Turn", files: [
                ChangedFileItem(path: "src/a.php", change: .modified, stats: .init(added: 3, removed: 1)),
                ChangedFileItem(path: "src/new.php", oldPath: "src/old.php", change: .renamed)]),
            ChangedFileGroup(title: "Earlier", files: [ChangedFileItem(path: "gone.txt", change: .deleted, warning: "Careful")]),
            ChangedFileGroup(title: "Nothing", files: []),
        ])
        return list
    }

    func testARowSaysWhatHappenedToTheFile() {
        let list = list()
        XCTAssertEqual(list.textForTesting, ["Last Turn 2", "M a.php  src +3 −1", "R new.php  src", "Earlier 1", "D gone.txt"])
        XCTAssertEqual(list.files.map(\.tip), ["Modified: src/a.php", "Renamed: src/new.php\nFrom src/old.php", "Deleted: gone.txt\n⚠︎ Careful"])
        XCTAssertEqual([ChangedFile.Kind.added, .copied, .modified, .typeChanged, .deleted, .renamed].map { ChangedFileItem.Change($0).rawValue },
                       ["A", "A", "M", "M", "D", "R"])
        XCTAssertEqual(GitStyle.statusCode(.renamed), "R", "the Log's list says the same")
    }

    func testOnlyTheUsersChoiceIsReported() {
        let list = list()
        var chosen: [Int] = []
        list.onSelect = { chosen.append($0) }
        list.select(1)
        XCTAssertEqual(list.selectedIndex, 1)
        XCTAssertEqual(chosen, [])
        list.chooseForTesting(2)
        XCTAssertEqual(chosen, [2], "counted over all groups, headings left out")
        XCTAssertEqual(list.selectedIndex, 2)
    }

    func testTheSelectionFollowsItsFile() {
        let list = list()
        var chosen: [Int] = []
        list.onSelect = { chosen.append($0) }
        list.select(2)
        list.show([ChangedFileGroup(files: [ChangedFileItem(path: "gone.txt", change: .deleted), ChangedFileItem(path: "z", change: .added)])])
        XCTAssertEqual(list.selectedIndex, 0)
        list.show([ChangedFileGroup(files: [ChangedFileItem(path: "z", change: .added)])])
        XCTAssertNil(list.selectedIndex)
        XCTAssertEqual(chosen, [])
    }

    func testADraggedDividerIsRememberedForTheNextReview() {
        func panes() -> PaneSplitView {
            let split = ReviewPanes.notes(NSView(), NSView())
            split.frame = NSRect(x: 0, y: 0, width: 600, height: 601)
            split.layoutSubtreeIfNeeded()
            return split
        }
        let split = panes()
        XCTAssertEqual(split.firstLength, 360)
        split.moveDivider(toFirstLength: 450)
        split.onUserMove?(split.position)
        XCTAssertEqual(panes().firstLength, 450)
        XCTAssertEqual(ReviewPanes.files(NSView(), NSView()).position, .first(260), "each divider has its own place")
    }
}

/// Every viewer says why it shows no diff, and in the same words.
@MainActor final class UncomparedFileTests: XCTestCase {
    private func viewer(_ left: String, _ right: String) -> FileDiffView {
        FileDiffView(title: "a.bin", leftTitle: "l", left: left, rightTitle: "r", right: right, language: .plain, settings: AppSettings())
    }

    func testABinaryOrHugeFileIsNotShownAsText() {
        XCTAssertEqual(viewer("a\n", "\0\u{1}").messageForTesting, UncomparedFile.binary.message)
        XCTAssertEqual(viewer("", String(repeating: "x", count: UncomparedFile.largest + 1)).messageForTesting, UncomparedFile.tooLarge.message)
        XCTAssertNil(viewer("a\n", "").messageForTesting)
        XCTAssertEqual(UncomparedFile.reason(old: nil, new: "a"), .unreadable)
    }

    func testAFileThatCannotBeComparedCanStillBeOpened() throws {
        let v = viewer("a\n", "\0")
        var opened: [Int] = []
        v.onOpenInEditor = { opened.append($0) }
        let header = try XCTUnwrap(v.header)
        XCTAssertTrue(header.open.isEnabled)
        header.open.performClick(nil)
        XCTAssertEqual(opened, [1])
        v.show(title: "a.bin", leftTitle: "l", left: "\0", rightTitle: "r", right: "", language: .plain)
        XCTAssertFalse(header.open.isEnabled, "it was deleted")
    }

    func testEveryViewerFollowsTheEditorsFont() {
        let before = FileDiffView.editorSettings
        defer { FileDiffView.editorSettings = before }
        let v = viewer("a\n", "b\n")
        v.mode = .sideBySide
        var settings = AppSettings()
        settings.fontSize = 21
        FileDiffView.editorSettings = settings
        XCTAssertEqual(v.settings.fontSize, 21)
        let line = (v.rightView.string as NSString).range(of: "b").location
        XCTAssertEqual((v.rightView.textStorage?.attribute(.font, at: line, effectiveRange: nil) as? NSFont)?.pointSize, 21)
    }
}
