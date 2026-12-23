import XCTest
import MokaCore
@testable import MokaAgents

/// Undoing what an agent's last turn did to the files.
@MainActor
final class TurnUndoTests: SessionGitTestCase {
    private var script: String { tempRoot + "/script.json" }

    private func manager(_ steps: [[String: Any]]) throws -> SessionManager {
        try JSONSerialization.data(withJSONObject: steps).write(to: URL(fileURLWithPath: script))
        return try relaunched()
    }

    private func relaunched() throws -> SessionManager {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        let profile = AgentProfile(id: "fake", name: "Fake", icon: "x", command: "/usr/bin/env", args: ["python3", path, "script", script])
        let m = SessionManager(projectRoot: repo, store: SessionStore(directory: URL(fileURLWithPath: storeDir)),
                               settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [profile])
        m.retryDelays = []
        m.limitMargin = 0
        managers.append(m)
        return m
    }

    private var sent: [String] {
        ((try? String(contentsOfFile: script + ".log", encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8), options: .fragmentsAllowed)) as? String
        }
    }

    private func start(_ m: SessionManager, isolate: Bool = false, origin: SessionOrigin = .agents) async throws -> UUID {
        let id = try await m.start(title: "T", prompt: "do it", attachments: [], profileID: "fake", isolate: isolate, origin: origin)
        try await ended(m, id, turns: 1)
        return id
    }

    private func send(_ m: SessionManager, _ id: UUID, _ prompt: String) async throws {
        let turns = (m.turnsEnded[id] ?? 0)
        await m.send(id, prompt: prompt, attachments: [])
        try await ended(m, id, turns: turns + 1)
    }

    private func ended(_ m: SessionManager, _ id: UUID, turns: Int) async throws {
        try await waitFor("turn \(turns) to end", timeout: 30) { (m.turnsEnded[id] ?? 0) >= turns && self.rec(m, id)?.status.isActive == false }
    }

    private func text(_ path: String) -> String? { try? String(contentsOfFile: repo + "/" + path, encoding: .utf8) }
    private func notes(_ m: SessionManager, _ id: UUID) -> [String] {
        m.transcript(id).items.compactMap { if case .note(_, let t) = $0 { return t } else { return nil } }
    }

    func testUndoAndRedo() async throws {
        let m = try manager([["sh": "echo agent > README.md; mkdir new; echo x > new/a.php", "say": "done"], ["say": "ok"]])
        let was = text("README.md")
        let id = try await start(m)
        let offered = try XCTUnwrap(m.turnUndo(id))
        XCTAssertFalse(offered.undone)
        XCTAssertEqual(offered.files.map(\.path), ["README.md", "new/a.php"])
        XCTAssertEqual(rec(m, id)?.status, .doneUnreviewed)

        try await m.undoTurn(id)
        XCTAssertEqual(text("README.md"), was); XCTAssertNil(text("new/a.php"))
        XCTAssertEqual(m.turnUndo(id)?.undone, true)
        XCTAssertEqual(m.pendingFiles(id).map(\.path), [])
        XCTAssertEqual(rec(m, id)?.status, .idle, "nothing is left to review")
        XCTAssertEqual(rec(m, id)?.diffStat?.files, 0)
        XCTAssertEqual(notes(m, id), ["Turn undone. 2 files are as they were before it."])

        try await m.undoTurn(id)
        XCTAssertEqual(text("README.md"), "agent\n"); XCTAssertEqual(text("new/a.php"), "x\n")
        XCTAssertEqual(m.turnUndo(id)?.undone, false)
        XCTAssertEqual(notes(m, id).last, "Turn redone. 2 files are as they were after it.")
        XCTAssertEqual(rec(m, id)?.status, .doneUnreviewed)
    }

    func testTheAgentHearsOfItWithTheNextMessage() async throws {
        let m = try manager([["sh": "echo agent > README.md"], ["say": "ok"]])
        let id = try await start(m)
        try await m.undoTurn(id)
        try await send(m, id, "another way")
        try await send(m, id, "and now")
        XCTAssertEqual(sent.count, 3)
        XCTAssertTrue(sent[1].hasPrefix("The user undid your last turn"), sent[1]); XCTAssertTrue(sent[1].hasSuffix("another way"))
        XCTAssertEqual(sent[2], "and now")
        XCTAssertEqual(m.turnUndo(id)?.undone, true, "neither message changed a file")
    }

    func testTheAgentIsNotToldOfWhatWasRedone() async throws {
        let m = try manager([["sh": "echo agent > README.md"], ["say": "ok"]])
        let id = try await start(m)
        try await m.undoTurn(id); try await m.undoTurn(id)
        try await send(m, id, "go on")
        XCTAssertEqual(sent.last, "go on")
    }

    func testATurnThatChangesNothingLeavesTheOneBeforeToUndo() async throws {
        let m = try manager([["sh": "echo agent > README.md"], ["say": "I changed README.md"], ["sh": "echo x > b.php"]])
        let id = try await start(m)
        try await send(m, id, "what did you do?")
        XCTAssertEqual(m.turnUndo(id)?.files.map(\.path), ["README.md"])
        XCTAssertEqual(m.turnUndo(id)?.message, 1)
        try await send(m, id, "more")
        XCTAssertEqual(m.turnUndo(id)?.files.map(\.path), ["b.php"])
        XCTAssertEqual(m.turnUndo(id)?.message, 3)
        try await m.undoTurn(id)
        XCTAssertNil(text("b.php")); XCTAssertEqual(text("README.md"), "agent\n", "only the last turn")
        let folders = try FileManager.default.contentsOfDirectory(atPath: storeDir + "/\(id.uuidString)/undo").filter { !$0.hasSuffix(".json") }
        XCTAssertEqual(folders.count, 1, "the files of earlier turns are not kept")
    }

    func testFilesTheUserChangedSinceAreKeptAndNamed() async throws {
        let m = try manager([["sh": "echo agent > README.md; echo x > a.php"]])
        let id = try await start(m)
        try "mine\n".write(toFile: repo + "/a.php", atomically: true, encoding: .utf8)
        let plan = try await m.planUndo(id)
        XCTAssertEqual(plan.changedSince, ["a.php"])
        try await m.undoTurn(id)
        XCTAssertEqual(text("a.php"), "mine\n")
        XCTAssertEqual(notes(m, id), ["Turn undone. 1 file is as it was before it. a.php changed since and was kept."])
    }

    func testItSurvivesARelaunchAndSoDoesATurnCutOffByIt() async throws {
        let was = text("README.md")
        let m = try manager([["sh": "echo agent > README.md"], ["sh": "echo two > README.md; sleep 20"]])
        let id = try await start(m)
        m.shutdown()
        let again = try relaunched()
        XCTAssertEqual(again.turnUndo(id)?.files.map(\.path), ["README.md"])
        await again.send(id, prompt: "more", attachments: [])
        try await waitFor("the edit") { self.text("README.md") == "two\n" }
        XCTAssertNil(again.turnUndo(id), "not while the agent works")
        again.shutdown()

        let last = try relaunched()
        try await waitFor("the turn that was cut off") { last.turnUndo(id)?.message == 2 }
        try await last.undoTurn(id)
        XCTAssertEqual(text("README.md"), "agent\n"); XCTAssertNotEqual(text("README.md"), was)
    }

    func testGoingOnAfterALimitIsTheSameTurn() async throws {
        let limit: [String: Any] = ["code": -32003, "message": "You've hit your 5-hour limit",
                                    "data": ["resetsAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(2))]]
        let m = try manager([["sh": "echo agent > README.md", "say": "Editing", "error": limit], ["sh": "echo x > a.php"]])
        let was = text("README.md")
        let id = try await start(m)
        XCTAssertNotNil(m.turnUndo(id))
        m.goOnAfterLimit(id)
        XCTAssertNil(m.turnUndo(id), "not while it waits")
        try await ended(m, id, turns: 2)
        XCTAssertEqual(m.turnUndo(id)?.files.map(\.path), ["README.md", "a.php"])
        try await m.undoTurn(id)
        XCTAssertEqual(text("README.md"), was); XCTAssertNil(text("a.php"))
    }

    func testAMessageSentMeanwhileWaitsForTheUndo() async throws {
        let m = try manager([["sh": "echo agent > README.md"], ["sh": "cat README.md > seen.txt"]])
        let was = text("README.md")
        let id = try await start(m)
        let undo = Task { try await m.undoTurn(id) }
        try await waitFor("the undo to begin") { m.turnUndo(id) == nil }
        await m.send(id, prompt: "next", attachments: [])
        try await undo.value
        try await ended(m, id, turns: 2)
        XCTAssertEqual(text("seen.txt"), was)
        XCTAssertTrue(sent.last?.hasPrefix("The user undid your last turn") == true)
    }

    func testNotForRecipesNorWhileAnotherSessionWorksInTheSameFolder() async throws {
        let m = try manager([["sh": "echo agent > README.md"], ["sh": "echo step > step.txt"], ["sh": "sleep 20"]])
        let id = try await start(m)
        let step = try await start(m, origin: .workflow)
        XCTAssertNil(m.turnUndo(step), "a run decides what becomes of its files")
        XCTAssertNotNil(m.turnUndo(id))
        let other = try await m.start(title: "O", prompt: "go", attachments: [], profileID: "fake", isolate: false)
        XCTAssertTrue(rec(m, other)?.status.isActive == true)
        XCTAssertNil(m.turnUndo(id))
        do { try await m.undoTurn(id); XCTFail("must not") } catch {}
    }

    func testNotOnceTheSessionIsFinished() async throws {
        let m = try manager([["sh": "echo agent > README.md"]])
        let id = try await start(m, isolate: true)
        XCTAssertNotNil(m.turnUndo(id))
        m.markFinished(id, .merged)
        XCTAssertNil(m.turnUndo(id))
    }

    // MARK: The question

    private func question(undone: Bool = false, inPlace: Bool = false, files: Int = 2, since: [String] = [], left: [String] = [],
                          commits: CheckoutMarks.Commits = .none) -> UndoQuestion? {
        UndoQuestion(undone: undone, inPlace: inPlace, files: files, changedSince: since, left: left, commits: commits)
    }

    func testNothingIsAskedWhenThereIsNothingToDecide() {
        XCTAssertNil(question())
        XCTAssertNil(question(commits: .moved(2)))
        XCTAssertNil(question(undone: true, inPlace: true, left: ["dump.sql"], commits: .stay), "the undo said it")
        XCTAssertNil(question(inPlace: true, files: 0), "nothing would change")
    }

    func testTheQuestionNamesWhatIsNotObvious() throws {
        let place = try XCTUnwrap(question(inPlace: true))
        XCTAssertEqual(place.title, "Undo the last turn?")
        XCTAssertTrue(place.text.contains("project folder"), place.text)
        XCTAssertEqual(place.buttons, ["Undo", "Cancel"]); XCTAssertEqual(place.answers, [.rest])

        let since = try XCTUnwrap(question(since: ["a.php", "b.php"]))
        XCTAssertTrue(since.text.contains("a.php and b.php changed after it."), since.text)
        XCTAssertEqual(since.buttons, ["Undo the Rest", "Undo All", "Cancel"]); XCTAssertEqual(since.answers, [.rest, .all])

        let only = try XCTUnwrap(question(files: 0, since: ["a.php"]))
        XCTAssertEqual(only.buttons, ["Undo Anyway", "Cancel"]); XCTAssertEqual(only.answers, [.all])

        XCTAssertTrue(try XCTUnwrap(question(left: ["dump.sql"])).text.contains("dump.sql"))
        XCTAssertTrue(try XCTUnwrap(question(commits: .stay)).text.contains("commits"))
        XCTAssertEqual(try XCTUnwrap(question(undone: true, since: ["a.php"])).buttons, ["Redo the Rest", "Redo All", "Cancel"])
    }

    // MARK: The button

    func testTheButtonUndoesAndRedoes() async throws {
        let m = try manager([["sh": "echo agent > README.md", "say": "done"]])
        let id = try await start(m, isolate: true)
        let folder = try XCTUnwrap(rec(m, id)?.worktreePath)
        func readme() -> String? { try? String(contentsOfFile: folder + "/README.md", encoding: .utf8) }
        let was = text("README.md")
        let d = SessionDetailView(manager: m, settings: AppSettings())
        d.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        d.show(id)
        func card() -> TurnSummaryView? {
            func all(_ v: NSView) -> [TurnSummaryView] { (v as? TurnSummaryView).map { [$0] } ?? v.subviews.flatMap(all) }
            d.refresh(); d.layoutSubtreeIfNeeded()
            return all(d.transcript).first
        }
        XCTAssertEqual(card()?.undoTitle, "Undo Turn")
        card()?.undoForTesting(); card()?.undoForTesting()   // a double click is one undo
        try await waitFor("the undo") { card()?.undoTitle == "Redo Turn" }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(readme(), was); XCTAssertEqual(m.turnUndo(id)?.undone, true)
        card()?.undoForTesting()
        try await waitFor("the redo") { card()?.undoTitle == "Undo Turn" }
        XCTAssertEqual(readme(), "agent\n")
    }
}
