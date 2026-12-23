import AppKit
import XCTest
@testable import MokaAgents
@testable import MokaCore

@MainActor
final class TranscriptRoastTests: XCTestCase {
    private var tempDirs: [String] = []
    private var managers: [SessionManager] = []
    private var windows: [NSWindow] = []

    override func tearDown() async throws {
        for m in managers { m.shutdown() }
        managers = []
        for w in windows { w.orderOut(nil) }
        windows = []
        for d in tempDirs { try? FileManager.default.removeItem(atPath: d) }
        tempDirs = []
    }

    private func srgb(_ c: NSColor) -> [CGFloat] {
        let s = c.usingColorSpace(.sRGB) ?? c
        return [s.redComponent, s.greenComponent, s.blueComponent, s.alphaComponent].map { ($0 * 1000).rounded() / 1000 }
    }
    private func sameColour(_ a: NSColor?, _ b: NSColor, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("\(what): no colour", file: file, line: line) }
        XCTAssertEqual(srgb(a), srgb(b), what, file: file, line: line)
    }
    private func style() -> TranscriptStyle { TranscriptStyle.resolve(for: nil) }

    // MARK: ChromeTheme.composer

    func testComposerColourPerTheme() {
        RoastTestTheme.with(dark: true, roast: true) {
            sameColour(ChromeTheme.current(for: nil).composer, ChromeTheme.hex(0x25211F), "dark roast composer")
        }
        RoastTestTheme.with(dark: false, roast: true) {
            sameColour(ChromeTheme.current(for: nil).composer, ChromeTheme.hex(0xFFFCF4), "light roast composer")
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let c = ChromeTheme.current(for: nil)
            sameColour(c.composer, c.editor, "other themes fall back to the editor background")
        }
        RoastTestTheme.with(dark: false, roast: false) {
            let c = ChromeTheme.current(for: nil)
            sameColour(c.composer, c.editor, "light fallback")
        }
    }

    // MARK: Line kinds

    func testLineKindMapping() {
        let k = TranscriptStyle.lineKind
        XCTAssertEqual(k(.read, .completed), .read)
        XCTAssertEqual(k(.search, .completed), .read)
        XCTAssertEqual(k(.edit, .completed), .edit)
        XCTAssertEqual(k(.delete, .completed), .edit)
        XCTAssertEqual(k(.move, .completed), .edit)
        XCTAssertEqual(k(.execute, .in_progress), .bash)
        XCTAssertEqual(k(.fetch, .completed), .toolUse)
        XCTAssertEqual(k(.other, .pending), .toolUse)
        XCTAssertEqual(k(.switch_mode, .completed), .toolUse)
        XCTAssertEqual(k(.think, .completed), .thinking)
        XCTAssertEqual(k(.edit, .failed), .error, "a failed call is an error whatever its kind")
        XCTAssertEqual(k(.execute, .failed), .error)
    }

    func testFolioAttributesPerLineKind() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = style()
                let c = s.chrome
                sameColour(s.bulletColor(for: .bash), c.meadow, "bash bullet")
                sameColour(s.bulletColor(for: .error), c.poppy, "error bullet")
                for kind in [TranscriptStyle.LineKind.toolUse, .read, .edit, .thinking] {
                    sameColour(s.bulletColor(for: kind), c.secondaryText, "\(kind) bullet")
                }
                sameColour(s.bulletColor(for: .read, pending: true), c.mutedText, "pending bullet")
                for kind in [TranscriptStyle.LineKind.toolUse, .read, .edit, .bash] {
                    let a = s.attributes(for: kind)
                    XCTAssertEqual((a[.font] as? NSFont)?.fontName, UI.Font.ui(13).fontName, "\(kind) font")
                    XCTAssertEqual((a[.font] as? NSFont)?.pointSize, 13)
                    sameColour(a[.foregroundColor] as? NSColor, c.secondaryText, "\(kind) text colour")
                }
                sameColour(s.attributes(for: .error)[.foregroundColor] as? NSColor, c.poppy, "error text")
                let result = s.attributes(for: .result)
                XCTAssertEqual((result[.font] as? NSFont)?.fontName, UI.Font.monoUI(12).fontName)
                sameColour(result[.foregroundColor] as? NSColor, c.mutedText, "result colour")
                XCTAssertEqual(s.resultMarker, "└")
                let prose = s.attributes(for: .prose)
                XCTAssertEqual((prose[.font] as? NSFont)?.fontName, UI.Font.ui(15).fontName)
                XCTAssertEqual((prose[.font] as? NSFont)?.pointSize, 15)
                sameColour(prose[.foregroundColor] as? NSColor, c.text, "prose colour")
                XCTAssertEqual(s.agentNameFont.pointSize, 19)
                XCTAssertEqual(s.agentNameFont.fontName, UI.Font.heading(19).fontName, "the agent's name is in the heading face")
                XCTAssertEqual(s.quoteFont.fontName, UI.Font.heading(17).fontName, "the prompt is quoted in the heading face")
            }
        }
    }

    func testRoastDiffColoursAreMeadowAndPoppyAtTwelvePercent() {
        RoastTestTheme.with(dark: true, roast: true) {
            let s = style()
            let lines = ToolItemView.diffLines(old: "a\nb\nc", new: "a\nB\nc", font: UI.Font.monoUI(12), style: s)
            XCTAssertEqual(lines.count, 2)
            let del = lines[0].attributes(at: 0, effectiveRange: nil), add = lines[1].attributes(at: 0, effectiveRange: nil)
            sameColour(del[.foregroundColor] as? NSColor, s.chrome.poppy, "deleted text")
            sameColour(add[.foregroundColor] as? NSColor, s.chrome.meadow, "added text")
            sameColour(del[.backgroundColor] as? NSColor, s.chrome.poppy.withAlphaComponent(0.12), "deleted background")
            sameColour(add[.backgroundColor] as? NSColor, s.chrome.meadow.withAlphaComponent(0.12), "added background")
        }
    }

    func testAnEditShowsOnlyItsChangedLines() {
        func lines(_ old: String?, _ new: String) -> [String] { ToolItemView.diffLines(old: old, new: new, font: UI.Font.monoUI(12)).map(\.string) }
        XCTAssertEqual(lines("a\nb\nc\nd\ne\n", "A\nb\nc\nd\nE\n"), ["− a", "+ A", "⋯", "− e", "+ E"])
        XCTAssertEqual(lines("a\r\nb\r\n", "a\r\nB\r\n"), ["− b", "+ B"], "Windows line endings")
        XCTAssertEqual(lines("a\nb", "a\nb\n"), [])
        XCTAssertEqual(lines(nil, "a\nb\n"), ["+ a", "+ b"])
        let counts = ToolItemView.counts(old: "a\nb\nc\nd\ne\n", new: "A\nb\nc\nd\n")
        XCTAssertEqual([counts.added, counts.removed], [1, 2])
    }

    /// Every theme renders the same Folio transcript; only the colours change.
    func testEveryThemeSharesTheFolioStyle() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: true, roast: roast) {
                XCTAssertEqual((style().attributes(for: .prose)[.font] as? NSFont)?.pointSize, 15)
                XCTAssertEqual(style().resultMarker, "└")
            }
        }
    }

    // MARK: Transcript view

    private func sampleItems() -> [TranscriptItem] {
        func tool(_ id: String, _ title: String, _ kind: ToolKind, _ status: ToolStatus, text: String = "",
                  diffs: [(path: String, oldText: String?, newText: String)] = []) -> TranscriptItem {
            .tool(ToolCallInfo(id: id, title: title, kind: kind, status: status, diffs: diffs, text: text))
        }
        return [
            .user(id: UUID(), text: "Make the login form validate the email before it submits.", attachments: []),
            .agent(id: UUID(), text: "I'll look at the form first, then add the check. The **validator** lives in `Auth/Validate.swift`."),
            tool("t1", "Read LoginForm.swift", .read, .completed, text: "struct LoginForm: View {\n  var body: some View { … }\n}"),
            tool("t2", "Search validate", .search, .completed, text: "Auth/Validate.swift:12"),
            tool("t3", "Edit LoginForm.swift", .edit, .completed,
                 diffs: [(path: "LoginForm.swift", oldText: "func submit() {\n    send(email)\n}\n",
                          newText: "func submit() {\n    guard isValid(email) else { return }\n    send(email)\n}\n")]),
            tool("t4", "swift test --filter LoginTests", .execute, .completed, text: "Executed 4 tests, with 0 failures"),
            tool("t5", "Fetch https://example.com/spec", .fetch, .in_progress),
            tool("t6", "swift build", .execute, .failed, text: "error: cannot find 'isValid' in scope"),
            .error(id: UUID(), text: "The agent process exited unexpectedly."),
            .agent(id: UUID(), text: "The build failed because `isValid` is not imported. I'll fix that next."),
        ]
    }

    func testTranscriptRestylesOnThemeChange() {
        RoastTestTheme.with(dark: true, roast: true) {
            let ctx = TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                        worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
            let t = TranscriptView(context: { ctx })
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            win.contentView = t; windows.append(win)
            t.update(sampleItems())
            t.layoutSubtreeIfNeeded()
            XCTAssertTrue(t.isRendered)
            XCTAssertEqual(t.toolNameFontsForTesting.first?.pointSize, 13)
            XCTAssertEqual(t.toolNameFontsForTesting.first?.familyName, UI.Font.ui(13).familyName)
            XCTAssertFalse(t.resultMarkersForTesting.isEmpty)
            XCTAssertTrue(t.resultMarkersForTesting.allSatisfy { $0 == "└" }, "\(t.resultMarkersForTesting)")

            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            t.layoutSubtreeIfNeeded()
            XCTAssertTrue(t.isRendered, "the transcript re-rendered after the flip")
            XCTAssertEqual(t.toolNameFontsForTesting.first?.pointSize, 13, "the same type in every theme")
            XCTAssertTrue(t.resultMarkersForTesting.allSatisfy { $0 == "└" })
        }
    }

    // MARK: Detail view

    private func detail(_ items: [TranscriptEvent] = [], status: SessionStatus = .working,
                        limitResetsAt: Date? = nil, undo: TurnUndo? = nil) -> (SessionDetailView, AgentSessionRecord) {
        let dir = NSTemporaryDirectory() + "roast-detail-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir + "/store", withIntermediateDirectories: true)
        tempDirs.append(dir)
        var rec = AgentSessionRecord(title: "Validate the login email", profileID: "claude", worktreePath: dir, branch: "agent/login-validation",
                                     baseBranch: "main", status: status)
        rec.createdAt = Date().addingTimeInterval(-12 * 60)
        rec.diffStat = DiffStat(added: 14, removed: 3, files: 2)
        rec.limitResetsAt = limitResetsAt
        let store = SessionStore(directory: URL(fileURLWithPath: dir + "/store"))
        store.save([rec])
        for e in items { store.appendTranscript(e.data(), session: rec.id) }
        store.saveUndo(SavedUndo(last: undo), rec.id)
        let m = SessionManager(projectRoot: dir, store: store, settings: AppSettings(), projectSettings: ProjectSettings(),
                               profiles: AgentProfile.builtIns)
        managers.append(m)
        let d = SessionDetailView(manager: m, settings: AppSettings())
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = d
        d.frame = NSRect(x: 0, y: 0, width: 760, height: 700)
        windows.append(win)
        d.show(rec.id)
        return (d, rec)
    }

    /// While a session starts with nothing in its transcript, the pot heats in the middle of the conversation.
    func testStartingSessionHeatsThePot() {
        for (dark, roast) in [(true, true), (false, true), (true, false)] {
            RoastTestTheme.with(dark: dark, roast: roast) {
                let (d, rec) = detail([], status: .starting)
                managers.last?.setStatusForTesting(rec.id, .starting)
                d.refresh()
                settle(d)
                XCTAssertTrue(d.startingPot.isAnimating)
                XCTAssertEqual(d.startingPot.variant, .pot)
                XCTAssertEqual(d.startingPot.frame.width, 40)
                XCTAssertEqual(d.startingNote, "Heating up…")
                if roast { ViewSnapshot.write(d, size: d.bounds.size, dark: dark, name: "session-starting-\(dark ? "dark" : "light")-roast") }

                managers.last?.setStatusForTesting(rec.id, .working)
                d.refresh()
                XCTAssertFalse(d.startingPot.isAnimating)
                XCTAssertNil(d.startingNote)
            }
        }
    }

    func testStartingSessionWithMessagesShowsNoPot() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (d, rec) = detail([.user(text: "Validate the login email", attachments: [])], status: .starting)
            managers.last?.setStatusForTesting(rec.id, .starting)
            d.refresh()
            XCTAssertFalse(d.startingPot.isAnimating)
            XCTAssertNil(d.startingNote)
        }
    }

    private func settle(_ v: NSView) {
        for _ in 0..<3 { v.layoutSubtreeIfNeeded(); RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        v.layoutSubtreeIfNeeded()
    }

    /// A narrow conversation (~400pt, a small window or detached panel): the header's buttons must fit it without overlapping, and
    /// Finish moves into the ⋯ menu.
    func testHeaderControlsFitThePanelWidth() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: false, roast: roast) {
                let (d, _) = detail(status: .doneUnreviewed)
                d.onToggleInspector = {}
                d.window?.setContentSize(NSSize(width: 400, height: 700))
                d.frame = NSRect(x: 0, y: 0, width: 400, height: 700)
                settle(d)
                let frames = d.headerFramesForTesting
                for (i, a) in frames.enumerated() {
                    XCTAssertLessThanOrEqual(a.1.maxX, d.bounds.width, "\(a.0) fits the view (roast \(roast))")
                    for b in frames[(i + 1)...] {
                        XCTAssertFalse(a.1.insetBy(dx: 1, dy: 1).intersects(b.1), "\(a.0) overlaps \(b.0) (roast \(roast)): \(a.1) \(b.1)")
                    }
                }
                XCTAssertFalse(frames.contains { $0.0.hasPrefix("Finish") }, "no Finish button in a narrow header")
                XCTAssertTrue(d.moreMenuTitlesForTesting.contains("Finish…"), "Finish is in the ⋯ menu")

                // Wide again: Finish is back in the header.
                d.window?.setContentSize(NSSize(width: 900, height: 700))
                d.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
                settle(d)
                XCTAssertTrue(d.headerFramesForTesting.contains { $0.0.hasPrefix("Finish") })
            }
        }
    }

    /// Switch to Worktree fits the header at every width: its icon in a narrower one, its title in a wide one.
    func testWorktreeButtonFitsTheHeader() {
        for roast in [true, false] {
            RoastTestTheme.with(dark: false, roast: roast) {
                let (d, rec) = detail(status: .doneUnreviewed)
                XCTAssertNil(d.shownWorktreeButton, "no host to switch")
                d.onToggleInspector = {}
                d.onOpenWorktree = { _ in }
                for width in [400, 610, 730, 745, 760, 850] as [CGFloat] {
                    d.window?.setContentSize(NSSize(width: width, height: 700))
                    d.frame = NSRect(x: 0, y: 0, width: width, height: 700)
                    for current in [nil, rec.worktreePath] {
                        d.currentWorktree = current
                        settle(d)
                        XCTAssertEqual(d.bounds.width, width, "the header does not push the view wider (roast \(roast)) at \(width)")
                        if width < SessionDetailView.narrowHeaderWidth {
                            XCTAssertNil(d.shownWorktreeButton, "a narrow header (beside the editor) leaves it to the ⋯ menu")
                        } else {
                            XCTAssertEqual(d.shownWorktreeButton === d.worktreeButton, width < 740, "at \(width)")
                            XCTAssertEqual(d.shownWorktreeText, current == nil ? "Switch to Worktree" : "Current Worktree")
                        }
                        let frames = d.headerFramesForTesting
                        for (i, a) in frames.enumerated() {
                            XCTAssertLessThanOrEqual(a.1.maxX, width, "\(a.0) fits \(width) (roast \(roast))")
                            for b in frames[(i + 1)...] {
                                XCTAssertFalse(a.1.insetBy(dx: 1, dy: 1).intersects(b.1), "\(a.0) overlaps \(b.0) at \(width)")
                            }
                        }
                    }
                    if width == 760 || width == 610 {
                        ViewSnapshot.write(d, size: d.bounds.size, dark: false, name: "session-worktree-\(Int(width))\(roast ? "-roast" : "")")
                    }
                }
            }
        }
    }

    func testHeaderAndComposerAreFolio() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (d, _) = detail()
                settle(d)
                let c = ChromeTheme.current(for: d)
                XCTAssertEqual(d.headerTitleFont.pointSize, 15)
                XCTAssertEqual(d.headerTitleFont.fontName, UI.Font.heading(15).fontName, "\"My brews\" in the heading face")
                XCTAssertEqual(d.headerSubtitleFont.fontName, UI.Font.monoUI(12).fontName)
                XCTAssertEqual(d.headerNote, "Claude Code · Current checkout", "agent, where it works (this record works in the project folder)")
                XCTAssertEqual(d.sendKeyBinding.key, "\r")
                XCTAssertEqual(d.sendKeyBinding.modifiers, .command, "Send is bound to ⌘↵")
                XCTAssertEqual(d.finishKeyBinding.key, "", "Finish has no key binding")
                XCTAssertEqual(d.changesTitle, "Changes  +14 −3")
                XCTAssertEqual(d.composerRadius, UI.Radius.large)
                sameColour(d.composerFillColour, c.document, "the composer is a document card")
                XCTAssertEqual(d.composerPlaceholderForTesting, "Ask a follow-up…")
                XCTAssertTrue(d.agentChipTitle.hasPrefix("Claude Code"), d.agentChipTitle)
            }
        }
    }

    func testSendAndFinishWork() {
        RoastTestTheme.with(dark: false, roast: true) {
            let (d, rec) = detail(status: .doneUnreviewed)
            settle(d)
            var finished: UUID?, reviewed: UUID?
            d.onFinish = { finished = $0 }
            d.onReview = { reviewed = $0 }
            d.finishButton.performClick(nil)
            d.reviewButton.performClick(nil)
            XCTAssertEqual(finished, rec.id)
            XCTAssertEqual(reviewed, rec.id)
        }
    }

    func testCommandReturnDoesNotSendWhileComposingMarkedText() throws {
        try RoastTestTheme.with(dark: false, roast: true) {
            let (d, _) = detail(status: .doneUnreviewed)
            settle(d)
            var sent: [String] = []
            d.onSendForTesting = { sent.append($0) }
            d.composerText = "hello"
            d.composerView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 5, length: 0))
            XCTAssertTrue(d.composerView.hasMarkedText())
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                    windowNumber: d.window?.windowNumber ?? 0, context: nil, characters: "\r",
                                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            _ = d.sendButton.performKeyEquivalent(with: ev)
            XCTAssertEqual(sent, [], "composition in progress: ⌘↵ must not send")
            d.composerView.unmarkText()
            _ = d.sendButton.performKeyEquivalent(with: ev)
            XCTAssertEqual(sent.count, 1, "no marked text: ⌘↵ sends")
        }
    }

    func testCodePillIsReadableInBothRoasts() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let c = ChromeTheme.current(for: nil)
                let pill = resolved(TX.codePill, dark: dark)
                // Composite the chip over the editor surface, then measure against the text colour.
                let a = pill.alphaComponent
                let bg = c.editor.usingColorSpace(.sRGB)!
                func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x * a + y * (1 - a) }
                let flat = NSColor(srgbRed: mix(pill.redComponent, bg.redComponent), green: mix(pill.greenComponent, bg.greenComponent),
                                   blue: mix(pill.blueComponent, bg.blueComponent), alpha: 1)
                XCTAssertGreaterThanOrEqual(ChromeTheme.contrast(c.text, flat), 4.5, "dark=\(dark)")
                XCTAssertLessThan(a, 0.5, "the chip is a faint wash, not an opaque pill")
            }
        }
    }

    /// A dynamic colour resolved under the given appearance. Converting it directly uses the current drawing
    /// appearance, which an earlier test that hosted a window can leave different from `NSApp.appearance`.
    private func resolved(_ color: NSColor, dark: Bool) -> NSColor {
        var out = color
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            out = color.usingColorSpace(.sRGB)!
        }
        return out
    }

    func testCommandReturnSendsExactlyOnce() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let (d, _) = detail(status: .idle)
            var sent: [String] = []
            d.onSendForTesting = { sent.append($0) }
            let win = try XCTUnwrap(d.window)
            win.makeKeyAndOrderFront(nil)
            settle(d)
            XCTAssertTrue(win.makeFirstResponder(d.composerView))
            d.composerText = "hello"
            let ev = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                                    windowNumber: win.windowNumber, context: nil, characters: "\r",
                                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            XCTAssertTrue(win.performKeyEquivalent(with: ev))
            XCTAssertEqual(d.composerText, "", "⌘↵ sent")
            XCTAssertEqual(sent, ["hello"], "exactly one send")
        }
    }

    // MARK: Turns that broke off

    /// A turn a usage limit broke off offers to go on when it resets, for as long as the session stands failed.
    func testALimitOffersToGoOnWhenItResets() throws {
        let events: [TranscriptEvent] = [
            .user(text: "Make the login form validate the email.", attachments: []),
            .note(text: "Overloaded. Trying again (1 of 3)."),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "I'll look at the form first."]]),
            .error(text: "You've hit your 5-hour limit · resets 9:30am"),
        ]
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (d, rec) = detail(events, status: .failed, limitResetsAt: Date().addingTimeInterval(3600))
                settle(d)
                func button(in v: NSView) -> LimitResetView? {
                    v as? LimitResetView ?? v.subviews.lazy.compactMap { button(in: $0) }.first
                }
                let offered = button(in: d.transcript)?.title ?? ""
                XCTAssertTrue(offered.hasPrefix("Go On at "))
                ViewSnapshot.write(d, size: NSSize(width: 760, height: 500), dark: dark, name: "detail-limit-\(dark ? "dark" : "light")")
                button(in: d.transcript)?.tap()
                d.refresh(); settle(d)
                let waiting = managers.last?.sessions.first { $0.id == rec.id }
                XCTAssertEqual(waiting?.status, .starting)
                XCTAssertEqual(offered, "Go On at " + (waiting?.waitsUntil?.formatted(date: .omitted, time: .shortened) ?? "-"),
                               "the button names the time the session then waits for")
                XCTAssertNil(button(in: d.transcript))
                ViewSnapshot.write(d, size: NSSize(width: 760, height: 500), dark: dark, name: "detail-waits-\(dark ? "dark" : "light")")
            }
        }
    }

    // MARK: Undoing a turn

    private func undo(message: Int, undone: Bool = false) -> TurnUndo {
        let mark = FilesMark(tree: "t", head: "h", branch: "refs/heads/main")
        return TurnUndo(message: message, before: mark, after: mark,
                        files: [TurnFile(path: "app/Cart.php", added: 8, removed: 2), TurnFile(path: "composer.lock", added: 40, removed: 12)], undone: undone)
    }

    private func edit(_ path: String) -> TranscriptEvent {
        .update(["sessionUpdate": "tool_call", "toolCallId": path, "title": "Edit \(path)", "kind": "edit", "status": "completed",
                 "content": [["type": "diff", "path": path, "oldText": "a\n", "newText": "a\nb\n"]]])
    }
    private func say(_ text: String) -> TranscriptEvent {
        .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text]])
    }
    private func cards(_ d: SessionDetailView) -> [TurnSummaryView] {
        func all(_ v: NSView) -> [TurnSummaryView] { (v as? TurnSummaryView).map { [$0] } ?? v.subviews.flatMap(all) }
        return all(d.transcript)
    }

    /// The button stands on the turn it undoes, which need not be the last: an answer after it changed no file.
    func testTheTurnThatCanBeUndoneOffersIt() {
        let events: [TranscriptEvent] = [.user(text: "one", attachments: []), edit("a.php"), say("Done."),
                                         .user(text: "two", attachments: []), edit("app/Cart.php"), say("The cart is ready."),
                                         .user(text: "why?", attachments: []), say("Because.")]
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (d, _) = detail(events, status: .doneUnreviewed, undo: undo(message: 2))
                settle(d)
                XCTAssertEqual(cards(d).map(\.undoTitle), [nil, "Undo Turn"])
                XCTAssertEqual(cards(d)[0].reviewButtonForTesting.frame.width, cards(d)[0].frame.width, "Review Changes fills the row")
                XCTAssertTrue(d.moreMenuTitlesForTesting.contains("Undo Last Turn"))
                ViewSnapshot.write(d, size: NSSize(width: 760, height: 620), dark: dark, name: "detail-undo-\(dark ? "dark" : "light")")

                let (redo, _) = detail(events + [.note(text: "Turn undone. 2 files are as they were before it.")], status: .idle,
                                       undo: undo(message: 2, undone: true))
                settle(redo)
                XCTAssertEqual(cards(redo).map(\.undoTitle), [nil, "Redo Turn"])
                XCTAssertTrue(cards(redo)[1].reviewButtonForTesting.isHidden, "nothing of it is left to review")
                XCTAssertTrue(redo.moreMenuTitlesForTesting.contains("Redo Last Turn"))
                ViewSnapshot.write(redo, size: NSSize(width: 760, height: 660), dark: dark, name: "detail-redo-\(dark ? "dark" : "light")")
            }
        }
    }

    /// A turn that changed files with commands only has no edits in its transcript: the files come from the undo.
    func testATurnWithoutEditsInItsTranscriptGetsItsFiles() {
        let events: [TranscriptEvent] = [.user(text: "update the packages", attachments: []), say("Updated.")]
        let (d, _) = detail(events, status: .doneUnreviewed, undo: undo(message: 1))
        settle(d)
        XCTAssertEqual(cards(d).map(\.titleText), ["2 files changed"])
        XCTAssertEqual(cards(d).first?.undoTitle, "Undo Turn")
        let (working, _) = detail(events, status: .doneUnreviewed, undo: undo(message: 1))
        managers.last?.setStatusForTesting(managers.last!.sessions[0].id, .working)
        working.refresh(); settle(working)
        XCTAssertEqual(cards(working).count, 0, "not while the agent works")
    }

    // MARK: Snapshots

    func testDetailSnapshots() {
        let events: [TranscriptEvent] = [
            .user(text: "Make the login form validate the email before it submits.", attachments: []),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text",
                     "text": "I'll look at the form first, then add the check. The **validator** lives in `Auth/Validate.swift`, so I'll reuse it rather than write a second regex."]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Read LoginForm.swift", "kind": "read", "status": "completed"]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t2", "title": "Search isValid", "kind": "search", "status": "completed",
                     "content": [["type": "content", "content": ["type": "text", "text": "Auth/Validate.swift:12"]]]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t3", "title": "Edit LoginForm.swift", "kind": "edit", "status": "completed",
                     "content": [["type": "diff", "path": "LoginForm.swift",
                                  "oldText": "func submit() {\n    send(email)\n}\n",
                                  "newText": "func submit() {\n    guard isValid(email) else { return }\n    send(email.trimmed)\n}\n"]]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t4", "title": "swift test --filter LoginTests", "kind": "execute", "status": "completed",
                     "content": [["type": "content", "content": ["type": "text", "text": "Executed 4 tests, with 0 failures"]]]]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t5", "title": "Fetch https://example.com/spec", "kind": "fetch", "status": "completed"]),
            .update(["sessionUpdate": "tool_call", "toolCallId": "t6", "title": "swift build", "kind": "execute", "status": "failed",
                     "content": [["type": "content", "content": ["type": "text", "text": "error: cannot find 'isValid' in scope"]]]]),
            .error(text: "The agent process exited unexpectedly."),
            .update(["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "The build failed because `isValid` is not imported. I'll fix that next."]]),
        ]
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let (d, _) = detail(events)
                d.transcript.expandForTesting { !$0.diffs.isEmpty || $0.status == .failed }
                d.composerText = "Try the second approach, but keep the old API."
                settle(d)
                XCTAssertGreaterThan(d.transcript.itemCount, 5)
                ViewSnapshot.write(d, size: NSSize(width: 760, height: 700), dark: dark, name: dark ? "detail-dark-roast" : "detail-light-roast")
            }
        }
    }

    // MARK: Project instructions item

    func testInstructionsItemIsCollapsedWithFileCount() {
        let ctx = TranscriptContext(font: .systemFont(ofSize: 14), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                    worktree: "/wt", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
        let v = InstructionsItemView()
        v.configure(.instructions(id: UUID(), text: "BLOCK", files: ["AGENTS.md", ".moka/steering/a.md"]), context: ctx)
        XCTAssertEqual(v.titleText, "Project instructions · 2 files")
        XCTAssertFalse(v.isExpanded)
        v.toggle(); XCTAssertTrue(v.isExpanded); XCTAssertEqual(v.bodyText, "BLOCK")
        v.configure(.instructions(id: UUID(), text: "B", files: ["AGENTS.md"]), context: ctx)
        XCTAssertEqual(v.titleText, "Project instructions · 1 file")
    }
}
