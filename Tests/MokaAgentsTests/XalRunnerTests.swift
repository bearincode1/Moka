import XCTest
@testable import MokaAgents

final class XalRunnerTests: XCTestCase {
    private func runner(_ scenario: String) throws -> XalRunner {
        let script = try XCTUnwrap(Bundle.module.path(forResource: "fake_xal", ofType: "py", inDirectory: "Fixtures"))
        return XalRunner(command: "/usr/bin/env", arguments: ["python3", script, scenario], cwd: NSTemporaryDirectory())
    }

    func testStreamsJSONLinesAndReturnsExitStatus() async throws {
        let runner = try runner("success")
        let lines = LineBox()
        let status = try await runner.run { lines.append($0) }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(lines.values.count, 3)
        XCTAssertTrue(lines.values.contains { $0.contains("hello from Xal") })
    }

    func testCancellationTerminatesProcess() async throws {
        let runner = try runner("slow")
        let task = Task { try await runner.run { _ in } }
        let end = Date().addingTimeInterval(5)
        while !runner.isRunning && Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(runner.isRunning)
        runner.cancel()
        let status = try await task.value
        XCTAssertNotEqual(status, 0)
    }
}

private final class LineBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}
