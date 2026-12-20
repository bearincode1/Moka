import XCTest
import AppKit
@testable import MokaCore
@testable import MokaDatabase

/// The database dialogs use the shared kit: the Folio button row, the kit's search box and the Fraunces sheet title.
@MainActor final class DialogKitTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    func testSchemaFilterSheet() {
        RoastTestTheme.with(dark: true, roast: true) {
            let sheet = SchemaFilterSheet(connectionName: "shop", schemas: ["a", "b"], selected: nil)
            XCTAssertTrue(sheet.buttons.visibleButtons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(sheet.buttons.visibleButtons.map(\.title), ["Cancel", "OK"])
            XCTAssertTrue(all(NSSearchField.self, in: sheet.rootForTesting).isEmpty)
            XCTAssertEqual(all(FieldTextBox.self, in: sheet.rootForTesting).count, 1)
            XCTAssertEqual(sheet.headingFontForTesting.familyName, "Inter Variable", "Folio sheet titles")
        }
    }

    func testDataSourceChooser() {
        RoastTestTheme.with(dark: true, roast: true) {
            let view = DataSourceChooserView()
            XCTAssertTrue(view.buttons.visibleButtons.allSatisfy { $0 is RoastButton })
            XCTAssertEqual(view.buttons.visibleButtons.map(\.title), ["Cancel", "Select"])
            XCTAssertEqual(all(FieldTextBox.self, in: view).count, 1)
            view.setQuery("zzzz-no-such-db")
            XCTAssertFalse(view.buttons.confirm.isEnabled)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertTrue(DataSourceChooserView().buttons.visibleButtons.allSatisfy { $0 is RoastButton }, "one look in every theme")
        }
    }

    /// The connection editor's body is the form kit too: boxed fields with labels above, a kit pop-up for the colour.
    func testConnectionEditorUsesTheKit() {
        RoastTestTheme.with(dark: true, roast: true) {
            let config = ConnectionConfig(id: UUID(), name: "local", kind: .mysql, host: "127.0.0.1", port: 3306, user: "root",
                                          database: "shop", useTLS: false, tlsVerify: true, ssh: nil, readOnly: false, color: nil)
            let editor = ConnectionEditorController(model: ConnectionEditorModel(config: config, password: "secret"), onSave: {}, onCancel: {})
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = editor.view
            for _ in 0..<5 { editor.view.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            let boxes = all(FieldTextBox.self, in: editor.view)
            XCTAssertEqual(boxes.count, 6, "name, host, port, user, password, database")
            XCTAssertEqual(boxes.filter { $0.field is NSSecureTextField }.count, 1)
            XCTAssertEqual(boxes.first { $0.field.accessibilityLabel() == "Host" }?.field.stringValue, "127.0.0.1")
            XCTAssertEqual(all(FieldPopUpButton.self, in: editor.view).count, 2, "authentication and colour")
            window.close()
        }
    }
}
