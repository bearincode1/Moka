import XCTest
import AppKit
@testable import MokaAgents
import MokaCore
import MokaTasks

/// The in-panel draft that replaced the New Session sheet: agent, model, Where, attachments and the first prompt.
@MainActor
final class NewSessionDraftTests: XCTestCase {
    private let claude = AgentProfile(id: "claude", name: "Claude Code", icon: "sparkles", command: "npx", args: ["-y", "x"])
    private let codex = AgentProfile(id: "codex", name: "Codex", icon: "terminal", command: "codex-acp", args: [])

    private func draft(_ prefill: DraftPrefill = DraftPrefill(), busy: String? = nil, isolate: Bool? = nil,
                       profiles: [AgentProfile]? = nil, defaultProfile: String = "claude") -> NewSessionDraftView {
        let d = NewSessionDraftView(profiles: profiles ?? [claude, codex], defaultProfileID: defaultProfile,
                                    isolationDefault: (isolate ?? (busy != nil), busy), prefill: prefill)
        d.isInstalled = { _ in true }
        d.projectRoot = "/p"
        return d
    }

    func testDraftDefaultsToCurrentCheckout() {
        let d = draft()
        XCTAssertFalse(d.whereIsIsolated)
        XCTAssertNil(d.busyLine)
        XCTAssertEqual(d.request?.isolate, false)
        XCTAssertEqual(d.request?.root, "/p")
    }

    func testDraftFlipsToWorktreeWithBusyLine() {
        let d = draft(busy: "Fix rounding")
        XCTAssertTrue(d.whereIsIsolated)
        XCTAssertEqual(d.busyLine, "Fix rounding is already editing this checkout.")
        d.chooseWhere(isolated: false)
        XCTAssertEqual(d.request?.isolate, false, "the user can still pick the current checkout")
    }

    func testTaskPrefillDefaultsToWorktreeAndCarriesOrigin() {
        let origin = TaskOrigin(source: .jira, key: "PROJ-12", title: "Login")
        let d = draft(DraftPrefill(prompt: "Implement PROJ-12", initialTitle: "Login fix", branchTitle: "PROJ-12 login",
                                   taskOrigin: origin), isolate: true)
        XCTAssertTrue(d.whereIsIsolated)
        XCTAssertNil(d.busyLine)
        XCTAssertEqual(d.promptText, "Implement PROJ-12")
        XCTAssertEqual(d.request?.taskOrigin, origin)
        XCTAssertEqual(d.request?.initialTitle, "Login fix")
        XCTAssertEqual(d.request?.branchTitle, "PROJ-12 login")
    }

    func testSendBuildsRequestLikeTheSheet() {
        let sel = Attachment.selection(path: "/p/app/User.php", root: "/p", text: "class User {}", startLine: 3, endLine: 9)
        XCTAssertEqual(sel.label, "@app/User.php#L3-9")
        let d = draft(DraftPrefill(attachments: [sel], profileID: "codex"))
        XCTAssertEqual(d.selectedAgentName, "Codex", "the prefill's agent is picked")
        d.advertisedModels = { _ in [AgentConfigChoice(value: "gpt-5", name: "GPT-5")] }
        d.selectProfile("codex")
        d.selectModel(title: "GPT-5")
        d.promptText = "  Refactor this  "
        var got: NewSessionRequest?
        d.onStart = { got = $0 }
        d.clickSend()
        XCTAssertEqual(got, NewSessionRequest(prompt: "Refactor this", attachments: [sel], profileID: "codex", isolate: false,
                                              mode: nil, provider: nil, model: "gpt-5", root: "/p"))
        if case .resource(let uri, let text, _) = sel.block {
            XCTAssertEqual(uri, "file:///p/app/User.php"); XCTAssertEqual(text, "class User {}")
        } else { XCTFail("selection must be a resource block") }
        if case .resourceLink(let uri, _) = Attachment.symbol(name: "save", path: "/p/a.php", line: 12).block {
            XCTAssertEqual(uri, "file:///p/a.php#L12")
        } else { XCTFail("symbol must be a resource_link") }
    }

    func testAddAttachmentsSkipsDuplicates() {
        let f = Attachment.file(path: "/p/a.php", root: "/p")
        let d = draft(DraftPrefill(attachments: [f]))
        d.addAttachments([f, .file(path: "/p/b.php", root: "/p")])
        XCTAssertEqual(d.attachmentLabels, ["a.php", "b.php"])
    }

    func testEscapeCancels() {
        let d = draft()
        var cancelled = false
        d.onCancel = { cancelled = true }
        d.pressEscape()
        XCTAssertTrue(cancelled)
    }

    // Moved from the sheet's tests.

    func testMissingExecutableDisablesSend() {
        let d = draft(defaultProfile: "codex")
        d.isInstalled = { $0.id != "codex" }
        XCTAssertFalse(d.isSendEnabled)
        XCTAssertTrue(d.warningText.contains("codex-acp"), d.warningText)
        d.selectProfile("claude")
        XCTAssertTrue(d.isSendEnabled)
    }

    func testAgentPickerShowsEveryAgentWithItsIconAndInstallState() {
        let xal = AgentProfile(id: "xal", name: "Xal", icon: "xmark", command: "xal", runner: .xalHeadless)
        let d = draft(profiles: [claude, codex, xal], defaultProfile: "codex")
        d.isInstalled = { $0.id != "codex" }
        XCTAssertEqual(d.agentNames, ["Claude Code", "Codex", "Xal"])
        XCTAssertEqual(d.installedStates, [true, false, true])
        XCTAssertEqual(d.selectedAgentName, "Codex")
        let popUp = d.agentPopUpForTesting
        XCTAssertEqual(popUp.itemArray.map { $0.representedObject as? String }, ["claude", "codex", "xal"])
        XCTAssertTrue(popUp.itemArray.allSatisfy { $0.image != nil }, "each agent shows its badge")
        XCTAssertNotNil(popUp.itemArray[1].attributedTitle, "a missing agent is marked")
        d.selectProfile("xal")
        XCTAssertEqual(d.request?.profileID, "xal")
    }

    func testModelPopUpOffersTheAdvertisedModelsAndLoadsMissingOnes() async {
        let d = draft()
        d.advertisedModels = { $0.id == "claude" ? [AgentConfigChoice(value: "opus", name: "Opus"), AgentConfigChoice(value: "sonnet", name: "Sonnet")] : [] }
        var asked: [String] = []
        d.loadModels = { p in asked.append(p.id); return [AgentConfigChoice(value: "gpt-5", name: "GPT-5")] }
        d.selectProfile("claude")
        XCTAssertEqual(d.modelTitles, ["Default", "Opus", "Sonnet"])
        XCTAssertNil(d.request?.model, "Default leaves the choice to the agent")
        d.selectModel(title: "Sonnet")
        XCTAssertEqual(d.request?.model, "sonnet")
        d.selectProfile("codex")
        XCTAssertEqual(d.modelTitles, ["Default", "Loading models…"])
        for _ in 0..<20 where d.modelTitles.last == "Loading models…" { await Task.yield() }
        XCTAssertEqual(asked, ["codex"])
        XCTAssertEqual(d.modelTitles, ["Default", "GPT-5"])
    }

    // MARK: In the panel

    private var dirs: [String] = []
    override func tearDown() { for d in dirs { try? FileManager.default.removeItem(atPath: d) }; dirs = [] }

    private func panel() -> AgentsPanel {
        let dir = NSTemporaryDirectory() + "draft-\(UUID().uuidString)"
        dirs.append(dir)
        let store = SessionStore(directory: URL(fileURLWithPath: dir))
        let m = SessionManager(projectRoot: dir, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: [])
        let p = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        p.frame = NSRect(x: 0, y: 0, width: 420, height: 700)
        p.layoutSubtreeIfNeeded()
        return p
    }

    func testPlusShowsDraftRowAndEscapeRemovesIt() {
        let p = panel()
        var asked = 0
        p.onNewSession = { [unowned p] in asked += 1; p.showDraft(self.draft()) }
        p.newSession()
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(p.hasDraft)
        XCTAssertEqual(p.rowTitlesForTesting.first, "New session")
        XCTAssertTrue(p.draftViewForTesting?.isDescendant(of: p.detailPane) ?? false)
        XCTAssertTrue(p.detailView.isHidden, "the draft takes the conversation's place")
        p.draftViewForTesting?.pressEscape()
        XCTAssertFalse(p.hasDraft)
        XCTAssertNotEqual(p.rowTitlesForTesting.first, "New session")
        XCTAssertFalse(p.detailView.isHidden)
    }

    func testDraftSendHandsTheRequestToTheHostAndClosesTheDraft() {
        let p = panel()
        var got: NewSessionRequest?
        p.onStartDraft = { got = $0 }
        let d = draft()
        p.showDraft(d)
        d.promptText = "Fix the rounding"
        d.clickSend()
        XCTAssertEqual(got?.prompt, "Fix the rounding")
        XCTAssertFalse(p.hasDraft)
    }

    func testDraftStaysFirstInRecentAndHistory() {
        let p = panel()
        p.showDraft(draft())
        XCTAssertEqual(p.rowTitlesForTesting.first, "New session")
        p.listModeControlForTesting.select(1)
        XCTAssertEqual(p.listMode, .history)
        XCTAssertEqual(p.rowTitlesForTesting.first, "New session")
        XCTAssertTrue(p.hasDraft)
    }

    func testASecondPlusKeepsTheOpenDraft() {
        let p = panel()
        let first = draft(DraftPrefill(prompt: "typed"))
        p.showDraft(first)
        p.showDraft(draft(DraftPrefill(attachments: [.file(path: "/p/b.php", root: "/p")])))
        XCTAssertTrue(p.draftViewForTesting === first, "the open draft keeps what was typed")
        XCTAssertEqual(first.attachmentLabels, ["b.php"], "a new draft's attachments join the open one")
    }

    // MARK: Dictation

    /// A draft in a window with dictation on, driven by a fake engine.
    private func dictatingDraft() -> (NewSessionDraftView, FakeDraftDictationEngine, NSWindow) {
        let engine = FakeDraftDictationEngine()
        let d = NewSessionDraftView(profiles: [claude, codex], defaultProfileID: "claude", isolationDefault: (false, nil),
                                    prefill: DraftPrefill(), dictation: DictationController(engine: engine, isAvailable: { true }))
        d.isInstalled = { _ in true }
        d.projectRoot = "/p"
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = d
        d.layoutSubtreeIfNeeded()
        return (d, engine, win)
    }

    func testDraftHasTheMicWhenAvailable() {
        let (d, _, win) = dictatingDraft(); defer { win.close() }
        XCTAssertNotNil(d.dictationButtonForTesting)
        XCTAssertTrue(d.dictationButtonForTesting?.isDescendant(of: d.composerFrameForTesting) ?? false)
    }

    func testDraftHasNoMicWhenUnavailable() {
        XCTAssertNil(draft().dictationButtonForTesting)
    }

    func testDictatedTextBecomesThePrompt() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        d.dictationButtonForTesting?.click()
        engine.send(.started)
        engine.send(.partial("add a retry"))
        XCTAssertEqual(d.request?.prompt, "add a retry")
        XCTAssertTrue(win.firstResponder === d.composerForTesting)
    }

    func testStartStopsDictationAndSendsWhatIsShown() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        var got: [NewSessionRequest] = []
        d.onStart = { got.append($0) }
        d.dictationButtonForTesting?.click()
        engine.send(.started)
        engine.send(.partial("add a retry"))
        d.clickSend()
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(got.map(\.prompt), ["add a retry"])
        engine.send(.partial("ghost"))
        XCTAssertEqual(d.promptText, "add a retry")
    }

    func testDictationNeverStartsTheSession() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        var starts = 0
        d.onStart = { _ in starts += 1 }
        d.dictationButtonForTesting?.click()
        engine.send(.started)
        engine.send(.partial("add a retry"))
        engine.send(.final("add a retry\n"))
        XCTAssertEqual(starts, 0)
    }

    func testEscapeStopsDictation() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        var cancels = 0
        d.onCancel = { cancels += 1 }
        d.dictationButtonForTesting?.click()
        engine.send(.started)
        d.pressEscape()
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(cancels, 1)
    }

    func testStopDictationEndsTheRunAndKeepsTheText() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        d.dictationButtonForTesting?.click()
        engine.send(.started)
        engine.send(.partial("add a retry"))
        d.stopDictation()
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(d.promptText, "add a retry")
    }

    /// The toolbar's popover holds itself open while macOS asks for permission.
    func testReportsWhileDictationIsStarting() {
        let (d, engine, win) = dictatingDraft(); defer { win.close() }
        var reports: [Bool] = []
        d.onDictationStarting = { reports.append($0) }
        d.dictationButtonForTesting?.click()
        XCTAssertEqual(reports, [true])
        engine.send(.started)
        XCTAssertEqual(reports, [true, false])
    }
}

/// A dictation engine the tests drive by hand.
@MainActor private final class FakeDraftDictationEngine: DictationEngine {
    private(set) var stopCount = 0
    private var onEvent: (@MainActor (DictationEvent) -> Void)?
    func start(onEvent: @escaping @MainActor (DictationEvent) -> Void) { self.onEvent = onEvent }
    func stop() { stopCount += 1 }
    func send(_ event: DictationEvent) { onEvent?(event) }
}
