import XCTest
import AppKit
@testable import MokaDebug

@MainActor
final class PanelTests: XCTestCase {
    func testPanelBuildsAndReflectsState() {
        let session = DebugSession(port: 59003)
        let panel = DebugPanel(session: session)
        panel.frame = NSRect(x: 0, y: 0, width: 900, height: 320)
        panel.layoutSubtreeIfNeeded()
        XCTAssertFalse(panel.subviews.isEmpty)
        XCTAssertTrue(DebugPanel.helpText(port: 9003).contains("xdebug.client_port=9003"))
        XCTAssertTrue(DebugPanel.helpText(port: 9003).contains("XDEBUG_SESSION=1 php script.php"))
    }
}
