import XCTest
@testable import MokaReview

/// Which side of the diff a line comment is put on.
final class LineCommentTests: XCTestCase {
    func testGitHubNamesTheSide() {
        let added = GitHubBackend.lineCommentArguments(3, sha: "abc", path: "a.php", line: 12, body: "b")
        XCTAssertTrue(added.contains("line=12"))
        XCTAssertTrue(added.contains("side=RIGHT"))
        let removed = GitHubBackend.lineCommentArguments(3, sha: "abc", path: "a.php", line: 9, removed: true, body: "b")
        XCTAssertTrue(removed.contains("line=9"))
        XCTAssertTrue(removed.contains("side=LEFT"))
        XCTAssertFalse(removed.contains("side=RIGHT"))
    }

    func testGitLabCountsRemovedLinesInTheOldFile() {
        func arguments(_ removed: Bool) -> [String] {
            GitLabBackend.lineCommentArguments(3, base: "b", start: "s", head: "h", path: "a.php", line: 9, removed: removed, body: "b")
        }
        XCTAssertTrue(arguments(false).contains("position[new_line]=9"))
        XCTAssertTrue(arguments(true).contains("position[old_line]=9"))
        XCTAssertFalse(arguments(true).contains("position[new_line]=9"))
    }
}
