import XCTest
import IDEmCore
@testable import IDEmReview

final class RepositoryAccessTests: XCTestCase {
    func testUnresolvableRepositoryNamesTheSignedInAccount() async {
        let runner = FakeRunner()
        runner.on(["pr", "list"], stdout: "", code: 1,
                   stderr: "GraphQL: Could not resolve to a Repository with the name 'bearincode1/IDEm'. (repository)")
        runner.on(["api", "user", "-q", ".login"], stdout: "dani\n")
        do {
            _ = try await GitHubBackend(worktree: "/repo", runner: runner).list(state: .open)
            XCTFail("expected a failure")
        } catch let error as ReviewError {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("Could not resolve to a Repository"), text)
            XCTAssertTrue(text.contains("signed in as dani"), text)
            XCTAssertTrue(text.contains("gh auth switch"), text)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testNotFoundAlsoGetsTheHint() async {
        let runner = FakeRunner()
        runner.on(["mr", "list"], stdout: "", code: 1, stderr: "404 Not Found")
        do {
            _ = try await GitLabBackend(worktree: "/repo", runner: runner).list(state: .open)
            XCTFail("expected a failure")
        } catch let error as ReviewError {
            XCTAssertTrue(error.localizedDescription.contains("glab auth status"), error.localizedDescription)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testUnrelatedFailuresArePassedThroughUnchanged() async {
        let runner = FakeRunner()
        runner.on(["pr", "list"], stdout: "", code: 1, stderr: "something else went wrong")
        do {
            _ = try await GitHubBackend(worktree: "/repo", runner: runner).list(state: .open)
            XCTFail("expected a failure")
        } catch let error as ReviewError {
            XCTAssertEqual(error, .failed("something else went wrong"))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testDetection() {
        XCTAssertTrue(CLIExec.looksUnresolvable("GraphQL: Could not resolve to a Repository with the name 'a/b'."))
        XCTAssertTrue(CLIExec.looksUnresolvable("HTTP 404: Not Found"))
        XCTAssertFalse(CLIExec.looksUnresolvable("no pull requests match your search"))
    }
}
