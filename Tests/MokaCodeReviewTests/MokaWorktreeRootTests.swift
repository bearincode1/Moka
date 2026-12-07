import XCTest
@testable import MokaCodeReview

final class MokaWorktreeRootTests: XCTestCase {
    func testDefaultRoot() {
        XCTAssertTrue(ReviewEngine.defaultWorktreeRoot.path.hasSuffix("Caches/Moka/review-worktrees"), ReviewEngine.defaultWorktreeRoot.path)
    }
}
