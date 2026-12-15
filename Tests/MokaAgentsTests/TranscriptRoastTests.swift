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
            sameColour(ChromeTheme.current(for: nil).composer, ChromeTheme.hex(0x1F1B17), "dark roast composer")
        }
        RoastTestTheme.with(dark: false, roast: true) {
            sameColour(ChromeTheme.current(for: nil).composer, ChromeTheme.hex(0xFFFDF9), "light roast composer")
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

    // MARK: Glow maths

    func testGlowRectInsetsEighteenPercentPerSide() {
        let r = SessionDetailView.glowRect(in: NSRect(x: 10, y: 20, width: 1000, height: 80))
        XCTAssertEqual(r.minX, 10 + 180, accuracy: 0.001)
        XCTAssertEqual(r.maxX, 10 + 820, accuracy: 0.001)
        XCTAssertEqual(r.width, 640, accuracy: 0.001)
        XCTAssertEqual(r.midY, 20, accuracy: 0.001, "the band is centred on the composer's bottom edge")
        XCTAssertEqual(SessionDetailView.glowRect(in: NSRect(x: 0, y: 0, width: 500, height: 80)).width, 320, accuracy: 0.001)
    }

    func testGlowGradientUsesTheSixArcColours() {
        XCTAssertEqual(SessionDetailView.glowHex, RoastBackdrop.bands)
        XCTAssertEqual(SessionDetailView.glowHex.count, 6)
        XCTAssertEqual(SessionDetailView.glowOpacity, 0.35, accuracy: 0.0001)
        XCTAssertEqual(SessionDetailView.glowBlur, 10)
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

    func testRoastAttributesPerLineKind() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let s = style()
                XCTAssertNotNil(s.roast)
                let c = s.chrome
                sameColour(s.bulletColor(for: .toolUse), c.enamel(.tangerine), "toolUse bullet")
                sameColour(s.bulletColor(for: .read), c.enamel(.lagoon), "read bullet")
                sameColour(s.bulletColor(for: .edit), c.enamel(.plum), "edit bullet")
                sameColour(s.bulletColor(for: .bash), c.enamel(.meadow), "bash bullet")
                sameColour(s.bulletColor(for: .error), c.enamel(.poppy), "error bullet")
                sameColour(s.bulletColor(for: .thinking), c.secondaryText, "thinking bullet")
                sameColour(s.bulletColor(for: .system), c.secondaryText, "system bullet")
                for kind in [TranscriptStyle.LineKind.toolUse, .read, .edit, .bash, .error] {
                    let a = s.attributes(for: kind)
                    XCTAssertEqual((a[.font] as? NSFont)?.fontName, UI.Font.monoUI(12).fontName, "\(kind) font")
                    XCTAssertEqual((a[.font] as? NSFont)?.pointSize, 12)
                    sameColour(a[.foregroundColor] as? NSColor, c.text, "\(kind) text colour")
                }
                let result = s.attributes(for: .result)
                XCTAssertEqual((result[.font] as? NSFont)?.fontName, UI.Font.monoUI(11).fontName)
                sameColour(result[.foregroundColor] as? NSColor, c.secondaryText, "result colour")
                XCTAssertEqual(s.resultMarker, "└")
                let prose = s.attributes(for: .prose)
                XCTAssertEqual((prose[.font] as? NSFont)?.fontName, UI.Font.ui(14).fontName)
                XCTAssertEqual((prose[.font] as? NSFont)?.pointSize, 14)
                sameColour(prose[.foregroundColor] as? NSColor, c.text, "prose colour")
            }
        }
    }

    func testRoastDiffColoursAreMeadowAndPoppyAtTwelvePercent() {
        RoastTestTheme.with(dark: true, roast: true) {
            let s = style()
            let lines = ToolItemView.diffLines(old: "a\nb\nc", new: "a\nB\nc", font: UI.Font.monoUI(12), style: s)
            XCTAssertEqual(lines.count, 2)
            let del = lines[0].attributes(at: 0, effectiveRange: nil), add = lines[1].attributes(at: 0, effectiveRange: nil)
            sameColour(del[.foregroundColor] as? NSColor, s.chrome.enamel(.poppy), "deleted text")
            sameColour(add[.foregroundColor] as? NSColor, s.chrome.enamel(.meadow), "added text")
            sameColour(del[.backgroundColor] as? NSColor, s.chrome.enamel(.poppy).withAlphaComponent(0.12), "deleted background")
            sameColour(add[.backgroundColor] as? NSColor, s.chrome.enamel(.meadow).withAlphaComponent(0.12), "added background")
        }
    }

    func testNonRoastAttributesAreTodays() {
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: false) {
                let s = style()
                XCTAssertNil(s.roast)
                @MainActor func font(_ k: TranscriptStyle.LineKind) -> NSFont? { s.attributes(for: k)[.font] as? NSFont }
                @MainActor func colour(_ k: TranscriptStyle.LineKind) -> NSColor? { s.attributes(for: k)[.foregroundColor] as? NSColor }
                // Today: tool title 12 regular in TX.secondary; bullet colour TX.secondary (TX.deleted when failed).
                for k in [TranscriptStyle.LineKind.toolUse, .read, .edit, .bash] {
                    XCTAssertEqual(font(k), UI.Font.ui(12), "\(k)")
                    XCTAssertEqual(colour(k), TX.secondary, "\(k)")
                    XCTAssertEqual(s.bulletColor(for: k), TX.secondary, "\(k) bullet")
                }
                XCTAssertEqual(font(.error), UI.Font.ui(12))
                XCTAssertEqual(colour(.error), TX.deleted)
                XCTAssertEqual(s.bulletColor(for: .error), TX.deleted)
                XCTAssertEqual(s.bulletColor(for: .toolUse, pending: true), TX.dim)
                XCTAssertEqual(font(.result), UI.Font.ui(11))
                XCTAssertEqual(colour(.result), TX.dim)
                XCTAssertEqual(s.resultMarker, "⎿")
                XCTAssertEqual(font(.prose), UI.Font.ui(UI.Font.base))
                XCTAssertEqual(colour(.prose), TX.text)
                XCTAssertEqual(s.bulletColor(for: .thinking), TX.dim)
                // Diff lines: today's TX colours and 12 % backgrounds, whatever the caller's style argument.
                let lines = ToolItemView.diffLines(old: "a", new: "b", font: .monospacedSystemFont(ofSize: 12, weight: .regular))
                XCTAssertEqual(lines[0].attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TX.deleted)
                XCTAssertEqual(lines[1].attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, TX.added)
            }
        }
    }

    func testStyleFlipsBetweenRoastAndNonRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            XCTAssertEqual((style().attributes(for: .prose)[.font] as? NSFont)?.pointSize, 14)
            XCTAssertNotNil(style().roast)
            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            XCTAssertNil(style().roast, "flipping to a plain theme drops the roast style")
            XCTAssertEqual(style().attributes(for: .prose)[.font] as? NSFont, UI.Font.ui(UI.Font.base))
            XCTAssertEqual(style().resultMarker, "⎿")
            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            XCTAssertEqual(style().resultMarker, "└", "and back")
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

    func testTranscriptRestylesBothWaysOnThemeChange() {
        RoastTestTheme.with(dark: true, roast: true) {
            let ctx = TranscriptContext(font: .systemFont(ofSize: 13), codeFont: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                        worktree: "", queuedUserIDs: [], onOpenFile: { _, _ in }, onAnswer: { _, _ in })
            let t = TranscriptView(context: { ctx })
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            win.contentView = t; windows.append(win)
            t.update(sampleItems())
            t.layoutSubtreeIfNeeded()
            XCTAssertTrue(t.isRoastRendered)
            XCTAssertEqual(t.toolNameFontsForTesting.first?.pointSize, 12)
            XCTAssertEqual(t.toolNameFontsForTesting.first?.familyName, UI.Font.monoUI(12).familyName)
            XCTAssertTrue(t.resultMarkersForTesting.allSatisfy { $0 == "└" }, "\(t.resultMarkersForTesting)")
            XCTAssertFalse(t.resultMarkersForTesting.isEmpty)

            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            t.layoutSubtreeIfNeeded()
            XCTAssertFalse(t.isRoastRendered, "the transcript re-rendered after the flip")
            XCTAssertEqual(t.toolNameFontsForTesting.first, UI.Font.ui(12, .semibold))
            XCTAssertTrue(t.resultMarkersForTesting.allSatisfy { $0 == "⎿" })

            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            t.layoutSubtreeIfNeeded()
            XCTAssertTrue(t.isRoastRendered, "and back to the roast")
            XCTAssertTrue(t.resultMarkersForTesting.allSatisfy { $0 == "└" })
        }
    }

    // MARK: Detail view

    private func detail(_ items: [TranscriptEvent] = [], status: SessionStatus = .working) -> (SessionDetailView, AgentSessionRecord) {
        let dir = NSTemporaryDirectory() + "roast-detail-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir + "/store", withIntermediateDirectories: true)
        tempDirs.append(dir)
        var rec = AgentSessionRecord(title: "Validate the login email", profileID: "claude", worktreePath: dir, branch: "agent/login-validation",
                                     baseBranch: "main", status: status)
        rec.createdAt = Date().addingTimeInterval(-12 * 60)
        rec.diffStat = DiffStat(added: 14, removed: 3, files: 2)
        let store = SessionStore(directory: URL(fileURLWithPath: dir + "/store"))
        store.save([rec])
        for e in items { store.appendTranscript(e.data(), session: rec.id) }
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
                XCTAssertEqual(d.startingNote, roast ? "Heating up…" : "Starting the agent…")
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
                        XCTAssertEqual(d.bounds.width, width, "the header does not push the view wider (roast \(roast))")
                        XCTAssertEqual(d.shownWorktreeButton === d.worktreeButton, width < 740)
                        XCTAssertEqual(d.shownWorktreeText, current == nil ? "Switch to Worktree" : "Current Worktree")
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

    func testHeaderAndComposerFlipBothWays() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (d, _) = detail()
            settle(d)
            XCTAssertTrue(d.isRoastLayout)
            XCTAssertEqual(d.headerTitleFont.pointSize, 19)
            XCTAssertEqual(d.headerTitleFont.fontName, UI.Font.heading(19).fontName)
            XCTAssertEqual(d.headerSubtitleFont.pointSize, 11)
            XCTAssertEqual(d.headerSubtitleFont.fontName, UI.Font.monoUI(11).fontName)
            XCTAssertEqual(d.headerNote, "Claude Code · Current checkout", "agent, where it works (this record works in the project folder)")
            XCTAssertEqual(d.roastBadgeDiameter, 32)
            XCTAssertFalse(d.glowHidden, "the glow sits behind the composer under a roast")
            XCTAssertTrue(d.roastButtonsShown)
            XCTAssertEqual(d.sendKeyBinding.key, "\r")
            XCTAssertEqual(d.sendKeyBinding.modifiers, .command, "Send is bound to ⌘↵ and shows ⌘↵")
            XCTAssertEqual(d.finishKeyBinding.key, "", "Finish has no key binding, so it shows no shortcut either")
            XCTAssertEqual(d.sendShortcutLabel, "⌘↵")
            XCTAssertNil(d.finishShortcutLabel)
            XCTAssertEqual(d.changesTitle, "Changes  +14 −3")
            XCTAssertEqual(d.composerRadius, 16)
            sameColour(d.composerFillColour, ChromeTheme.hex(0x1F1B17), "composer colour")
            XCTAssertTrue(d.glowIgnoresClicks)

            var s = AppSettings()
            s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            settle(d)
            XCTAssertFalse(d.isRoastLayout)
            XCTAssertEqual(d.headerTitleFont, UI.Font.ui(UI.Font.base, .semibold))
            XCTAssertEqual(d.headerSubtitleFont, UI.Font.ui(UI.Font.caption))
            XCTAssertEqual(d.headerNote, "Claude Code · Current checkout", "the same subtitle in every theme")
            XCTAssertTrue(d.glowHidden, "no glow outside the roasts")
            XCTAssertFalse(d.roastButtonsShown)
            XCTAssertEqual(d.composerRadius, UI.Radius.large)
            XCTAssertEqual(d.sendKeyBinding.key, "")

            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            settle(d)
            XCTAssertTrue(d.isRoastLayout, "and back")
            XCTAssertEqual(d.headerTitleFont.pointSize, 19)
            XCTAssertFalse(d.glowHidden)
        }
    }

    func testNonRoastDetailIsUnchanged() {
        RoastTestTheme.with(dark: false, roast: false) {
            let (d, _) = detail()
            settle(d)
            XCTAssertFalse(d.isRoastLayout)
            XCTAssertEqual(d.headerTitleFont, UI.Font.ui(UI.Font.base, .semibold))
            XCTAssertTrue(d.glowHidden)
            XCTAssertFalse(d.roastButtonsShown)
            XCTAssertEqual(d.roastBadgeDiameter, 32)
            XCTAssertFalse(d.roastBadgeShown)
            XCTAssertEqual(d.composerRadius, UI.Radius.large)
        }
    }

    func testSendAndFinishStillWorkUnderRoast() {
        RoastTestTheme.with(dark: false, roast: true) {
            let (d, rec) = detail(status: .doneUnreviewed)
            settle(d)
            var finished: UUID?, reviewed: UUID?
            d.onFinish = { finished = $0 }
            d.onReview = { reviewed = $0 }
            d.roastFinishButton.performClick(nil)
            d.roastChangesButton.performClick(nil)
            XCTAssertEqual(finished, rec.id)
            XCTAssertEqual(reviewed, rec.id)
            d.composerText = "hello"
            XCTAssertEqual(d.roastSendButton.title, "Send")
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
            _ = d.roastSendButton.performKeyEquivalent(with: ev)
            XCTAssertEqual(sent, [], "composition in progress: ⌘↵ must not send")
            d.composerView.unmarkText()
            _ = d.roastSendButton.performKeyEquivalent(with: ev)
            XCTAssertEqual(sent.count, 1, "no marked text: ⌘↵ sends")
        }
    }

    func testGlowBlurIsCachedAcrossDraws() {
        RoastTestTheme.with(dark: true, roast: true) {
            let (d, _) = detail()
            settle(d)
            d.glow.display()
            let k1 = d.glow.glowCacheKeyForTesting
            XCTAssertNotNil(k1)
            d.glow.needsDisplay = true; d.glow.display()
            XCTAssertEqual(d.glow.glowCacheKeyForTesting, k1)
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
        RoastTestTheme.with(dark: true, roast: false) {
            let c = ChromeTheme.current(for: nil)
            XCTAssertEqual(srgb(resolved(TX.codePill, dark: true)), srgb(c.selected.withAlphaComponent(0.75)),
                           "non-roast chip is unchanged")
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

    func testCommandReturnSendsExactlyOnceUnderRoast() throws {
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
