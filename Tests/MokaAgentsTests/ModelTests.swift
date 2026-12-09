import XCTest
@testable import MokaAgents
import MokaCore

final class ModelTests: XCTestCase {
    func tmp() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: u) }
        return u
    }
    func rec(_ t: String) -> AgentSessionRecord {
        AgentSessionRecord(title: t, profileID: "claude", worktreePath: "/tmp/w", branch: "agent/x", baseBranch: "main")
    }

    func testSlug() {
        XCTAssertEqual(BranchNaming.slug("Fix DAC7 Report Exposure!"), "fix-dac7-report-exposure")
        let s = BranchNaming.slug(String(repeating: "abcd efgh ", count: 6))
        XCTAssertLessThanOrEqual(s.count, 40)
        XCTAssertFalse(s.hasSuffix("-"))
    }
    func testBranchCollision() {
        XCTAssertEqual(BranchNaming.branch(for: "x", existing: []), "agent/x")
        XCTAssertEqual(BranchNaming.branch(for: "x", existing: ["agent/x"]), "agent/x-2")
        XCTAssertEqual(BranchNaming.branch(for: "x", existing: ["agent/x", "agent/x-2"]), "agent/x-3")
    }
    func testStoreRoundTrip() {
        let dir = tmp()
        var a = rec("a"); a.finish = .mrOpened("http://x"); a.diffStat = DiffStat(added: 1, removed: 2, files: 3)
        let b = rec("b")
        SessionStore(directory: dir).save([a, b])
        XCTAssertEqual(SessionStore(directory: dir).load(), [a, b])
    }
    func testTranscriptAppendAndDelete() {
        let dir = tmp()
        let store = SessionStore(directory: dir)
        let id = UUID()
        store.appendTranscript(Data("one".utf8), session: id)
        store.appendTranscript(Data("two".utf8), session: id)
        XCTAssertEqual(store.transcript(session: id).map { String(decoding: $0, as: UTF8.self) }, ["one", "two"])
        store.delete(session: id)
        XCTAssertTrue(store.transcript(session: id).isEmpty)
    }
    func testSettingsDecodeOldJSON() throws {
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"fontSize": 14}"#.utf8))
        XCTAssertEqual(s.fontSize, 14)
        XCTAssertEqual(s.defaultAgentProfileID, "claude")
        XCTAssertEqual(s.maxConcurrentAgents, 6)
        XCTAssertFalse(s.resumeAgentsOnOpen)
        XCTAssertTrue(s.agentNotifications)
        XCTAssertEqual(s.defaultFinishAction, "mr")
        XCTAssertTrue(s.isEnabled(.agents))
    }
    /// A profile saved when profiles named their runner still loads; the key is ignored.
    func testAgentProfileJSONWithARunnerStillDecodes() throws {
        let profile = try JSONDecoder().decode(AgentProfile.self, from: Data(#"{"id":"custom","name":"Custom","icon":"star","command":"agent","args":[],"env":{},"installHint":"","runner":"acp"}"#.utf8))
        XCTAssertEqual(profile, AgentProfile(id: "custom", name: "Custom", icon: "star", command: "agent"))
    }
    func testBuiltInProfiles() {
        let p = Dictionary(uniqueKeysWithValues: AgentProfile.builtIns.map { ($0.id, $0) })
        XCTAssertEqual(AgentProfile.builtIns.map(\.id), ["claude", "codex", "copilot", "gemini", "opencode"])
        XCTAssertEqual(p["claude"]?.command, "npx"); XCTAssertEqual(p["claude"]?.args, ["-y", "@agentclientprotocol/claude-agent-acp"])
        XCTAssertEqual(p["codex"]?.args, ["-y", "@agentclientprotocol/codex-acp"])
        XCTAssertEqual(p["copilot"]?.command, "copilot"); XCTAssertEqual(p["copilot"]?.args, ["--acp"])
        XCTAssertEqual(p["gemini"]?.command, "gemini"); XCTAssertEqual(p["gemini"]?.args, ["--experimental-acp"])
        XCTAssertEqual(p["opencode"]?.command, "opencode"); XCTAssertEqual(p["opencode"]?.args, ["acp"])
        XCTAssertTrue(p["claude"]!.installHint.contains("npm i -g @agentclientprotocol/claude-agent-acp"))
    }
    func testStatusFlags() {
        XCTAssertTrue(SessionStatus.needsApproval.needsUser)
        XCTAssertTrue(SessionStatus.working.isActive)
        XCTAssertFalse(SessionStatus.done.isActive)
    }

    func testCorruptStoreIsBackedUpNotWiped() throws {
        let dir = tmp()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let garbage = Data("not json {{".utf8)
        try garbage.write(to: dir.appendingPathComponent("sessions.json"))
        let store = SessionStore(directory: dir)
        XCTAssertEqual(store.load(), [])
        func baks() -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("sessions.json.bak-") }
        }
        XCTAssertEqual(baks().count, 1)
        XCTAssertEqual(try Data(contentsOf: baks()[0]), garbage)
        store.save([rec("a")])
        XCTAssertEqual(baks().count, 1)
        XCTAssertEqual(try Data(contentsOf: baks()[0]), garbage)
        XCTAssertEqual(store.load().count, 1)
    }
    func testSubSecondDatesRoundTrip() {
        let dir = tmp()
        var r = rec("a")
        r.createdAt = Date(); r.lastActivity = Date().addingTimeInterval(0.123456789)
        SessionStore(directory: dir).save([r])
        XCTAssertEqual(SessionStore(directory: dir).load(), [r])
    }
}
