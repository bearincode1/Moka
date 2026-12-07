import AppKit
import XCTest
@testable import IDEmAgents
@testable import IDEmCore

@MainActor
final class SessionRowRoastTests: XCTestCase {
    private func record(_ title: String, _ status: SessionStatus, profile: String = "claude", age: TimeInterval = 120,
                        branch: String = "", unread: Bool = false) -> AgentSessionRecord {
        var r = AgentSessionRecord(title: title, profileID: profile, worktreePath: "/tmp/w", branch: branch, baseBranch: "main", status: status)
        r.lastActivity = Date().addingTimeInterval(-age)
        r.unread = unread
        return r
    }

    @discardableResult
    private func row(_ r: AgentSessionRecord, width: CGFloat = 320, agent: String = "Claude", activity: String? = nil, idleIndex: Int? = nil,
                     expandable: Bool = false, permission: (id: UUID, allow: String?, reject: String?, title: String)? = nil,
                     flowStep: String? = nil) -> SessionRowView {
        let v = SessionRowView()
        v.configure(r, agentName: agent, iconName: "sparkles", permission: permission, expandable: expandable, expanded: false,
                    showsCost: false, flowStep: flowStep, activity: activity, idleIndex: idleIndex)
        let h = SessionRowView.height(roast: v.isRoast, approval: permission != nil && r.status == .needsApproval)
        v.frame = NSRect(x: 0, y: 0, width: width, height: h)
        v.layoutSubtreeIfNeeded()
        return v
    }

    func testWorkingCardShowsThreeLinesWithLiveActivity() {
        RoastTestTheme.with(dark: true, roast: true) {
            let chrome = ChromeTheme.current(for: nil)
            let v = row(record("Fix login", .working), activity: "Editing LoginForm.swift")
            XCTAssertTrue(v.isRoast)
            XCTAssertEqual(v.lineTexts, ["Fix login", "Claude · direct", "Editing LoginForm.swift"])
            XCTAssertEqual(v.timeText, "2m")
            XCTAssertEqual(v.activityTextColor?.usingColorSpace(.sRGB), chrome.enamel(.tangerine).usingColorSpace(.sRGB))
            XCTAssertTrue(v.contentFitsHeight)
            // No activity text known: the coffee label stands in.
            XCTAssertEqual(row(record("Fix login", .working)).lineTexts[2], "Brewing…")
            XCTAssertEqual(row(record("Fix login", .starting)).lineTexts[2], "Grinding…")
        }
    }

    func testWorkingCardPutsTheLoadingIndicatorBeforeTheActivityText() {
        RoastTestTheme.with(dark: true, roast: true) {
            let v = row(record("Fix login", .working))
            XCTAssertEqual(v.spinnerFrame.minX, v.titleAlignmentFrame.minX, accuracy: 0.5, "the indicator starts the third line")
            XCTAssertEqual(v.activityFrame.minX, v.spinnerFrame.maxX + 5, accuracy: 0.5, "the text follows it")
            XCTAssertEqual(v.spinnerFrame.midY, v.activityFrame.midY, accuracy: 1)
            XCTAssertTrue(v.contentFitsHeight)
            // Reused for a session that started working: the indicator shows, in the same place.
            let idle = row(record("Old idea", .idle))
            idle.configure(record("Old idea", .working), agentName: "Claude", iconName: "sparkles", permission: nil, expandable: false,
                           expanded: false, showsCost: false, flowStep: nil, activity: nil, idleIndex: nil)
            idle.layoutSubtreeIfNeeded()
            XCTAssertEqual(idle.activityFrame.minX, idle.spinnerFrame.maxX + 5, accuracy: 0.5)
            XCTAssertFalse(idle.stateIconShown)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let v = row(record("Fix login", .working))
            XCTAssertGreaterThan(v.spinnerFrame.minX, v.titleAlignmentFrame.minX + 20, "outside the roasts the indicator stays at the trailing edge")
        }
    }

    func testCardShowsAStateIconBeforeTheLabel() {
        RoastTestTheme.with(dark: false, roast: true) {
            let chrome = ChromeTheme.current(for: nil)
            let textX = row(record("x", .working)).activityFrame.minX
            for status in [SessionStatus.starting, .doneUnreviewed, .done, .idle] {
                let v = row(record("x", status))
                XCTAssertTrue(v.stateIconShown, "\(status)")
                XCTAssertEqual(v.stateIconFrame.minX, v.titleAlignmentFrame.minX, accuracy: 0.5, "\(status)")
                XCTAssertEqual(v.stateIconFrame.size, NSSize(width: 14, height: 14), "\(status)")
                XCTAssertEqual(v.stateIconFrame.midY, v.activityFrame.midY, accuracy: 1, "\(status)")
                XCTAssertEqual(v.activityFrame.minX, textX, accuracy: 0.5, "\(status): every label starts where Brewing… does")
                XCTAssertEqual(v.stateIconTint?.usingColorSpace(.sRGB), chrome.secondaryText.usingColorSpace(.sRGB), "\(status)")
                XCTAssertFalse(v.loadingIndicatorRunning, "\(status): only a working session animates")
                XCTAssertTrue(v.contentFitsHeight)
            }
            // The cup is the working row's icon; failures and requests keep plain text, in line with the rest.
            XCTAssertFalse(row(record("x", .working)).stateIconShown)
            XCTAssertTrue(row(record("x", .working)).loadingIndicatorRunning)
            for status in [SessionStatus.failed, .needsInput, .needsApproval] {
                let v = row(record("x", status))
                XCTAssertFalse(v.stateIconShown, "\(status)")
                XCTAssertEqual(v.activityFrame.minX, textX, accuracy: 0.5, "\(status)")
            }
        }
        RoastTestTheme.with(dark: false, roast: false) {
            XCTAssertFalse(row(record("x", .idle)).stateIconShown, "no state icons outside the roasts")
            XCTAssertTrue(row(record("x", .starting)).loadingIndicatorRunning, "a starting session still spins there")
        }
    }

    func testStateIconsAreTemplatesForFourStates() {
        for status in [SessionStatus.starting, .doneUnreviewed, .done, .idle] {
            let image = SessionStateIcon.image(for: status)
            XCTAssertNotNil(image, "\(status)")
            XCTAssertEqual(image?.isTemplate, true, "\(status)")
            XCTAssertEqual(image?.size, NSSize(width: 14, height: 14), "\(status)")
        }
        for status in [SessionStatus.working, .failed, .needsInput, .needsApproval] {
            XCTAssertNil(SessionStateIcon.image(for: status), "\(status)")
        }
    }

    func testIdleCardShowsLabelInSecondaryText() {
        RoastTestTheme.with(dark: false, roast: true) {
            let chrome = ChromeTheme.current(for: nil)
            let v = row(record("Old idea", .idle), flowStep: "plan")
            XCTAssertEqual(v.lineTexts, ["Old idea", "Claude · plan", "Resting"])
            XCTAssertEqual(v.activityTextColor?.usingColorSpace(.sRGB), chrome.secondaryText.usingColorSpace(.sRGB))
            XCTAssertEqual(row(record("x", .doneUnreviewed)).lineTexts[2], "Ready to taste")
            XCTAssertEqual(row(record("x", .done)).lineTexts[2], "Served")
            XCTAssertEqual(row(record("x", .failed)).lineTexts[2], "Failed")
        }
    }

    func testFadeByIdleIndex() {
        let f = SessionRowView.fadeAlpha
        for i in 0...2 { XCTAssertEqual(f(.idle, i, false), 1, "idle \(i)") }
        for i in 3...5 { XCTAssertEqual(f(.idle, i, false), 0.62, accuracy: 0.001, "idle \(i)") }
        for i in 6...9 { XCTAssertEqual(f(.idle, i, false), 0.40, accuracy: 0.001, "idle \(i)") }
        XCTAssertEqual(f(.idle, 8, true), 1, "selected never fades")
        XCTAssertEqual(f(.idle, nil, false), 1)
        for s in [SessionStatus.working, .starting, .needsApproval, .needsInput, .doneUnreviewed, .done, .failed] {
            XCTAssertEqual(f(s, 9, false), 1, "\(s) never fades")
        }
        RoastTestTheme.with(dark: true, roast: true) {
            let v = row(record("a", .idle), idleIndex: 4)
            XCTAssertEqual(v.alphaValue, 0.62, accuracy: 0.001)
            v.selected = true
            XCTAssertEqual(v.alphaValue, 1)
            v.selected = false
            XCTAssertEqual(v.alphaValue, 0.62, accuracy: 0.001)
            XCTAssertEqual(row(record("a", .working), idleIndex: 7).alphaValue, 1)
        }
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertEqual(row(record("a", .idle), idleIndex: 7).alphaValue, 1, "no fade outside the roasts")
        }
    }

    func testCardStyle() {
        let sel = SessionRowView.cardStyle(selected: true)
        XCTAssertEqual(sel, .init(radius: 16, paddingV: 10, paddingH: 12, fillsBackground: true, rimWidth: 1))
        let off = SessionRowView.cardStyle(selected: false)
        XCTAssertFalse(off.fillsBackground)
        XCTAssertEqual(off.rimWidth, 0)
        XCTAssertEqual(off.radius, 16)
    }

    func testNonRoastRowKeepsTodaysHeightAndLayout() {
        RoastTestTheme.with(dark: true, roast: false) {
            XCTAssertEqual(SessionRowView.height(roast: false, approval: false), 44)
            XCTAssertEqual(SessionRowView.height(roast: false, approval: true), 92)
            XCTAssertEqual(SessionRowView.baseHeight, 44)
            let v = row(record("Fix login", .working, branch: "agent/fix-login"))
            XCTAssertFalse(v.isRoast)
            XCTAssertEqual(v.lineTexts, ["Fix login", "fix-login"])
            XCTAssertEqual(v.frame.height, 44)
            XCTAssertTrue(v.contentFitsHeight)
            XCTAssertTrue(v.branchIsUnderTitle)
            XCTAssertEqual(v.alphaValue, 1)
        }
    }

    func testThemeFlipRestylesRowBothWays() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let r = record("Fix login", .working, branch: "agent/fix-login")
            let v = row(r)
            XCTAssertEqual(v.lineTexts.count, 3)
            XCTAssertTrue(v.contentFitsHeight)
            // Roast -> plain.
            var s = AppSettings(); s.lightThemeID = BuiltInThemes.lightID; s.darkThemeID = BuiltInThemes.darkID
            ThemeRegistry.shared.apply(settings: s)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            XCTAssertFalse(v.isRoast)
            XCTAssertEqual(v.lineTexts, ["Fix login", "fix-login"])
            v.frame.size.height = SessionRowView.height(roast: false, approval: false)
            v.layoutSubtreeIfNeeded()
            XCTAssertEqual(v.frame.height, 44)
            XCTAssertTrue(v.contentFitsHeight)
            XCTAssertTrue(v.branchIsUnderTitle)
            // Plain -> roast.
            s.lightThemeID = BuiltInThemes.lightRoastID; s.darkThemeID = BuiltInThemes.darkRoastID
            ThemeRegistry.shared.apply(settings: s)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            XCTAssertTrue(v.isRoast)
            v.frame.size.height = SessionRowView.height(roast: true, approval: false)
            v.layoutSubtreeIfNeeded()
            XCTAssertEqual(v.lineTexts, ["Fix login", "Claude · direct", "Brewing…"])
            XCTAssertTrue(v.contentFitsHeight)
        }
    }

    func testLongTitleAtNarrowWidthTruncatesBeforeTime() {
        RoastTestTheme.with(dark: true, roast: true) {
            let long = String(repeating: "Refactor the session card layout ", count: 4).prefix(120)
            var r = record(String(long), .working, age: 7200)
            r.diffStat = DiffStat(added: 1076, removed: 330, files: 4)
            let v = row(r, width: 220, activity: "Reading a very long path/in/the/repository/tree.swift")
            XCTAssertEqual(r.title.count, 120)
            XCTAssertLessThanOrEqual(v.titleFrame.maxX, v.timeFrame.minX + 0.5)
            XCTAssertLessThanOrEqual(v.timeFrame.maxX, v.bounds.maxX)
            XCTAssertTrue(v.contentFitsHeight)
            XCTAssertGreaterThan(v.titleFrame.minX, 40, "title starts after the 28-pt badge")
        }
    }

    func testExpandableChevronAndBadgeDoNotOverlap() throws {
        try RoastTestTheme.with(dark: true, roast: true) {
            let v = row(record("Fix", .doneUnreviewed), expandable: true)
            let chevron = try XCTUnwrap(v.subviews.first { ($0 as? NSButton)?.toolTip == "Show changed files" })
            let badge = try XCTUnwrap(v.subviews.first { $0 is SessionBadgeView } as? SessionBadgeView)
            XCTAssertFalse(chevron.isHidden)
            let alignment = badge.alignmentRect(forFrame: badge.frame)
            XCTAssertEqual(alignment.width, 28, accuracy: 0.5)
            XCTAssertLessThanOrEqual(chevron.frame.maxX, alignment.minX)
            var toggled = false
            v.onToggle = { toggled = true }
            (chevron as? NSButton)?.performClick(nil)
            XCTAssertTrue(toggled)
        }
    }

    func testApprovalRowKeepsAllowDenyAndFits() {
        RoastTestTheme.with(dark: false, roast: true) {
            let id = UUID()
            let v = row(record("Edit", .needsApproval), permission: (id, "a", "r", "Run swift test"))
            XCTAssertEqual(v.frame.height, SessionRowView.roastApprovalHeight)
            XCTAssertEqual(v.lineTexts[2], "Allow: Run swift test")
            XCTAssertTrue(v.contentFitsHeight)
            var answered: String?
            v.onAnswer = { _, o in answered = o }
            let buttons = v.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews).compactMap { $0 as? FlatButton }
            XCTAssertEqual(buttons.count, 2)
            buttons.first?.performClick(nil)
            XCTAssertEqual(answered, "a")
        }
    }

    func testCombinedAccessibilityLabelAndBadgeLabel() throws {
        RoastTestTheme.with(dark: true, roast: true) {
            let v = row(record("Fix login", .working), agent: "Claude")
            XCTAssertEqual(v.accessibilityLabel(), "Fix login, Claude, Brewing…")
            XCTAssertEqual((v.subviews.first { $0 is SessionBadgeView })?.accessibilityLabel(), "claude, Working".replacingOccurrences(of: "claude", with: "Claude"))
        }
    }

    func testBadgeGlowPadDoesNotStealClicks() {
        RoastTestTheme.with(dark: true, roast: true) {
            let holder = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
            let b = SessionBadgeView(provider: "claude", status: .working)
            holder.addSubview(b)
            b.frame.origin = NSPoint(x: 10, y: 10)   // frame is 44 x 44, disc 28 x 28 in its middle
            XCTAssertTrue(b.hitTest(NSPoint(x: 32, y: 32)) === b, "disc centre")
            XCTAssertNil(b.hitTest(NSPoint(x: 11, y: 11)), "glow pad corner")
            XCTAssertNil(b.hitTest(NSPoint(x: 20, y: 20)), "inside the square but outside the disc")
        }
    }

    // MARK: Snapshots

    private func group() -> [(AgentSessionRecord, String?, Int?, Bool)] {
        var needs = record("Allow migration to run", .needsApproval, profile: "codex", age: 30)
        needs.unread = true
        var working = record("Fix login form validation", .working, age: 5)
        working.diffStat = DiffStat(added: 1076, removed: 330, files: 4)
        var out: [(AgentSessionRecord, String?, Int?, Bool)] = [
            (needs, nil, nil, false), (working, "Editing LoginForm.swift", nil, true),
            (record("Ready to review caching", .doneUnreviewed, profile: "copilot", age: 600), nil, nil, false)]
        let titles = ["Spike: websocket reconnect", "Rename telemetry events", "Docs for flows", "Try new diff viewer", "Old CI experiment", "Cleanup scripts", "Archive notes"]
        for (i, t) in titles.enumerated() { out.append((record(t, .idle, profile: ["claude", "codex", "xal", "gemini"][i % 4], age: 3600 * Double(i + 1)), nil, i, false)) }
        return out
    }

    private func snapshot(dark: Bool, width: CGFloat, name: String) {
        RoastTestTheme.with(dark: dark, roast: true) {
            let items = group()
            let heights = items.map { SessionRowView.height(roast: true, approval: $0.0.status == .needsApproval) }
            let stack = ThemedView(); stack.frame = NSRect(x: 0, y: 0, width: width, height: heights.reduce(0, +))
            var y = stack.frame.height
            for (i, item) in items.enumerated() {
                y -= heights[i]
                let hold = PillRowView(frame: NSRect(x: 0, y: y, width: width, height: heights[i]))
                let v = SessionRowView()
                let perm: (id: UUID, allow: String?, reject: String?, title: String)? = item.0.status == .needsApproval ? (UUID(), "a", "r", "Run migrate up") : nil
                v.configure(item.0, agentName: item.0.profileID.capitalized, iconName: "sparkles", permission: perm, expandable: i == 2,
                            flowStep: i == 4 ? "plan" : nil, activity: item.1, idleIndex: item.2)
                v.frame = hold.bounds
                hold.addSubview(v)
                v.autoresizingMask = [.width, .height]; v.translatesAutoresizingMaskIntoConstraints = true
                hold.isSelected = item.3
                stack.addSubview(hold)
            }
            ViewSnapshot.write(stack, size: stack.frame.size, dark: dark, name: name)
        }
    }

    func testWriteSnapshots() {
        snapshot(dark: true, width: 320, name: "cards-dark-roast")
        snapshot(dark: false, width: 320, name: "cards-light-roast")
        snapshot(dark: true, width: 220, name: "cards-narrow-220")
    }

    /// Hovering a card keeps the theme's own faint quiet fill: the alpha is scaled, never replaced (60% brown was the bug).
    func testRoastHoverKeepsTheQuietFill() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let t = ChromeTheme.current(for: nil)
                let fill = PillRowView.hoverFill(t, roast: true)
                XCTAssertEqual(fill.alphaComponent, t.hover.alphaComponent, accuracy: 0.001)
                XCTAssertLessThan(fill.alphaComponent, 0.1)
                XCTAssertLessThan(PillRowView.hoverFill(t, roast: false).alphaComponent, 0.1)
            }
        }
    }
}
