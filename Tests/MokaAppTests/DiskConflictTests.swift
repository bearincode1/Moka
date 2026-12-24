import XCTest
import AppKit
@testable import MokaApp
import MokaCore
@testable import MokaAgents

/// An agent writing a file the user has unsaved edits in: a bar, never a silent overwrite.
@MainActor
final class DiskConflictTests: XCTestCase {
    private var root = ""
    private var record: ProjectRecord!
    private var controllers: [ProjectWindowController] = []
    private var managers: [SessionManager] = []

    override func setUp() async throws {
        root = canonicalPath(NSTemporaryDirectory() + "disk-conflict-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        record = ProjectRecord(name: "conflict", rootPath: root)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        for c in controllers {
            for key in [c.leftToolKey, c.rightToolKey] { UserDefaults.standard.removeObject(forKey: key) }
            c.close()
        }
        controllers = []; managers = []
        let projects = AppEnvironment.shared.store.baseURL.appendingPathComponent("projects")
        for suffix in [".json", "-agents", "-tasks"] {
            try? FileManager.default.removeItem(at: projects.appendingPathComponent(record.id.uuidString + suffix))
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    private func controller(sessions: [AgentSessionRecord] = []) throws -> ProjectWindowController {
        let c = ProjectWindowController(project: record)
        controllers.append(c)
        try XCTSkipUnless(c.agentsEnabled, "the agents plugin is switched off in Settings")
        let store = SessionStore(directory: URL(fileURLWithPath: root + "/.store"))
        store.save(sessions)
        let m = SessionManager(projectRoot: root, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        managers.append(m)
        c.agentManager = m
        for s in sessions where s.status != .idle { m.setStatusForTesting(s.id, s.status) }
        c.switchToWorktree(path: root)
        return c
    }

    private func session(_ title: String, _ status: SessionStatus) -> AgentSessionRecord {
        AgentSessionRecord(title: title, profileID: "none", worktreePath: root, branch: "main", baseBranch: "main", status: status)
    }

    private func file(_ name: String, _ text: String) throws -> String {
        let p = root + "/" + name
        try text.write(toFile: p, atomically: true, encoding: .utf8)
        return p
    }

    /// The agent's write: new text with a later modification date.
    private func agentWrites(_ path: String, _ text: String) throws {
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: path)
    }

    private func dirtyDoc(_ c: ProjectWindowController, _ path: String, _ text: String) throws -> Document {
        c.openFile(path)
        let doc = try XCTUnwrap(c.current.documents.first { $0.path == path })
        doc.editor.text = text
        doc.markDirty()
        return doc
    }

    func testAgentWriteOverDirtyDocShowsBarWithTitle() throws {
        let c = try controller(sessions: [session("Old idle", .idle), session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "mine")
        try agentWrites(path, "agent")
        c.agentWrote(path)
        XCTAssertEqual(doc.text, "mine", "never overwritten")
        XCTAssertEqual(doc.diskConflict, "Fix rounding", "the busy session is the likely writer")
        XCTAssertFalse(c.editorArea.conflictBar.isHidden)
        XCTAssertEqual(c.editorArea.conflictBar.message, "Changed on disk by Fix rounding.")
    }

    func testUnknownWriterIsAnAgent() throws {
        let c = try controller()
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "mine")
        try agentWrites(path, "agent")
        c.agentWrote(path)
        XCTAssertEqual(doc.diskConflict, "an agent")
    }

    func testKeepMineThenSaveWritesUserText() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "mine")
        try agentWrites(path, "agent")
        c.agentWrote(path)
        c.editorArea.conflictBar.onKeepMine?()
        XCTAssertNil(doc.diskConflict)
        XCTAssertTrue(c.editorArea.conflictBar.isHidden)
        XCTAssertTrue(doc.isDirty)
        try doc.save()
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "mine")
        // A later agent write is noticed again.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(20)], ofItemAtPath: path)
        doc.editor.text = "mine again"; doc.markDirty()
        try "agent again".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(30)], ofItemAtPath: path)
        c.agentWrote(path)
        XCTAssertEqual(doc.diskConflict, "Fix rounding")
    }

    /// Leaving the window or the tab saves by itself, but not over a version the user was just asked about.
    func testSavingByItselfWaitsForTheChoice() throws {
        let c = try controller()
        try XCTSkipUnless(c.settings.autoSave, "auto-save is off in Settings")
        let path = try file("waits.php", "<?php\n")
        c.openFile(path)
        let doc = try XCTUnwrap(c.current.document(for: path))
        doc.editor.textView.insertText("// mine\n", replacementRange: NSRange(location: 6, length: 0))
        try agentWrites(path, "<?php\n// theirs\n")
        c.autoSaveAll()   // before anything told the window of the write
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "<?php\n// theirs\n")
        XCTAssertNotNil(doc.diskConflict)
        c.autoSave(doc)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "<?php\n// theirs\n")
        doc.keepMine()
        c.autoSaveAll()
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "<?php\n// mine\n")
    }

    func testReloadReplacesBuffer() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "mine")
        try agentWrites(path, "agent")
        c.agentWrote(path)
        c.editorArea.conflictBar.onReload?()
        XCTAssertEqual(doc.text, "agent")
        XCTAssertFalse(doc.isDirty)
        XCTAssertNil(doc.diskConflict)
        XCTAssertTrue(c.editorArea.conflictBar.isHidden)
    }

    func testCleanDocStillReloadsSilently() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        c.openFile(path)
        let doc = try XCTUnwrap(c.current.activeDocument)
        try agentWrites(path, "agent")
        c.agentWrote(path)
        XCTAssertEqual(doc.text, "agent")
        XCTAssertNil(doc.diskConflict)
        XCTAssertTrue(c.editorArea.conflictBar.isHidden)
    }

    func testSameTextOnDiskIsNoConflict() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "same")
        try agentWrites(path, "same")
        c.agentWrote(path)
        XCTAssertNil(doc.diskConflict)
    }

    func testBackgroundTabShowsBarWhenActivated() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let a = try file("A.php", "a"), b = try file("B.php", "b")
        let docA = try dirtyDoc(c, a, "mine")
        c.openFile(b)
        XCTAssertEqual(c.current.activeDocument?.path, b)
        try agentWrites(a, "agent")
        c.agentWrote(a)
        XCTAssertEqual(docA.diskConflict, "Fix rounding")
        XCTAssertTrue(c.editorArea.conflictBar.isHidden, "B has no conflict")
        c.openFile(a)
        XCTAssertFalse(c.editorArea.conflictBar.isHidden)
        XCTAssertEqual(c.editorArea.conflictBar.message, "Changed on disk by Fix rounding.")
    }

    func testSavingWhileTheBarShowsKeepsMineAndClearsIt() throws {
        let c = try controller(sessions: [session("Fix rounding", .working)])
        let path = try file("Cart.php", "original")
        let doc = try dirtyDoc(c, path, "mine")
        try agentWrites(path, "agent")
        c.agentWrote(path)
        try doc.save()
        XCTAssertNil(doc.diskConflict)
        XCTAssertTrue(c.editorArea.conflictBar.isHidden)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "mine")
    }
}
