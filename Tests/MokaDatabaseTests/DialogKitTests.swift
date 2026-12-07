import XCTest
import AppKit
@testable import MokaCore
@testable import MokaDatabase

/// The database dialogs use the shared kit: the Roast button row, the kit's search box and the sheet title face.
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
            XCTAssertEqual(sheet.headingFontForTesting.familyName, "Fraunces")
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
            XCTAssertTrue(DataSourceChooserView().buttons.visibleButtons.allSatisfy { $0 is FlatButton })
        }
    }
}
