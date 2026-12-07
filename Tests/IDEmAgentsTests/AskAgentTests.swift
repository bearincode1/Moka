import XCTest
import AppKit
@testable import IDEmAgents
import IDEmCore

/// Passing code to a session: chips in the composers, Add to Agent Context, and the names the transcript shows.
@MainActor
final class AskAgentTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "ask-agent-\(UUID().uuidString)")
        repo = tempRoot + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        for args in [["init", "-b", "main"], ["config", "user.name", "T"], ["config", "user.email", "t@example.com"],
                     ["config", "commit.gpgsign", "false"]] {
            _ = try await Shell.output("git", args, cwd: repo)
        }
        try "hello".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        _ = try await Shell.output("git", ["add", "-A"], cwd: repo)
        _ = try await Shell.output("git", ["commit", "-m", "init"], cwd: repo)
    }

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        try? await Task.sleep(nanoseconds: 200_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func fakeProfile(_ id: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: id, name: "Fake \(id)", icon: "sparkles", command: "/usr/bin/env", args: ["python3", path, "basic"])
    }

    private func manager(_ seed: [AgentSessionRecord] = [], profiles: [AgentProfile] = []) -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: tempRoot + "/store"))
        if !seed.isEmpty { store.save(seed) }
        let m = SessionManager(projectRoot: repo, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: profiles)
        managers.append(m)
        return m
    }

    private func record(_ title: String, profile: String = "claude") -> AgentSessionRecord {
        AgentSessionRecord(title: title, profileID: profile, worktreePath: repo, branch: "main", baseBranch: "main", status: .idle)
    }

    private func hosted(_ v: NSView) {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = v
        windows.append(win)
        for _ in 0..<3 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private let cart = Attachment.selection(path: "/p/app/Cart.php", root: "/p", text: "function total() {}", startLine: 40, endLine: 58)

    func testChipNameForSelectionAndFile() {
        XCTAssertEqual(cart.chipName, "Cart.php:40–58")
        XCTAssertEqual(Attachment.selection(path: "/p/Cart.php", root: "/p", text: "x", startLine: 7, endLine: 7).chipName, "Cart.php:7")
        XCTAssertEqual(Attachment.file(path: "/p/app/Cart.php", root: "/p").chipName, "Cart.php")
        XCTAssertEqual(Attachment.symbol(name: "total", path: "/p/Cart.php", line: 3).chipName, "total")
    }

    func testChipsRemoveAttachment() {
        let chips = ContextChipsView()
        var removed: [Int] = []
        chips.onRemove = { removed.append($0) }
        chips.show(["Cart.php:40–58", "User.php"])
        XCTAssertEqual(chips.chipTitles, ["Cart.php:40–58", "User.php"])
        chips.clickRemoveForTesting(1)
        XCTAssertEqual(removed, [1])

        // In the conversation's composer: the chip goes, and with it the attachment.
        let r = record("Busy")
        let m = manager([r])
        let d = SessionDetailView(manager: m, settings: AppSettings())
        hosted(d)
        d.show(r.id)
        d.addContext([cart, .file(path: "/p/User.php", root: "/p")])
        XCTAssertEqual(d.chipsForTesting.chipTitles, ["Cart.php:40–58", "User.php"])
        d.chipsForTesting.clickRemoveForTesting(0)
        XCTAssertEqual(d.pendingAttachmentNames, ["User.php"])
        XCTAssertEqual(m.draft(r.id)?.attachments.map(\.name), ["User.php"], "kept with the session")

        // And in the draft.
        let draft = NewSessionDraftView(profiles: [AgentProfile(id: "claude", name: "Claude", icon: "sparkles", command: "npx")],
                                        defaultProfileID: "claude", isolationDefault: (false, nil), prefill: DraftPrefill(attachments: [cart]))
        XCTAssertEqual(draft.chipsForTesting.chipTitles, ["Cart.php:40–58"])
        draft.chipsForTesting.clickRemoveForTesting(0)
        XCTAssertEqual(draft.attachmentLabels, [])
    }

    func testAddContextToSelectedSessionAppendsToItsDraft() {
        let a = record("Fix rounding"), b = record("Rename DTOs")
        let m = manager([a, b])
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        hosted(p)
        p.select(a.id)
        p.detailView.composerView.string = "typed"
        p.addContext([cart], to: a.id)
        XCTAssertEqual(p.detailView.pendingAttachmentNames, ["Cart.php:40–58"])
        XCTAssertEqual(p.detailView.composerText, "typed", "what was typed stays")
        // To another session: it is selected, and its composer has the chip.
        p.addContext([.file(path: "/p/User.php", root: "/p")], to: b.id)
        XCTAssertEqual(p.selectedSessionID, b.id)
        XCTAssertEqual(p.detailView.pendingAttachmentNames, ["User.php"])
        XCTAssertEqual(m.draft(a.id)?.attachments.map(\.name), ["Cart.php:40–58"])
        XCTAssertEqual(m.draft(a.id)?.text, "typed")
    }

    func testAddContextWithNoSelectionOpensDraft() {
        let m = manager()
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        hosted(p)
        var requested: [Attachment]?
        p.onRequestDraft = { requested = $0 }
        p.addContext([cart], to: nil)
        XCTAssertEqual(requested, [cart], "no session: the host opens a draft with the context")
        // With a draft open, the context joins it.
        let draft = NewSessionDraftView(profiles: [], defaultProfileID: "", isolationDefault: (false, nil), prefill: DraftPrefill())
        p.showDraft(draft)
        requested = nil
        p.addContext([cart], to: nil)
        XCTAssertNil(requested)
        XCTAssertEqual(draft.attachmentLabels, [cart.label])
    }

    func testSentMessageShowsAttachmentNamesInTranscript() async throws {
        let r = record("chat", profile: "fake")
        let m = manager([r], profiles: [try fakeProfile("fake")])
        let d = SessionDetailView(manager: m, settings: AppSettings())
        hosted(d)
        d.show(r.id)
        d.addContext([cart])
        d.composerView.string = "Check these lines"
        d.send()
        let deadline = Date().addingTimeInterval(10)
        var names: [String]?
        while Date() < deadline, names == nil {
            for case .user(_, let t, let a) in m.transcript(r.id).items where t == "Check these lines" { names = a }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(names, ["Cart.php:40–58"])
    }

    func testDroppingFilesOnAComposerAddsChips() throws {
        let r = record("Busy")
        let m = manager([r])
        let d = SessionDetailView(manager: m, settings: AppSettings())
        hosted(d)
        d.show(r.id)
        let composer = try XCTUnwrap(d.composerView as? ComposerTextView)
        composer.onDropFiles?([URL(fileURLWithPath: repo + "/README.md")])
        XCTAssertEqual(d.chipsForTesting.chipTitles, ["README.md"])

        let draft = NewSessionDraftView(profiles: [], defaultProfileID: "", isolationDefault: (false, nil), prefill: DraftPrefill())
        draft.projectRoot = repo
        draft.composerForTesting.onDropFiles?([URL(fileURLWithPath: repo + "/README.md")])
        XCTAssertEqual(draft.chipsForTesting.chipTitles, ["README.md"])
    }

    // MARK: Ask Agent popover

    private func rec(_ title: String, _ status: SessionStatus) -> AgentSessionRecord {
        AgentSessionRecord(title: title, profileID: "claude", worktreePath: repo, branch: "main", baseBranch: "main", status: status)
    }

    func testTargetsDefaultToSelectedIdleSession() {
        let a = rec("Fix rounding", .idle), b = rec("Rename", .needsInput)
        let t = AskAgentPopover.targets(tabs: [b, a], selected: a.id)
        XCTAssertEqual(t.options, [.newSession, .session(b.id), .session(a.id)])
        XCTAssertEqual(t.default, .session(a.id))
        XCTAssertEqual(AskAgentPopover.targets(tabs: [a], selected: nil).default, .newSession, "nothing selected")
        XCTAssertEqual(AskAgentPopover.targets(tabs: [a], selected: UUID()).default, .newSession, "selected is not a tab")
    }

    func testTargetsDefaultToNewWhenSelectedIsWorking() {
        let w = rec("Busy", .working), s = rec("Starting", .starting)
        XCTAssertEqual(AskAgentPopover.targets(tabs: [w], selected: w.id).default, .newSession)
        XCTAssertEqual(AskAgentPopover.targets(tabs: [s], selected: s.id).default, .newSession)
        XCTAssertEqual(AskAgentPopover.targets(tabs: [w], selected: w.id).options, [.newSession, .session(w.id)], "still offered")
    }

    private func popover(prefill: String = "", targets: [AskTarget] = [.newSession], default d: AskTarget = .newSession,
                         titles: [UUID: String] = [:]) -> AskAgentPopover {
        let p = AskAgentPopover(attachment: cart, targets: targets, default: d, titles: titles, prefill: prefill)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentViewController = p
        windows.append(win)
        p.focusInstruction()
        return p
    }

    func testFixPrefillPutsCursorAfterFix() {
        let p = popover(prefill: "Fix ")
        XCTAssertEqual(p.instructionText, "Fix ")
        XCTAssertEqual(p.instructionSelectionForTesting, NSRange(location: 4, length: 0))
        XCTAssertEqual(p.chipTitleForTesting, "Cart.php:40–58")
    }

    func testReturnSendsAndOptionReturnAddsOnly() {
        let id = UUID()
        let p = popover(targets: [.newSession, .session(id)], default: .session(id), titles: [id: "Fix rounding"])
        XCTAssertEqual(p.targetTitlesForTesting, ["New session", "Fix rounding"])
        var sent: (AskTarget, String, Attachment)?
        var added: (AskTarget, Attachment)?
        p.onSend = { sent = ($0, $1, $2) }
        p.onAddOnly = { added = ($0, $1) }
        p.instructionText = "check these lines"
        p.pressReturnForTesting()
        XCTAssertEqual(sent?.0, .session(id))
        XCTAssertEqual(sent?.1, "check these lines")
        XCTAssertEqual(sent?.2, cart)
        XCTAssertNil(added)
        sent = nil
        p.chooseTargetForTesting(.newSession)
        p.pressOptionReturnForTesting()
        XCTAssertNil(sent)
        XCTAssertEqual(added?.0, .newSession)
        XCTAssertEqual(added?.1, cart)
    }

    func testReturnWithAnEmptyInstructionDoesNothing() {
        let p = popover()
        var sent = false
        p.onSend = { _, _, _ in sent = true }
        p.instructionText = "   "
        p.pressReturnForTesting()
        XCTAssertFalse(sent)
    }
}
