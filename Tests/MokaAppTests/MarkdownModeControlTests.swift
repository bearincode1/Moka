import XCTest
import AppKit
@testable import MokaCore
@testable import MokaEditor
@testable import MokaApp

/// The Markdown Editor | Split | Preview switcher is the quiet segmented control, with icons.
@MainActor final class MarkdownModeControlTests: XCTestCase {
    func testSwitcherIsTheQuietControl() {
        let saved = UserDefaults.standard.object(forKey: "MokaMarkdownMode")
        defer { UserDefaults.standard.set(saved, forKey: "MokaMarkdownMode") }
        let editor = CodeEditorView(language: .plain, settings: AppSettings())
        let v = MarkdownDocumentView(editor: editor, path: "/tmp/readme.md")
        let control = v.modeControlForTesting
        XCTAssertEqual(control.symbols ?? [], ["doc.plaintext", "rectangle.split.2x1", "eye"])
        XCTAssertEqual(control.selectedSegment, v.mode.rawValue)
        control.select(2)
        XCTAssertEqual(v.mode, .preview)
        XCTAssertTrue(v.editor.isHidden)
        v.mode = .editor
        XCTAssertEqual(control.selectedSegment, 0)
    }
}
