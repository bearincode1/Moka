import XCTest
import Darwin
@testable import MokaDebug

/// Minimal Xdebug stand-in speaking DBGp over a blocking BSD socket on a background thread.
final class FakeXdebug: @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [String] = []
    var commands: [String] { lock.lock(); defer { lock.unlock() }; return _commands }
    private var fd: Int32 = -1
    private let port: Int
    private var runCount = 0
    init(port: Int) { self.port = port }

    func start() {
        Thread.detachNewThread { [self] in self.run() }
    }

    private func send(_ xml: String) {
        let full = "<?xml version=\"1.0\" encoding=\"iso-8859-1\"?>\n" + xml
        var d = Data("\(full.utf8.count)".utf8); d.append(0); d.append(Data(full.utf8)); d.append(0)
        d.withUnsafeBytes { _ = write(fd, $0.baseAddress, d.count) }
    }

    private func readCommand() -> String? {
        var bytes: [UInt8] = []
        var b: UInt8 = 0
        while true {
            let n = read(fd, &b, 1)
            if n <= 0 { return nil }
            if b == 0 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(b)
        }
    }

    private let ns = "xmlns=\"urn:debugger_protocol_v1\" xmlns:xdebug=\"https://xdebug.org/dbgp/xdebug\""

    private func run() {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET); addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var connected = false
        for _ in 0..<100 {
            if fd >= 0 { close(fd) }
            fd = socket(AF_INET, SOCK_STREAM, 0)
            let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if r == 0 { connected = true; break }
            usleep(50_000)
        }
        guard connected else { return }
        send("<init \(ns) fileuri=\"file:///var/www/html/public/index.php\" language=\"PHP\" idekey=\"MOKA\"/>")
        while let line = readCommand() {
            lock.lock(); _commands.append(line); lock.unlock()
            let parts = line.components(separatedBy: " -- ")
            let toks = parts[0].split(separator: " ").map(String.init)
            let cmd = toks[0]
            let tx = toks.firstIndex(of: "-i").map { toks[$0 + 1] } ?? "0"
            let head = "<response \(ns) command=\"\(cmd)\" transaction_id=\"\(tx)\""
            switch cmd {
            case "stdout", "stderr", "feature_set": send("\(head) success=\"1\"/>")
            case "breakpoint_set": send("\(head) id=\"\(1000 + (Int(tx) ?? 0))\" state=\"enabled\"/>")
            case "breakpoint_remove", "breakpoint_update": send("\(head)/>")
            case "run", "step_over", "step_into", "step_out":
                runCount += 1
                if runCount >= 3 {
                    send("\(head) status=\"stopping\" reason=\"ok\"/>")
                } else {
                    if runCount == 1 { send("<stream \(ns) type=\"stdout\" encoding=\"base64\"><![CDATA[aGkK]]></stream>") }
                    let ln = 10 + runCount
                    send("\(head) status=\"break\" reason=\"ok\"><xdebug:message filename=\"file:///var/www/html/public/index.php\" lineno=\"\(ln)\"/></response>")
                }
            case "stack_get":
                send("\(head)><stack where=\"App\\Http\\Controller-&gt;index\" level=\"0\" type=\"file\" filename=\"file:///var/www/html/src/Controller.php\" lineno=\"\(10 + runCount)\"/><stack where=\"{main}\" level=\"1\" type=\"file\" filename=\"file:///var/www/html/public/index.php\" lineno=\"3\"/></response>")
            case "context_get":
                send("\(head) context=\"0\"><property name=\"$name\" fullname=\"$name\" type=\"string\" size=\"3\" encoding=\"base64\"><![CDATA[Ym9i]]></property><property name=\"$list\" fullname=\"$list\" type=\"array\" children=\"1\" numchildren=\"2\" page=\"0\" pagesize=\"100\"><property name=\"0\" fullname=\"$list[0]\" type=\"int\"><![CDATA[1]]></property></property></response>")
            case "property_get":
                send("\(head)><property name=\"$list\" fullname=\"$list\" type=\"array\" children=\"1\" numchildren=\"2\" page=\"0\" pagesize=\"100\"><property name=\"0\" fullname=\"$list[0]\" type=\"int\"><![CDATA[1]]></property><property name=\"1\" fullname=\"$list[1]\" type=\"int\"><![CDATA[2]]></property></property></response>")
            case "eval":
                if parts.count > 1, decodeBase64(parts[1]) == "boom()" {
                    send("\(head)><error code=\"206\"><message><![CDATA[error evaluating code]]></message></error></response>")
                } else {
                    send("\(head)><property type=\"int\"><![CDATA[2]]></property></response>")
                }
            case "property_set": send("\(head) success=\"1\"/>")
            case "stop", "detach": close(fd); return
            default: send("\(head)><error code=\"4\"><message>unimplemented</message></error></response>")
            }
        }
        close(fd)
    }
}

@MainActor
final class SessionTests: XCTestCase {
    private func freePort() -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0); defer { close(s) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = inet_addr("127.0.0.1"); a.sin_port = 0
        _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    private func wait(_ what: String, timeout: TimeInterval = 8, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(cond(), "timed out waiting for \(what)")
    }

    func testFullSession() async throws {
        let port = freePort()
        let session = DebugSession(port: port, mappings: [PathMapping(serverPath: "/var/www/html", localPath: "/Users/me/app")])
        var states: [DebugState] = []
        var output = ""
        session.onStateChange = { states.append($0) }
        session.onOutput = { output += $0 }
        let bp = Breakpoint(path: "/Users/me/app/src/My Controller.php", line: 11)
        let cond = Breakpoint(path: "/Users/me/app/src/B.php", line: 4, condition: "$x > 1")
        session.setBreakpoints([bp, cond])
        try session.startListening()
        XCTAssertEqual(session.state, .listening)

        let fake = FakeXdebug(port: port)
        fake.start()

        await wait("first break") { if case .paused = session.state { return true }; return false }
        XCTAssertEqual(session.state, .paused(path: "/Users/me/app/src/Controller.php", line: 10))
        XCTAssertTrue(states.contains(.connected)); XCTAssertTrue(states.contains(.running))
        XCTAssertEqual(output, "hi\n")

        let cmds = fake.commands
        XCTAssertTrue(cmds.contains { $0.hasPrefix("feature_set") && $0.contains("-n max_children -v 100") })
        XCTAssertTrue(cmds.contains { $0.hasPrefix("stdout") && $0.contains("-c 1") })
        XCTAssertTrue(cmds.contains { $0.hasPrefix("breakpoint_set") && $0.contains("-t line -f file:///var/www/html/src/My%20Controller.php -n 12") })
        XCTAssertTrue(cmds.contains { $0.hasPrefix("breakpoint_set") && $0.contains("-t conditional -f file:///var/www/html/src/B.php -n 5") && $0.hasSuffix("-- " + Data("$x > 1".utf8).base64EncodedString()) })
        XCTAssertTrue(cmds.contains { $0.hasPrefix("run") })

        let frames = try await session.stack()
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames[0].path, "/Users/me/app/src/Controller.php")
        XCTAssertEqual(frames[0].line, 10)
        XCTAssertEqual(frames[0].function, "App\\Http\\Controller->index")

        let vars = try await session.variables(frame: 0, context: 0)
        XCTAssertEqual(vars.map(\.value), ["\"bob\"", "array(2)"])
        let kids = try await session.children(of: vars[1], frame: 0)
        XCTAssertEqual(kids.map(\.value), ["1", "2"])
        let ev = try await session.evaluate("1+1", frame: 0)
        XCTAssertEqual(ev.value, "2")
        do { _ = try await session.evaluate("boom()", frame: 0); XCTFail("expected error") }
        catch DebugError.engine(let code, _) { XCTAssertEqual(code, 206) }
        try await session.setValue(vars[0], to: "\"alice\"", frame: 0)
        XCTAssertTrue(fake.commands.contains { $0.hasPrefix("property_set") && $0.hasSuffix("-- " + Data("alice".utf8).base64EncodedString()) })

        // Breakpoint diff while paused
        session.setBreakpoints([cond])
        session.stepOver()
        await wait("second break") { session.state == .paused(path: "/var/www/html/public/index.php".replacingOccurrences(of: "/var/www/html", with: "/Users/me/app"), line: 11) || { if case .paused(_, let l) = session.state { return l == 11 }; return false }() }
        XCTAssertTrue(fake.commands.contains { $0.hasPrefix("breakpoint_remove") && $0.contains("-d 10") })

        // Third step ends the script
        session.stepInto()
        await wait("stopped") { session.state == .stopped }
        XCTAssertTrue(fake.commands.contains { $0.hasPrefix("stop") })
        session.stopListening()
        XCTAssertEqual(session.state, .idle)
    }

    func testNotPausedThrows() async {
        let session = DebugSession(port: freePort())
        do { _ = try await session.stack(); XCTFail() } catch DebugError.notPaused {} catch { XCTFail("\(error)") }
    }

    // Live Xdebug coverage lives in LiveXdebugTests (PHP + Xdebug in Docker).
}
