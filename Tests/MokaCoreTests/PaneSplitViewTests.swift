import XCTest
import AppKit
@testable import MokaCore

@MainActor
final class PaneSplitViewTests: XCTestCase {
    private func split(sideBySide: Bool = true, _ position: PaneSplitView.Position, size: NSSize = NSSize(width: 1001, height: 601)) -> PaneSplitView {
        let s = PaneSplitView(sideBySide: sideBySide, position: position)
        s.setPanes(NSView(), NSView())
        s.frame = NSRect(origin: .zero, size: size)
        s.layoutSubtreeIfNeeded()
        return s
    }

    /// A drag of the divider with real mouse events, as the window delivers them.
    private func drag(_ s: PaneSplitView, by delta: CGFloat, clicks: Int = 1) {
        let window = s.window ?? {
            let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.contentView = s
            return w
        }()
        s.layoutSubtreeIfNeeded()
        let d = s.dividerForTesting
        let start = d.convert(NSPoint(x: d.bounds.midX, y: d.bounds.midY), to: nil)
        // Window coordinates grow upwards, the split's own downwards.
        let end = s.sideBySide ? NSPoint(x: start.x + delta, y: start.y) : NSPoint(x: start.x, y: start.y - delta)
        func event(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
        }
        XCTAssertTrue(s.hitTest(s.superview?.convert(start, from: nil) ?? start) === d, "the divider is what the mouse catches")
        d.mouseDown(with: event(.leftMouseDown, start))
        if delta != 0 { d.mouseDragged(with: event(.leftMouseDragged, end)) }
        d.mouseUp(with: event(.leftMouseUp, end))
        s.layoutSubtreeIfNeeded()
    }

    func testDragMovesTheDividerAndItStaysThroughRelayoutAndResize() throws {
        for sideBySide in [true, false] {
            let s = split(sideBySide: sideBySide, .fraction(0.5))
            var moves = 0
            s.onUserMove = { _ in moves += 1 }
            let before = s.firstLength
            drag(s, by: 100)
            XCTAssertEqual(s.firstLength, before + 100, accuracy: 1)
            XCTAssertEqual(moves, 1)
            for _ in 0..<3 { s.needsLayout = true; s.layoutSubtreeIfNeeded() }
            XCTAssertEqual(s.firstLength, before + 100, accuracy: 1, "a relayout does not move it back")
            XCTAssertEqual(sideBySide ? s.first!.frame.width : s.first!.frame.height, before + 100, accuracy: 1)
        }
    }

    func testStackedPanesReachTheirMinimumsByHeight() {
        // The old delegate limited a stacked split by the width, so the lower pane could be dragged out of sight.
        let s = split(sideBySide: false, .fraction(0.5), size: NSSize(width: 1400, height: 601))
        s.minimums = (100, 150)
        drag(s, by: 5000)
        XCTAssertEqual(s.second!.frame.height, 150, accuracy: 1)
        drag(s, by: -5000)
        XCTAssertEqual(s.first!.frame.height, 100, accuracy: 1)
    }

    func testAWindowTooSmallNarrowsThePaneWithoutForgettingItsLength() {
        let s = split(.first(400))
        s.minimums = (100, 300)
        s.setFrameSize(NSSize(width: 501, height: 600)); s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame.width, 200, accuracy: 1)
        s.setFrameSize(NSSize(width: 1001, height: 600)); s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame.width, 400, accuracy: 1)
        XCTAssertEqual(s.position, .first(400))
    }

    func testTheKeptPaneHoldsItsLengthAndAShareStaysAShare() {
        let trailing = split(.second(300)), share = split(.fraction(0.25))
        for s in [trailing, share] { s.setFrameSize(NSSize(width: 2001, height: 600)); s.layoutSubtreeIfNeeded() }
        XCTAssertEqual(trailing.second!.frame.width, 300, accuracy: 1)
        XCTAssertEqual(share.first!.frame.width, 500, accuracy: 1)
    }

    func testBothMinimumsShareAnAreaTooSmallForThem() {
        let s = split(.fraction(0.5), size: NSSize(width: 301, height: 200))
        s.minimums = (400, 200)
        s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame.width, 200, accuracy: 1)
        XCTAssertEqual(s.second!.frame.width, 100, accuracy: 1)
    }

    func testAHiddenPaneLeavesItsRoomAndComesBackAsItWas() {
        let s = split(.first(300))
        s.first!.isHidden = true; s.panesChanged(); s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.second!.frame, s.bounds)
        XCTAssertTrue(s.dividerForTesting.isHidden)
        s.first!.isHidden = false; s.panesChanged(); s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame.width, 300)
        XCTAssertEqual(s.second!.frame.width, 700)
    }

    func testDoubleClickPutsTheDividerBack() {
        let s = split(.fraction(0.5))
        drag(s, by: 150)
        XCTAssertNotEqual(s.position, .fraction(0.5))
        drag(s, by: 0, clicks: 2)
        XCTAssertEqual(s.position, .fraction(0.5))
    }

    func testTheUsersPositionIsKeptByNameAndADoubleClickForgetsIt() throws {
        let suite = "PaneSplitViewTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func make() -> PaneSplitView {
            let s = PaneSplitView(sideBySide: true, position: .first(300), defaults: defaults)
            s.remember(as: "test")
            s.setPanes(NSView(), NSView())
            s.frame = NSRect(x: 0, y: 0, width: 1001, height: 600)
            s.layoutSubtreeIfNeeded()
            return s
        }
        let s = make()
        XCTAssertFalse(s.isUserPlaced)
        drag(s, by: 120)
        XCTAssertEqual(make().first!.frame.width, 420, accuracy: 1, "the next launch opens where the user left it")
        s.setDefaultPosition(.first(200))
        XCTAssertEqual(s.firstLength, 420, accuracy: 1, "a new default does not move a divider the user placed")
        drag(s, by: 0, clicks: 2)
        XCTAssertEqual(s.firstLength, 200)
        XCTAssertEqual(make().first!.frame.width, 300)
        s.setDefaultPosition(.first(250))
        XCTAssertEqual(s.firstLength, 250, "until then it follows the default")
    }

    func testATurningSplitKeepsAPositionForEachDirection() {
        let s = split(.fraction(0.5))
        s.arrange(from: 700, beside: .init(.fraction(0.25), minimums: (100, 100)), stacked: .init(.first(150), minimums: (50, 50)))
        s.layoutSubtreeIfNeeded()
        XCTAssertTrue(s.sideBySide)
        XCTAssertEqual(s.first!.frame.width, 250, accuracy: 1)
        s.setFrameSize(NSSize(width: 500, height: 601)); s.layoutSubtreeIfNeeded()
        XCTAssertFalse(s.sideBySide)
        XCTAssertEqual(s.first!.frame.size, NSSize(width: 500, height: 150))
        drag(s, by: 80)
        XCTAssertEqual(s.first!.frame.height, 230, accuracy: 1)
        s.setFrameSize(NSSize(width: 1001, height: 601)); s.layoutSubtreeIfNeeded()
        XCTAssertTrue(s.sideBySide)
        XCTAssertEqual(s.first!.frame.width, 250, accuracy: 1)
        s.setFrameSize(NSSize(width: 500, height: 601)); s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame.height, 230, accuracy: 1, "turning and coming back keeps the user's height")
    }

    func testAPaneTakenAwayLeavesItsRoom() {
        let s = split(.first(300))
        s.second!.removeFromSuperview()
        s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.first!.frame, s.bounds)
        XCTAssertTrue(s.dividerForTesting.isHidden)
    }

    func testIslandsLeaveAnEmptyGap() {
        let s = split(.first(300))
        s.gap = 9
        s.layoutSubtreeIfNeeded()
        XCTAssertEqual(s.second!.frame.minX - s.first!.frame.maxX, 9)
    }

    func testTheTreeKeepsEachPanesViewAsSplitsComeAndGo() throws {
        let view = PaneTreeView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
        var views: [Int: NSView] = [:]
        view.viewForPane = { id in views[id] ?? { let v = NSView(); views[id] = v; return v }() }
        var tree = PaneTree()
        view.show(tree); view.layoutSubtreeIfNeeded()
        let zero = try XCTUnwrap(views[0])
        XCTAssertEqual(zero.frame.size, view.bounds.size)

        let right = try XCTUnwrap(tree.split(0, at: .right))
        let below = try XCTUnwrap(tree.split(right, at: .bottom))
        view.show(tree); view.layoutSubtreeIfNeeded()
        XCTAssertTrue(views[0] === zero)
        for id in [0, right, below] { XCTAssertTrue(views[id]!.isDescendant(of: view)) }
        XCTAssertEqual(zero.frame.height, 800)
        XCTAssertEqual(views[below]!.frame.height, 400, accuracy: 1)

        tree.setFraction(0.25, at: [])
        view.show(tree); view.layoutSubtreeIfNeeded()
        XCTAssertEqual(zero.frame.width, 250, accuracy: 1)

        tree.remove(0)
        view.show(tree); view.layoutSubtreeIfNeeded()
        XCTAssertFalse(zero.isDescendant(of: view))
        XCTAssertEqual(views[right]!.frame.width, 1000)
        tree.remove(below)
        view.show(tree); view.layoutSubtreeIfNeeded()
        XCTAssertEqual(views[right]!.convert(views[right]!.bounds, to: view), view.bounds)
    }

    /// Tools that don't fit go on to another line, and the row grows by it; a hidden one leaves no hole.
    func testANarrowToolbarMovesItsLastButtonsToAMenu() {
        let tips = ["Refresh", "Rollback", "Pull", "Push", "Fetch"]
        var tools: [NSView] = tips.map { FolioIconButton(symbol: "plus", tip: $0, target: nil, action: nil) }
        tools.insert(FolioGap(8), at: 2)
        let branch = NSTextField(labelWithString: "main")
        let row = ToolbarRow(left: tools, right: [branch], overflows: true)
        row.translatesAutoresizingMaskIntoConstraints = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 100), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(); window.contentView = root
        root.addSubview(row)
        let width = row.widthAnchor.constraint(equalToConstant: 500)
        NSLayoutConstraint.activate([width, row.topAnchor.constraint(equalTo: root.topAnchor), row.leadingAnchor.constraint(equalTo: root.leadingAnchor)])
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.overflowTitles, [])
        XCTAssertFalse(branch.isHiddenOrHasHiddenAncestor)
        width.constant = 130
        for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
        XCTAssertEqual(row.overflowTitles, ["Pull", "Push", "Fetch"], "the separator goes with what follows it")
        XCTAssertTrue(branch.isHiddenOrHasHiddenAncestor)
        for tool in tools where !tool.isHidden { XCTAssertLessThanOrEqual(tool.convert(tool.bounds, to: row).maxX, 130) }
        width.constant = 500
        for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
        XCTAssertEqual(row.overflowTitles, [], "they come back")
        XCTAssertFalse(tools.contains { $0.isHidden })
    }

    func testAFlowRowWrapsAndSkipsHiddenViews() {
        let row = FlowRow(spacing: 6)
        let tools = (0..<4).map { _ in FlatButton(title: "Tool name", style: .secondary, size: .small, target: nil, action: nil) }
        row.setViews(tools)
        let one = tools[0].fittingSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 200), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(); window.contentView = root
        root.addSubview(row)
        let width = row.widthAnchor.constraint(equalToConstant: 800)
        NSLayoutConstraint.activate([width, row.topAnchor.constraint(equalTo: root.topAnchor), row.leadingAnchor.constraint(equalTo: root.leadingAnchor)])
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(row.frame.height, one.height, accuracy: 0.5)
        width.constant = one.width * 2 + 10
        for _ in 0..<3 { root.layoutSubtreeIfNeeded() }
        XCTAssertEqual(row.frame.height, one.height * 2 + 6, accuracy: 0.5)
        XCTAssertEqual(tools[2].frame.origin.x, 0)
        tools[1].isHidden = true
        row.needsLayout = true
        root.layoutSubtreeIfNeeded()
        XCTAssertEqual(tools[2].frame.origin.y, 0, "it moves up into the room of the hidden one")
    }

    // MARK: - Wrapping rows and one-line fields

    func testAWrappingRowCentresAndMovesOnToTheNextLine() {
        func box(_ w: CGFloat, _ h: CGFloat) -> NSView {
            let v = NSView()
            v.widthAnchor.constraint(equalToConstant: w).isActive = true
            v.heightAnchor.constraint(equalToConstant: h).isActive = true
            return v
        }
        let a = box(60, 30), b = box(60, 20), c = box(60, 30)
        let row = FlowRow(spacing: 4)
        row.translatesAutoresizingMaskIntoConstraints = true
        row.setViews([a, b, c])
        row.frame = NSRect(x: 0, y: 0, width: 130, height: 64)
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(b.frame.origin, NSPoint(x: 64, y: 5), "centred next to the taller one")
        XCTAssertEqual(c.frame.origin, NSPoint(x: 0, y: 34))
        XCTAssertEqual(row.intrinsicContentSize.height, 64)
        a.isHidden = true
        row.refresh()
        row.layoutSubtreeIfNeeded()
        XCTAssertEqual(c.frame.origin.x, 64, "back on the first line when there is room")
        XCTAssertEqual(row.intrinsicContentSize.height, 30)
    }

    func testAOneLineFieldTurnsPastedLinesIntoSpaces() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let search = ChromeSearchField(frame: .zero)
        window.contentView!.addSubview(search)
        XCTAssertFalse(search.usesSingleLineMode)
        window.makeFirstResponder(search)
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        editor.insertText("a\nb", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(search.stringValue, "a b")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 3, length: 0))
    }

    func testPlaceholdersFollowTheTheme() {
        for make in [{ ChromeSearchField(frame: .zero) as NSView }, { FieldTextBox(placeholder: "") as NSView }] {
            let view = make()
            let field = (view as? FieldTextBox)?.field ?? view as! NSTextField
            field.placeholderString = "Search"
            var inks: [NSColor?] = []
            for name in [NSAppearance.Name.darkAqua, .aqua] {
                view.appearance = NSAppearance(named: name)
                view.viewDidChangeEffectiveAppearance()
                XCTAssertEqual(field.placeholderAttributedString?.string, "Search")
                inks.append(field.placeholderAttributedString?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            }
            XCTAssertNotEqual(inks[0], inks[1])
        }
    }
}
