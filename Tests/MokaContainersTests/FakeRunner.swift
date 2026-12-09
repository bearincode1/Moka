import XCTest
import MokaCore
@testable import MokaContainers

/// A `CommandRunner` that answers from a table keyed by "tool arg arg…" and records every call.
final class FakeRunner: CommandRunner, @unchecked Sendable {
    enum Answer {
        case result(ShellResult)
        case error(Error)
        static func ok(_ stdout: String) -> Answer { .result(ShellResult(exitCode: 0, stdout: stdout, stderr: "")) }
        static func fail(_ stderr: String) -> Answer { .result(ShellResult(exitCode: 1, stdout: "", stderr: stderr)) }
    }

    private let lock = NSLock()
    let tools: Set<String>
    private var results: [String: Answer]
    private var delays: [String: TimeInterval]
    private var _calls: [String] = []

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return _calls }

    init(tools: Set<String>, results: [String: Answer] = [:], delays: [String: TimeInterval] = [:]) {
        self.tools = tools; self.results = results; self.delays = delays
    }

    func set(_ key: String, _ answer: Answer) { lock.lock(); results[key] = answer; lock.unlock() }

    func resolve(_ tool: String) async -> String? { tools.contains(tool) ? "/fake/bin/\(tool)" : nil }

    func run(_ executable: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult {
        let key = ([(executable as NSString).lastPathComponent] + args).joined(separator: " ")
        let (answer, delay) = lock.withLock { () -> (Answer?, TimeInterval?) in
            _calls.append(key)
            return (results[key], delays[key])
        }
        if let delay { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        switch answer {
        case .result(let r)?: return r
        case .error(let e)?: throw e
        case nil: return ShellResult(exitCode: 1, stdout: "", stderr: "FakeRunner: no answer for \(key)\n")
        }
    }
}

func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath,
                                  line: UInt = #line, _ handler: (Error) -> Void = { _ in }) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}
