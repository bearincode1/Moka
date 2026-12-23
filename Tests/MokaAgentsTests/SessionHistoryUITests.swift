import AppKit
import XCTest
import MokaCore
@testable import MokaAgents

@MainActor
final class SessionHistoryUITests: SessionGitTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for w in windows { w.orderOut(nil) }
        windows = []
        try await super.tearDown()
    }

    private func host(_ v: NSView, _ w: CGFloat = 320, _ h: CGFloat = 700) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = v
        v.frame = NSRect(x: 0, y: 0, width: w, height: h)
        windows.append(win)
        settle(v)
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    }

    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }
    private func texts(_ v: NSView) -> [String] {
        allViews(v).compactMap { ($0 as? NSTextField)?.stringValue ?? ($0 as? NSButton)?.title }
    }

    /// A session with a committed a.php and b.txt, whose worktree was then removed.
    private func cleanedUpSession(_ m: SessionManager) async throws -> UUID {
        let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        try "b\n".write(toFile: wt + "/b.txt", atomically: true, encoding: .utf8)
        try await git(["add", "-A"], cwd: wt)
        try await git(["commit", "-m", "work"], cwd: wt)
        _ = try await m.removeWorktree(id, branch: .force)
        return id
    }

    func testInspectorListsHistoryFiles() async throws {
        let m = try manager()
        let id = try await cleanedUpSession(m)
        let i = SessionInspectorView(manager: m)
        var opened: [HistoryFile] = []
        i.onOpenHistoryFile = { sid, f in XCTAssertEqual(sid, id); opened.append(f) }
        host(i)
        i.show(id)
        try await waitFor("history files") { i.fileNames.sorted() == ["a.php", "b.txt"] }
        settle(i)
        let b = try XCTUnwrap(allViews(i).compactMap { $0 as? NSButton }.first { $0.title.contains("b.txt") })
        XCTAssertEqual(b.image?.isTemplate, true, "Moka's own glyph, not the icon of the Mac's app for the type")
        b.performClick(nil)
        XCTAssertEqual(opened.map(\.path), ["b.txt"])
        XCTAssertFalse(texts(i).contains { $0.hasPrefix("Review ") || $0 == "Open Review" })
    }

    func testInspectorListsEveryHistoryFile() async throws {
        let m = try manager()
        let id = try await session(m)
        let wt = try XCTUnwrap(rec(m, id)).worktreePath
        for n in 0..<20 { try "\(n)\n".write(toFile: wt + "/f\(n).txt", atomically: true, encoding: .utf8) }
        try await git(["add", "-A"], cwd: wt)
        try await git(["commit", "-m", "many"], cwd: wt)
        _ = try await m.removeWorktree(id, branch: .force)
        let i = SessionInspectorView(manager: m)
        host(i)
        i.show(id)
        try await waitFor("all history files") { i.fileNames.count == 21 }   // a.php + 20
    }

    func testInspectorWithUnreadableHistory() async throws {
        let m = try manager()
        let id = try await cleanedUpSession(m)
        m.setHistoryForTesting(id, base: "1111111111111111111111111111111111111111", tip: "2222222222222222222222222222222222222222")
        let i = SessionInspectorView(manager: m)
        host(i)
        i.show(id)
        try await waitFor("no-record caption") { self.texts(i).contains("No record of this session's changes was kept.") }
        XCTAssertFalse(i.isLoadingHistoryForTesting, "it does not keep retrying")
    }

    func testInspectorWithoutHistory() async throws {
        let m = try manager()
        let id = try await cleanedUpSession(m)
        m.setHistoryForTesting(id, base: nil, tip: nil)
        m.markFinished(id, .mrOpened("https://github.com/o/r/pull/3"))
        let i = SessionInspectorView(manager: m)
        host(i)
        i.show(id)
        settle(i)
        XCTAssertTrue(texts(i).contains("No record of this session's changes was kept."), "\(texts(i))")
        XCTAssertTrue(texts(i).contains("Open PR"))
        XCTAssertTrue(i.fileNames.isEmpty)
        XCTAssertFalse(allViews(i).compactMap { $0 as? NSButton }.contains { $0.title.contains("a.php") })
    }

    private func editItems() -> [TranscriptItem] {
        var t = Transcript()
        t.apply(.user(text: "do it", attachments: []))
        t.apply(.update(["sessionUpdate": "tool_call", "toolCallId": "t0", "title": "Edit f0.swift", "kind": "edit", "status": "completed",
                         "content": [["type": "diff", "path": repo + "/Sources/f0.swift", "oldText": "a\n", "newText": "a\nb\n"]]]))
        t.apply(.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Done."]]))
        return t.items
    }

    private func card(removed: Bool, history: ((String) -> Void)?, reviewed: @escaping () -> Void, opened: @escaping (String) -> Void) throws -> TurnSummaryView {
        let t = TranscriptView(context: {
            var c = TranscriptContext(font: .systemFont(ofSize: 14), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                      worktree: self.repo, queuedUserIDs: [], onOpenFile: { p, _ in opened(p) }, onAnswer: { _, _ in },
                                      onReview: reviewed)
            c.worktreeRemoved = removed
            c.onOpenHistoryFile = history
            return c
        })
        host(t, 900, 700)
        t.update(editItems(), forceBottom: true, running: false); settle(t)
        return try XCTUnwrap(allViews(t).compactMap { $0 as? TurnSummaryView }.first)
    }

    func testTurnCardRowsAfterRemoval() throws {
        var history: [String] = [], opened: [String] = [], reviewed = 0
        let c = try card(removed: true, history: { history.append($0) }, reviewed: { reviewed += 1 }, opened: { opened.append($0) })
        let row = try XCTUnwrap(allViews(c).compactMap { $0 as? TurnFileRow }.first)
        row.onClick?()
        XCTAssertEqual(history, ["Sources/f0.swift"])
        XCTAssertEqual(opened, [])
        let all = c.reviewButtonForTesting
        XCTAssertEqual(all.title, "Review Changes")
        XCTAssertFalse(all.isHidden)
        all.performClick(nil)
        XCTAssertEqual(reviewed, 1)

        let none = try card(removed: true, history: nil, reviewed: {}, opened: { opened.append($0) })
        XCTAssertNil(allViews(none).compactMap { $0 as? TurnFileRow }.first?.onClick)
        XCTAssertTrue(none.reviewButtonForTesting.isHidden, "nothing left to review")
        XCTAssertEqual(opened, [])
    }
}
