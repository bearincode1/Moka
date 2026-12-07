import XCTest
@testable import MokaDebug

/// Real Xdebug 3 session against PHP running in Docker (image `idem-php-xdebug`).
/// Enabled with MOKA_LIVE_XDEBUG=1 (needs Docker; see scripts/xdebug-docker/Dockerfile).
@MainActor
final class LiveXdebugTests: XCTestCase {
    func waitFor(_ timeout: TimeInterval, _ cond: @escaping () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if cond() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
        return cond()
    }

    func testRealXdebugSession() async throws {
        guard ProcessInfo.processInfo.environment["MOKA_LIVE_XDEBUG"] == "1" else { throw XCTSkip("set MOKA_LIVE_XDEBUG=1") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moka-xdebug-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = """
        <?php
        function total(array $items): int {
            $sum = 0;
            foreach ($items as $i) {
                $sum += $i;
            }
            return $sum;
        }
        $order = ['id' => 42, 'customer' => 'Ada'];
        $result = total([1, 2, 3]);
        echo "result=$result\\n";
        """
        try script.write(to: dir.appendingPathComponent("app.php"), atomically: true, encoding: .utf8)
        let local = dir.resolvingSymlinksInPath().path
        let session = DebugSession(port: 9003, mappings: [PathMapping(serverPath: "/app", localPath: local)])
        var states: [DebugState] = []
        var output = ""
        session.onStateChange = { states.append($0) }
        session.onOutput = { output += $0 }
        try session.startListening()
        defer { session.stopListening() }
        // Breakpoint on `$sum = 0;` (zero-based line 2) inside total().
        session.setBreakpoints([Breakpoint(path: local + "/app.php", line: 2)])

        let docker = Process()
        docker.executableURL = URL(fileURLWithPath: "/usr/local/bin/docker")
        docker.arguments = ["run", "--rm", "-v", "\(local):/app", "--add-host=host.docker.internal:host-gateway", "moka-php-xdebug",
                            "php", "-dxdebug.mode=debug", "-dxdebug.start_with_request=yes",
                            "-dxdebug.client_host=host.docker.internal", "-dxdebug.client_port=9003", "/app/app.php"]
        let out = Pipe(); docker.standardOutput = out; docker.standardError = out
        try docker.run()

        let paused = await waitFor(30) { if case .paused = session.state { return true }; return false }
        XCTAssertTrue(paused, "never paused; states=\(states)")
        guard paused else { docker.terminate(); return }
        if case .paused(let path, let line) = session.state {
            XCTAssertEqual(path, local + "/app.php")
            XCTAssertEqual(line, 2)
        }
        let frames = try await session.stack()
        XCTAssertEqual(frames.first?.function, "total")
        XCTAssertEqual(frames.count, 2)
        let vars = try await session.variables(frame: 0, context: 0)
        let items = vars.first { $0.name == "$items" }
        XCTAssertEqual(items?.numChildren, 3)
        let children = try await session.children(of: items!, frame: 0)
        XCTAssertEqual(children.map(\.value), ["1", "2", "3"])
        let outer = try await session.variables(frame: 1, context: 0)
        XCTAssertNotNil(outer.first { $0.name == "$order" })

        session.stepOver()
        let stepped = await waitFor(10) { if case .paused(_, 3) = session.state { return true }; return false }
        XCTAssertTrue(stepped, "step over did not reach line 4: \(session.state)")
        let ev = try await session.evaluate("$sum + 100", frame: 0)
        XCTAssertEqual(ev.value, "100")

        session.setBreakpoints([])
        session.resume()
        let ended = await waitFor(15) { session.state == .stopped || !docker.isRunning }
        XCTAssertTrue(ended)
        docker.waitUntilExit()
        let printed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) + output
        XCTAssertTrue(printed.contains("result=6"), printed)
    }
}
