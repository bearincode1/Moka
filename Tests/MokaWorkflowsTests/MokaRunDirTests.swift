import XCTest
@testable import MokaWorkflows

@MainActor
final class MokaRunDirTests: XCTestCase {
    func testRunDir() {
        XCTAssertEqual(WorkflowRunner.runDir("s"), ".moka/specs/s")
    }
}
