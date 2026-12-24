import XCTest
import MokaCore
@testable import MokaAgents

/// Moka's own tools reach the agent when a session is opened, and when it is opened again.
@MainActor final class SessionToolsTests: SessionGitTestCase {
    private var script: String { tempRoot + "/script.json" }

    private func toolManager() throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)), settings: AppSettings(), projectSettings: ProjectSettings(),
                               profiles: [AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "script", script])])
        m.mcpServers = { [["name": "moka " + $0.title, "command": "/bin/cat", "args": [String](), "env": [[String: String]]()]] }
        managers.append(m)
        return m
    }
    private var given: [String] { ((try? String(contentsOfFile: script + ".mcp", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    func testASessionGetsThemEachTimeItConnects() async throws {
        try Data(#"[{"say": "hi"}]"#.utf8).write(to: URL(fileURLWithPath: script))
        let m = try toolManager()
        let id = try await m.start(title: "T", prompt: "go", attachments: [], profileID: "fake", isolate: false, origin: .agents)
        try await waitFor("the turn", timeout: 30) { (m.turnsEnded[id] ?? 0) >= 1 }
        XCTAssertEqual(given, [#"["moka T"]"#])
        m.stop(id)
        try await toolManager().resume(id)
        XCTAssertEqual(given.count, 2); XCTAssertEqual(Set(given).count, 1)
    }
}
