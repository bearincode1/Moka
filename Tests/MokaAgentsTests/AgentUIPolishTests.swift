import XCTest
import AppKit
import MokaCore
import MokaGit
@testable import MokaAgents

@MainActor
final class AgentUIPolishTests: XCTestCase {
    private var tempRoot = ""
    private var repo = ""
    private var storeDir = ""
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        tempRoot = canonicalPath(NSTemporaryDirectory() + "pol-\(UUID().uuidString)")
        repo = tempRoot + "/java-backend"
        storeDir = tempRoot + "/store"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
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
        try? await Task.sleep(nanoseconds: 300_000_000)
        try? FileManager.default.removeItem(atPath: tempRoot)
    }

    private func fakeProfile(_ id: String, _ scenario: String) throws -> AgentProfile {
        let path = try XCTUnwrap(Bundle.module.path(forResource: "fake_acp_agent", ofType: "py", inDirectory: "Fixtures"))
        return AgentProfile(id: id, name: "Fake \(id)", icon: "sparkles", command: "/usr/bin/env", args: ["python3", path, scenario])
    }

    private func makeManager(seed: [AgentSessionRecord] = [], transcripts: [UUID: [TranscriptEvent]] = [:], profiles: [AgentProfile]) -> SessionManager {
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        if !seed.isEmpty { store.save(seed) }
        for (id, evs) in transcripts { for e in evs { store.appendTranscript(e.data(), session: id) } }
        let m = SessionManager(projectRoot: repo, store: store, settings: AppSettings(), projectSettings: ProjectSettings(), profiles: profiles)
        managers.append(m)
        return m
    }

    private func host(_ v: NSView, _ w: CGFloat, _ h: CGFloat, dark: Bool = false) -> NSWindow {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: w, height: h), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        win.contentView = v
        v.frame = NSRect(x: 0, y: 0, width: w, height: h)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        windows.append(win)
        settle(v)
        return win
    }

    private func settle(_ v: NSView) {
        for _ in 0..<4 {
            v.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.06))
        }
        v.layoutSubtreeIfNeeded()
    }

    private func allViews(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(allViews) }

    private func waitFor(_ what: String, timeout: Double = 15, _ cond: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !cond() {
            if Date() > end { XCTFail("timeout waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func rgb(_ c: NSColor, dark: Bool = true) -> [CGFloat] {
        var out: [CGFloat] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let s = c.usingColorSpace(.sRGB) ?? c
            out = [s.redComponent, s.greenComponent, s.blueComponent]
        }
        return out
    }

    private let sample = """
    ## Summary

    I changed **`AuthMiddleware`** in `Sources/Auth/AuthMiddleware.swift:42` and *only* that. See Sources/Auth/Login.swift for more, or https://example.com/docs.

    - clear the cookie
      - nested point with `code`
    - redirect to `/login`
    1. add a test
    2. run the suite

    > Quoted remark about snake_case_names

    ```swift
    let answer = 42
    // done
    ```
    """

    // MARK: Clicking prose must not change it

    func testClickingAgentProseNeverChangesItsFormatting() throws {
        let view = AgentItemView()
        let ctx = TranscriptContext(font: .systemFont(ofSize: 14), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular), worktree: repo,
                                    queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
        view.configure(.agent(id: UUID(), text: sample), context: ctx)
        let win = host(view, 600, 500)
        let text = view.text
        XCTAssertFalse(text.isEditable, "agent prose is read-only")
        XCTAssertTrue(text.isSelectable, "and selectable / copyable")
        XCTAssertFalse(allViews(view).contains { ($0 as? NSTextField)?.isSelectable == true }, "no selectable NSTextField: its field editor drops attributes on focus")
        let before = NSAttributedString(attributedString: text.attributedStringValue)
        XCTAssertGreaterThan(before.length, 50)

        // Focus it, select a word, and click inside the text (mouseDown + mouseUp are queued before the tracking loop starts).
        XCTAssertTrue(win.makeFirstResponder(text))
        text.setSelectedRange(NSRange(location: 3, length: 7))
        let p = text.convert(NSPoint(x: 40, y: 12), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        win.postEvent(event(.leftMouseUp), atStart: false)
        text.mouseDown(with: event(.leftMouseDown))
        settle(view)
        // Typing and programmatic edits are refused as well.
        text.insertText("ZZ", replacementRange: NSRange(location: 0, length: 0))
        text.selectAll(nil)
        text.copy(nil)
        settle(view)

        XCTAssertTrue(text.attributedStringValue.isEqual(to: before), "a click must not re-render or alter the prose")
        XCTAssertFalse(text.string.contains("ZZ"))
        XCTAssertFalse(text.isEditable)
        let pb = NSPasteboard.general.string(forType: .string) ?? ""
        XCTAssertTrue(pb.contains("Summary") && pb.contains("AuthMiddleware"), "selection copies the visible text")
    }

    // MARK: Markdown

    func testMarkdownRichRendering() throws {
        let font = NSFont.systemFont(ofSize: 14), code = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let a = MarkdownRenderer.render(sample, font: font, codeFont: code)
        let ns = a.string as NSString
        func attrs(_ s: String) -> [NSAttributedString.Key: Any] {
            let r = ns.range(of: s)
            XCTAssertNotEqual(r.location, NSNotFound, s)
            return a.attributes(at: r.location, effectiveRange: nil)
        }
        // heading: bold and larger
        let h = attrs("Summary")[.font] as! NSFont
        XCTAssertGreaterThan(h.pointSize, font.pointSize)
        XCTAssertTrue(NSFontManager.shared.traits(of: h).contains(.boldFontMask))
        // bold
        XCTAssertTrue(NSFontManager.shared.traits(of: attrs("only")[.font] as! NSFont).contains(.italicFontMask))
        // inline code: monospace pill; a code span that is a path is a link
        XCTAssertNotNil(attrs("redirect to ")[.font])
        let pill = attrs("/login")
        XCTAssertNotNil(pill[.mokaPill])
        XCTAssertTrue((pill[.font] as! NSFont).isFixedPitch)
        // file:line link in the accent colour
        let link = attrs("Sources/Auth/AuthMiddleware.swift:42")
        let url = try XCTUnwrap(link[.link] as? URL)
        let target = try XCTUnwrap(MarkdownRenderer.fileTarget(from: url))
        XCTAssertEqual(target.path, "Sources/Auth/AuthMiddleware.swift"); XCTAssertEqual(target.line, 42)
        XCTAssertNotNil(link[.mokaPill])
        // plain-prose path and external URL
        let prose = try XCTUnwrap(attrs("Sources/Auth/Login.swift")[.link] as? URL)
        XCTAssertEqual(MarkdownRenderer.fileTarget(from: prose)?.path, "Sources/Auth/Login.swift")
        XCTAssertEqual((attrs("https://example.com/docs")[.link] as? URL)?.host, "example.com")
        XCTAssertNil(attrs("snake_case_names")[.link], "identifiers are not links")
        XCTAssertFalse(NSFontManager.shared.traits(of: attrs("snake_case_names")[.font] as! NSFont).contains(.italicFontMask))
        // lists: hanging indent, nesting is deeper, numbers keep their markers
        let item = attrs("clear the cookie")[.paragraphStyle] as! NSParagraphStyle
        XCTAssertGreaterThan(item.headIndent, item.firstLineHeadIndent)
        let nested = attrs("nested point")[.paragraphStyle] as! NSParagraphStyle
        XCTAssertGreaterThan(nested.firstLineHeadIndent, item.firstLineHeadIndent)
        XCTAssertTrue(a.string.contains("1.\tadd a test") && a.string.contains("2.\trun the suite"))
        XCTAssertTrue(a.string.contains("•\tclear the cookie") && a.string.contains("◦\tnested"))
        // quote
        XCTAssertNotNil(attrs("Quoted remark")[.mokaQuote])
        // fenced block: panel + syntax colours from the fence language
        let kw = attrs("let"), plain = attrs("answer")
        XCTAssertNotNil(kw[.mokaBlock])
        XCTAssertTrue((kw[.font] as! NSFont).isFixedPitch)
        XCTAssertNotEqual(rgb(kw[.foregroundColor] as! NSColor), rgb(plain[.foregroundColor] as! NSColor), "keyword and identifier are coloured differently")
        XCTAssertNotEqual(rgb(attrs("// done")[.foregroundColor] as! NSColor), rgb(plain[.foregroundColor] as! NSColor), "comments too")
        // fence tags
        XCTAssertEqual(SyntaxPalette.language(forFence: "php"), .php)
        XCTAssertEqual(SyntaxPalette.language(forFence: "unknown"), .plain)
    }

    func testRenderedLinksOpenFilesRelativeToTheWorktree() {
        var opened: (String, Int)?
        let ctx = TranscriptContext(font: .systemFont(ofSize: 14), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular), worktree: "/wt",
                                    queuedUserIDs: [], onOpenFile: { opened = ($0, $1) }, onAnswer: { _, _ in })
        let v = AgentItemView()
        v.configure(.agent(id: UUID(), text: "see `src/a.swift:7`"), context: ctx)
        let s = v.text.attributedStringValue
        let r = (s.string as NSString).range(of: "src/a.swift:7")
        let url = s.attribute(.link, at: r.location, effectiveRange: nil) as! URL
        _ = v.text.delegate?.textView?(v.text, clickedOnLink: url, at: r.location)
        XCTAssertEqual(opened?.0, "/wt/src/a.swift"); XCTAssertEqual(opened?.1, 7)
    }

    // MARK: Files-changed card

    private func editItems(_ n: Int) -> [TranscriptItem] {
        var t = Transcript()
        t.apply(.user(text: "do it", attachments: []))
        for i in 0..<n {
            t.apply(.update(["sessionUpdate": "tool_call", "toolCallId": "t\(i)", "title": "Edit f\(i).swift", "kind": "edit", "status": "completed",
                             "content": [["type": "diff", "path": repo + "/Sources/f\(i).swift", "oldText": "a\n", "newText": "a\nb\nc\n"]]]))
        }
        t.apply(.update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "Done."]]))
        return t.items
    }

    func testTurnEndsWithFilesChangedCard() throws {
        var reviewed = 0
        let t = TranscriptView(context: { TranscriptContext(font: .systemFont(ofSize: 14), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                                            worktree: self.repo, queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in },
                                                            onReview: { reviewed += 1 }) })
        _ = host(t, 900, 700)
        t.update(editItems(6), forceBottom: true, running: true); settle(t)
        XCTAssertTrue(allViews(t).compactMap { $0 as? TurnSummaryView }.isEmpty, "no card while the turn still runs")
        t.update(editItems(6), forceBottom: true, running: false); settle(t)
        let card = try XCTUnwrap(allViews(t).compactMap { $0 as? TurnSummaryView }.first)
        XCTAssertTrue(card.titleText.hasPrefix("6 files changed"), card.titleText)
        XCTAssertEqual(card.rowCount, 4, "collapsed after four")
        XCTAssertEqual(card.showMoreTitle, "Show 2 more")
        card.toggleForTesting(); settle(t)
        XCTAssertEqual(card.rowCount, 6)
        XCTAssertEqual(card.showMoreTitle, "Show less")
        let labels = allViews(card).compactMap { ($0 as? NSTextField)?.stringValue }
        XCTAssertTrue(labels.contains("f0.swift") && labels.contains("+2"), "\(labels)")
        card.reviewButtonForTesting.performClick(nil)
        XCTAssertEqual(reviewed, 1)
        // A single file shows no "Show more".
        t.update(editItems(1), forceBottom: true); settle(t)
        let one = try XCTUnwrap(allViews(t).compactMap { $0 as? TurnSummaryView }.first)
        XCTAssertTrue(one.titleText.hasPrefix("1 file changed"))
        XCTAssertNil(one.showMoreTitle)
    }

    // MARK: Composer

    private func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags, in win: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: win.windowNumber, context: nil,
                         characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: code)!
    }

    func testEnterSendsShiftEnterInsertsNewline() async throws {
        let rec = AgentSessionRecord(title: "chat", profileID: "silent", worktreePath: repo, branch: "main", baseBranch: "main", status: .idle)
        let m = makeManager(seed: [rec], profiles: [try fakeProfile("silent", "basic")])
        let d = SessionDetailView(manager: m, settings: AppSettings())
        let win = host(d, 900, 700)
        d.show(rec.id); settle(d)
        XCTAssertEqual(d.composerPlaceholderText, SessionDetailView.composerPlaceholder)
        let c = d.composerView
        XCTAssertTrue(win.makeFirstResponder(c))
        c.string = "line one"
        c.keyDown(with: key(36, [.shift], in: win))
        XCTAssertEqual(d.composerText, "line one\n", "Shift+Enter inserts a newline and does not send")
        c.insertText("line two", replacementRange: NSRange(location: c.string.count, length: 0))
        XCTAssertEqual(m.transcript(rec.id).items.count, 0)
        c.keyDown(with: key(36, [], in: win))
        XCTAssertEqual(d.composerText, "", "Enter sends")
        try await waitFor("user message") { m.transcript(rec.id).items.contains { if case .user(_, let t, _) = $0 { return t == "line one\nline two" }; return false } }
        try await waitFor("turn done") { !(m.sessions.first?.status.isActive ?? true) }
        // ⌘↩ keeps working.
        c.string = "second"
        c.keyDown(with: key(36, [.command], in: win))
        XCTAssertEqual(d.composerText, "")
        try await waitFor("second user message") { m.transcript(rec.id).items.filter { if case .user = $0 { return true }; return false }.count == 2 }
    }

    // MARK: Session tree and tabs

    func testDraftSurvivesSwitchingSessions() async throws {
        let a = AgentSessionRecord(title: "A", profileID: "silent", worktreePath: repo, branch: "main", baseBranch: "main", status: .idle)
        let b = AgentSessionRecord(title: "B", profileID: "silent", worktreePath: repo, branch: "main", baseBranch: "main", status: .idle)
        let m = makeManager(seed: [a, b], profiles: [try fakeProfile("silent", "basic")])
        let d = SessionDetailView(manager: m, settings: AppSettings())
        let win = host(d, 900, 700)
        d.show(a.id); settle(d)
        XCTAssertTrue(win.makeFirstResponder(d.composerView))
        d.composerView.insertText("half-written thought", replacementRange: NSRange(location: NSNotFound, length: 0))
        d.attach([URL(fileURLWithPath: repo + "/a.php")])
        d.show(b.id)
        XCTAssertEqual(d.composerText, "", "another session starts with its own (empty) composer")
        XCTAssertTrue(d.pendingAttachmentNames.isEmpty)
        d.composerText = "for B"
        d.show(a.id)
        XCTAssertEqual(d.composerText, "half-written thought", "coming back restores the draft")
        XCTAssertEqual(d.pendingAttachmentNames, ["a.php"])
        d.show(b.id)
        XCTAssertEqual(d.composerText, "for B")
        // A second view of the same session (detached window) sees the draft too.
        let other = SessionDetailView(manager: m, settings: AppSettings())
        other.show(a.id)
        XCTAssertEqual(other.composerText, "half-written thought")
        // Sending clears it.
        d.show(a.id)
        d.send()
        XCTAssertNil(m.draft(a.id))
        d.show(b.id); d.show(a.id)
        XCTAssertEqual(d.composerText, "")
    }

    func testSessionInspectorListsChangesAndHides() async throws {
        let m = makeManager(profiles: [try fakeProfile("basic", "basic")])
        let id = try await m.start(title: "Task", prompt: "go", attachments: [], profileID: "basic")
        try await waitFor("done") { m.sessions.first?.status == .doneUnreviewed }
        try await waitFor("review") { !m.pendingFiles(id).isEmpty }
        let i = SessionInspectorView(manager: m)
        _ = host(i, 280, 700)
        var hidden = false, reviewed: String?
        i.onHide = { hidden = true }
        i.onReviewFile = { _, f in reviewed = f.path }
        i.show(id); settle(i)
        XCTAssertEqual(i.sectionTitles, ["Status", "Agent", "Workspace", "Changes"])
        XCTAssertEqual(i.fileNames, ["a.php"])
        let file = try XCTUnwrap(allViews(i).compactMap { $0 as? NSButton }.first { $0.title.contains("a.php") })
        file.performClick(nil)
        XCTAssertEqual(reviewed.map { ($0 as NSString).lastPathComponent }, "a.php")
        let hide = try XCTUnwrap(allViews(i).compactMap { $0 as? ToolbarIconButton }.first)
        hide.performClick(nil)
        XCTAssertTrue(hidden)
    }

    func testTreeColumnsAndExpandedFiles() async throws {
        let m = makeManager(profiles: [try fakeProfile("basic", "basic")])
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        _ = host(panel.listPane, 380, 700)
        let rightHost = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        _ = host(rightHost, 900, 700)
        panel.detailPane.translatesAutoresizingMaskIntoConstraints = false
        rightHost.addSubview(panel.detailPane)
        NSLayoutConstraint.activate([panel.detailPane.leadingAnchor.constraint(equalTo: rightHost.leadingAnchor), panel.detailPane.trailingAnchor.constraint(equalTo: rightHost.trailingAnchor),
                                     panel.detailPane.topAnchor.constraint(equalTo: rightHost.topAnchor), panel.detailPane.bottomAnchor.constraint(equalTo: rightHost.bottomAnchor)])
        let a = try await m.start(title: "First task", prompt: "go", attachments: [], profileID: "basic")
        let b = try await m.start(title: "Second task", prompt: "go", attachments: [], profileID: "basic")
        try await waitFor("both done") { m.sessions.allSatisfy { $0.status == .doneUnreviewed } }
        try await Task.sleep(nanoseconds: 200_000_000)
        settle(panel.listPane)

        panel.select(a); panel.select(b)
        settle(panel.listPane); settle(rightHost)
        XCTAssertEqual(panel.selectedSessionID, b)
        XCTAssertTrue(panel.fileRowNames.isEmpty, "files stay collapsed; the details sidebar lists them")
        // The row's age is its own right-aligned mono label.
        let row = try XCTUnwrap(allViews(panel.listPane).compactMap { $0 as? SessionRowView }.first)
        XCTAssertTrue(row.timeText == "now" || row.timeText.hasSuffix("m"), row.timeText)

        panel.select(a)
        XCTAssertEqual(panel.selectedSessionID, a)
    }

    func testRowColumnsFormatting() {
        XCTAssertEqual(SessionFormat.grouped(1076), "1,076")
        XCTAssertEqual(SessionFormat.grouped(7), "7")
        XCTAssertEqual(SessionFormat.grouped(1234567), "1,234,567")
        XCTAssertEqual(SessionFormat.cost(0.14), "$0.14")
        XCTAssertEqual(SessionFormat.cost(0.004), "$0.004")
        XCTAssertEqual(SessionFormat.relative(Date().addingTimeInterval(-86400 * 40)), "1mo")
        let s = SessionRowView.diffString(DiffStat(added: 1076, removed: 330, files: 4))
        XCTAssertEqual(s.string, "+1,076 −330")
        XCTAssertEqual(s.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TX.added)
        XCTAssertEqual(s.attribute(.foregroundColor, at: s.length - 1, effectiveRange: nil) as? NSColor, TX.deleted)
    }

    // MARK: Continue an outside session in Moka

    func testContinueExternalSessionInMoka() async throws {
        let claudeHome = tempRoot + "/claude"
        let dir = claudeHome + "/" + ExternalSessionScanner.encode(repo)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lines = [
            #"{"type":"user","cwd":"\#(repo)","gitBranch":"main","sessionId":"s1","timestamp":"2026-12-01T10:00:00.000Z","message":{"role":"user","content":"Hello there"}}"#,
            #"{"type":"assistant","cwd":"\#(repo)","sessionId":"s1","timestamp":"2026-12-01T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Hi, how can I help?"}]}}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(toFile: dir + "/s1.jsonl", atomically: true, encoding: .utf8)
        let m = makeManager(profiles: [try fakeProfile("claude", "load")])
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: ExternalSessionScanner(baseDirectory: URL(fileURLWithPath: claudeHome)))
        _ = host(panel.listPane, 380, 700)
        await panel.refreshExternal()
        panel.sources = [.mine, .outside]
        XCTAssertEqual(panel.externalRowTitles, ["Hello there"])
        let ext = try XCTUnwrap(panel.externalSessionsForTesting.first)
        let maybe = await panel.continueExternalSession(ext)
        let id = try XCTUnwrap(maybe)
        XCTAssertEqual(panel.selectedSessionID, id)
        XCTAssertTrue(panel.externalRowTitles.isEmpty, "it leaves the outside list")
        let rec = try XCTUnwrap(m.sessions.first { $0.id == id })
        XCTAssertEqual(rec.agentSessionID, "s1")
        XCTAssertEqual(rec.profileID, "claude")
        XCTAssertTrue(m.isInPlace(rec))
        XCTAssertEqual(m.transcript(id).items.count, 2, "seeded from the CLI transcript")
        try await waitFor("loaded") { m.isLive(id) }
        XCTAssertEqual(m.transcript(id).items.count, 2, "session/load replay is not appended")
        // It now behaves like any Moka session: it answers a new message.
        await m.send(id, prompt: "next", attachments: [])
        try await waitFor("turn done") { m.transcript(id).items.count > 3 && !(m.sessions.first?.status.isActive ?? true) }
        XCTAssertFalse(m.transcript(id).items.contains { if case .error = $0 { return true }; return false })
        // A rescan does not list it again.
        await panel.refreshExternal()
        XCTAssertTrue(panel.externalRowTitles.isEmpty)
    }

    // MARK: Snapshots (MOKA_SNAPSHOT_DIR) with a realistic fixture

    private static let summary = """
    I reviewed the whole service and applied the best-practice updates. Highlights:

    - Implemented global exception handling with `@RestControllerAdvice`, `ErrorResponse` DTO, and custom exceptions (`InsufficientStockException`, `ResourceNotFoundException`).
    - Enhanced domain models and DTOs with validation constraints (`@Valid`, `@NotNull`, `@NotBlank`, `@Min`, `@Email`), separating `Address` and cleaning up JSON property mappings.
    - Refactored service layers (`ProductService`, `CartService`, `OrderService`) to use thread-safe data structures (`ConcurrentHashMap`, `CopyOnWriteArrayList`), fine-grained reentrant locks for atomic stock reservation, and SLF4J logging.
    - Refactored REST controllers to use Spring Security `@AuthenticationPrincipal`, typed `ResponseEntity`, and delegate business validations to service layers. See `src/main/java/com/example/OrderController.java:88` and Sources/GlobalExceptionHandler.java for the entry points.

    ## Verification

    1. Executed `./gradlew check` and `./gradlew test` using the Java 17 toolchain, validating 21 tests covering all endpoints.
    2. Checked the stock reservation path under contention:

    ```java
    public synchronized Reservation reserve(String sku, int qty) {
        int left = stock.merge(sku, -qty, Integer::sum); // atomic
        if (left < 0) throw new InsufficientStockException(sku);
        return new Reservation(sku, qty);
    }
    ```

    > Note: the `CartService` lock ordering is documented in `docs/locking.md`.
    """

    func testRenderSnapshots() async throws {
        guard let out = ProcessInfo.processInfo.environment["MOKA_SNAPSHOT_DIR"] else { return }
        try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        let wt = repo
        func rec(_ title: String, _ status: SessionStatus, profile: String = "claude", ago: TimeInterval, stat: DiffStat? = nil, cost: Double? = nil, unread: Bool = false) -> AgentSessionRecord {
            var r = AgentSessionRecord(title: title, profileID: profile, worktreePath: wt, branch: "main", baseBranch: "main", status: status, unread: unread, diffStat: stat)
            r.lastActivity = Date().addingTimeInterval(-ago); r.costUSD = cost
            return r
        }
        let big = rec("Project Update for Best Practices", .doneUnreviewed, ago: 4 * 86400, stat: DiffStat(added: 1076, removed: 330, files: 14), cost: 0.70, unread: true)
        let sessions = [
            big,
            rec("Review and Fix Bugs", .idle, ago: 86400, stat: DiffStat(added: 13, removed: 0, files: 2), cost: 0.14),
            rec("Planning for services", .idle, ago: 12 * 60, cost: 0.01),
            rec("Tests", .idle, ago: 86400, cost: 0.02),
            rec("$spec-workflow specify save booking drafts", .idle, profile: "codex", ago: 40 * 86400, stat: DiffStat(added: 111, removed: 0, files: 3)),
            rec("Fix flaky checkout test", .working, ago: 30, stat: DiffStat(added: 4, removed: 1, files: 1)),
            rec("Add pagination to the orders endpoint", .needsApproval, ago: 90),
        ]
        func tool(_ id: String, _ title: String, _ kind: String, diff: (String, String?, String)? = nil, text: String? = nil) -> TranscriptEvent {
            var u: [String: Any] = ["sessionUpdate": "tool_call", "toolCallId": id, "title": title, "kind": kind, "status": "completed"]
            if let d = diff { var x: [String: Any] = ["type": "diff", "path": wt + "/" + d.0, "newText": d.2]; if let o = d.1 { x["oldText"] = o }; u["content"] = [x] }
            if let text { u["content"] = [["type": "content", "content": ["type": "text", "text": text]]] }
            return .update(u)
        }
        let src = "src/main/java/com/example/"
        let events: [TranscriptEvent] = [
            .user(text: "Review the project and update it to follow Spring Boot best practices: exception handling, validation, thread safety and tests.", attachments: []),
            .update(["sessionUpdate": "agent_thought_chunk", "content": ["type": "text", "text": "Reading the controllers and services first."]]),
            tool("r1", "Read " + src + "OrderController.java", "read", text: "class OrderController {}"),
            tool("r2", "grep -rn \"synchronized\" src/", "search", text: "src/main/java/com/example/CartService.java:41"),
            tool("e1", "Write " + src + "ErrorResponse.java", "edit", diff: (src + "ErrorResponse.java", nil, (1...24).map { "line \($0)" }.joined(separator: "\n") + "\n")),
            tool("e2", "Write " + src + "InsufficientStockException.java", "edit", diff: (src + "InsufficientStockException.java", nil, "a\nb\nc\nd\ne\nf\ng\n")),
            tool("e3", "Write " + src + "ResourceNotFoundException.java", "edit", diff: (src + "ResourceNotFoundException.java", nil, "a\nb\nc\nd\ne\nf\ng\n")),
            tool("e4", "Write " + src + "GlobalExceptionHandler.java", "edit", diff: (src + "GlobalExceptionHandler.java", nil, (1...109).map { "l\($0)" }.joined(separator: "\n") + "\n")),
            tool("e5", "Edit " + src + "OrderController.java", "edit", diff: (src + "OrderController.java", "a\n", "a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\nm\n")),
            tool("e6", "Edit build.gradle", "edit", diff: ("build.gradle", "plugins {}\n", "plugins {}\ntest { useJUnitPlatform() }\n")),
            tool("b1", "./gradlew test", "execute", text: "BUILD SUCCESSFUL in 12s\n21 tests completed"),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": Self.summary]]),
        ]
        let permission: TranscriptEvent = .permission(id: UUID(), params: ["toolCall": ["toolCallId": "p1", "title": "Run ./gradlew test --tests OrderPagingTest", "kind": "execute", "status": "pending"],
                                                                         "options": [["optionId": "allow", "name": "Allow once", "kind": "allow_once"], ["optionId": "reject", "name": "Reject", "kind": "reject_once"]]])
        let store = SessionStore(directory: URL(fileURLWithPath: storeDir))
        var review = FileReview()
        for (i, (name, kind)) in [("build.gradle", "added"), ("CartController.java", "modified"), ("MainController.java", "modified"), ("OrderController.java", "modified"),
                                  ("ErrorResponse.java", "added"), ("GlobalExceptionHandler.java", "added"), ("Legacy.java", "deleted"), ("Address.java", "added")].enumerated() {
            review.pending[name] = ReviewEntry(path: name, oldPath: nil, kind: kind, base: "x", version: "v\(i)", last: i < 4, warning: nil)
        }
        try store.saveReview(review, big.id)
        let m = makeManager(seed: sessions, transcripts: [big.id: events, sessions[6].id: [.user(text: "Add pagination", attachments: []), permission]],
                            profiles: [try fakeProfile("claude", "silent"), try fakeProfile("codex", "silent")])
        let panel = AgentsPanel(manager: m, settings: AppSettings(), hosted: true, externalScanner: nil)
        panel.listMode = .history
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 2000, height: 1050))
        let left = panel.listPane, right = panel.detailPane
        for v in [left, right] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            left.leadingAnchor.constraint(equalTo: root.leadingAnchor), left.topAnchor.constraint(equalTo: root.topAnchor), left.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            left.widthAnchor.constraint(equalToConstant: 500),
            right.leadingAnchor.constraint(equalTo: left.trailingAnchor), right.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            right.topAnchor.constraint(equalTo: root.topAnchor), right.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        let win = host(root, 2000, 1050)
        panel.select(sessions[4].id); panel.select(sessions[2].id); panel.select(big.id)
        panel.detailView.chipsOverride = (model: "Claude Opus", mode: "Accept edits")
        panel.detailView.refresh()
        func snap(_ name: String, dark: Bool) {
            win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            settle(root); settle(root)
            panel.detailView.transcript.scrollToBottom()
            settle(root)
            guard let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { return }
            root.cacheDisplay(in: root.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "/\(name).png"))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        snap("agents-panel-light", dark: false)
        snap("agents-panel-dark", dark: true)
        // Focused composer with text, scrolled to the top of the transcript (heading, list, pills).
        win.makeFirstResponder(panel.detailView.composerView)
        panel.detailView.composerText = "Also add a regression test for the stock reservation"
        panel.detailView.transcript.scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, panel.detailView.transcript.documentHeight - 1500)))
        settle(root)
        snap("agents-panel-focused-dark", dark: true)
    }

    /// A reply that grows letter by letter must look at every step as if it had been rendered whole.
    func testAGrowingReplyRendersOnlyItsLastBlock() {
        let font = NSFont.systemFont(ofSize: 13), code = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let md = "# Title\n\nFirst **bold** `code` text.\n\n- one\n- two\n  more\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n> quote\n\nFirst **bold** `code` text.\n\nEnd of it"
        let blocks = MarkdownRenderer.BlockCache()
        for n in stride(from: 1, through: md.count, by: 3) {
            let part = String(md.prefix(n))
            XCTAssertEqual(MarkdownRenderer.render(part, font: font, codeFont: code, blocks: blocks).string,
                           MarkdownRenderer.render(part, font: font, codeFont: code).string)
        }
        let whole = MarkdownRenderer.render(md, font: font, codeFont: code, blocks: blocks)
        let plain = MarkdownRenderer.render(md, font: font, codeFont: code)
        for i in 0..<plain.length {
            let a = whole.attributes(at: i, effectiveRange: nil), b = plain.attributes(at: i, effectiveRange: nil)
            XCTAssertEqual(a[.font] as? NSFont, b[.font] as? NSFont)
            XCTAssertEqual(a[.kern] as? CGFloat, b[.kern] as? CGFloat)
            XCTAssertEqual((a[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacingBefore, (b[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacingBefore)
        }
        let before = blocks.rendered
        _ = MarkdownRenderer.render(md + " now", font: font, codeFont: code, blocks: blocks)
        XCTAssertEqual(blocks.rendered, before + 1)
    }
}
