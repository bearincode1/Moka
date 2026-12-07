import XCTest
import AppKit
@testable import MokaAgents
import MokaCore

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

    func testSuggestedChipsAddOnClick() {
        let chips = ContextChipsView()
        var added: [Int] = []
        chips.onAddSuggestion = { added.append($0) }
        chips.show(["A.php"], suggested: ["Cart.php:4–9", "Cart.php"])
        XCTAssertEqual(chips.chipTitles, ["A.php"])
        XCTAssertEqual(chips.suggestionTitles, ["Cart.php:4–9", "Cart.php"])
        XCTAssertFalse(chips.isHidden)
        chips.clickSuggestionForTesting(1)
        XCTAssertEqual(added, [1])
        chips.show([], suggested: ["Cart.php"])
        XCTAssertFalse(chips.isHidden, "a suggestion alone keeps the row visible")
        chips.show([], suggested: [])
        XCTAssertTrue(chips.isHidden)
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
        p.onRequestDraft = { items, _ in requested = items }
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

    // MARK: Ask Agent / Fix with Agent

    private func panel(_ seed: [AgentSessionRecord]) -> (AgentsPanel, SessionManager) {
        let m = manager(seed)
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: false, externalScanner: nil)
        hosted(p)
        return (p, m)
    }

    func testAskPutsTheChipInTheSelectedSessionAndSendsNothing() {
        let a = record("Fix rounding")
        let (p, m) = panel([a])
        p.select(a.id)
        p.ask(cart, prefill: "Fix ")
        XCTAssertEqual(p.detailView.pendingAttachmentNames, ["Cart.php:40–58"])
        XCTAssertEqual(p.detailView.composerText, "Fix ")
        XCTAssertEqual(m.transcript(a.id).items.count, 0, "nothing is sent")
    }

    func testAskKeepsWhatWasTyped() {
        let a = record("Fix rounding")
        let (p, _) = panel([a])
        p.select(a.id)
        p.detailView.composerText = "look at this"
        p.ask(cart, prefill: "Fix ")
        XCTAssertEqual(p.detailView.composerText, "look at this")
    }

    func testAskOnASessionThatCannotTakeAMessageOpensADraft() {
        var w = record("Busy"); w.status = .working
        var d = record("Served"); d.status = .done
        var gone = record("Gone"); gone.worktreeGone = true
        var locked = record("Locked")
        locked.status = .idle
        for r in [w, d, gone, locked] {
            let (p, m) = panel([r])
            if r.status == .working { m.setStatusForTesting(r.id, .working) }   // a stored working session loads idle
            if r.id == locked.id { p.composerLock = { _ in "A workflow drives this session" } }
            p.select(r.id)
            var requested: ([Attachment], String)?
            p.onRequestDraft = { requested = ($0, $1) }
            p.ask(cart, prefill: "Fix ")
            XCTAssertEqual(requested?.0, [cart], r.title)
            XCTAssertEqual(requested?.1, "Fix ", r.title)
            XCTAssertEqual(p.detailView.pendingAttachmentNames, [], r.title)
        }
    }

    func testAskWithADraftOpenAddsToItAndKeepsItsText() {
        let (p, _) = panel([])
        let draft = NewSessionDraftView(profiles: [], defaultProfileID: "", isolationDefault: (false, nil), prefill: DraftPrefill())
        p.showDraft(draft)
        draft.promptText = "already typed"
        var requested = false
        p.onRequestDraft = { _, _ in requested = true }
        p.ask(cart, prefill: "Fix ")
        XCTAssertFalse(requested)
        XCTAssertEqual(draft.attachmentLabels, [cart.label])
        XCTAssertEqual(draft.promptText, "already typed")
    }
}
