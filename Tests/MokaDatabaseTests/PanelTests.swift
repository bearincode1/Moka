import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// The Database tool as a whole: its panes and tabs, what the toolbar acts on, and that nothing is lost by closing.
@MainActor
final class PanelTests: XCTestCase {
    private var a = ConnectionConfig(name: "Alpha", kind: .mysql)
    private var b = ConnectionConfig(name: "Beta", kind: .mysql)
    private var opened: [ScriptedConnection] = []
    private var suite = ""

    override func setUp() async throws {
        suite = "moka-db-tests-\(UUID().uuidString)"
        DatabaseLayout.defaults = UserDefaults(suiteName: suite)!
    }
    override func tearDown() async throws {
        DatabaseLayout.defaults.removePersistentDomain(forName: suite)
        DatabaseLayout.defaults = .standard
        DatabasePrompts.answerForTesting = nil
    }

    private func panel(_ store: ConnectionStore? = nil, size: NSSize = NSSize(width: 1200, height: 700)) -> DatabasePanel {
        let store = store ?? DBTest.store([a, b], in: self)
        let p = DatabasePanel(store: store, projectRoot: nil, settings: AppSettings())
        p.serviceForTesting.connectForTesting = { [weak self] cfg in
            let c = ScriptedConnection(cfg)
            c.databaseNames = ["shop", "crm"]
            self?.opened.append(c)
            return c
        }
        DBTest.host(p, size: size, in: self)
        return p
    }
    private func ids(_ p: DatabasePanel) -> [String] { p.panes.all }
    private func content(_ p: DatabasePanel, _ i: Int) -> ConsoleView { p.contentForTesting(ids(p)[i]) as! ConsoleView }
    private func tab(_ p: DatabasePanel, _ id: String, in pane: Int) -> DraggedConsoleTab { .init(id: id, pane: pane, window: 0) }

    // MARK: Panes

    func testConsolesOfOneConnectionAreToldApart() {
        let p = panel()
        for (c, sql) in [(a, "select 1"), (a, "select 2"), (b, "select 3")] { p.openConsole(connection: c.id, sql: sql) }
        XCTAssertEqual(p.areaForTesting(0)!.tabs.tabs.map(\.title), ["Alpha", "Alpha 2", "Beta"])
        p.closeTab(ids(p)[0])
        XCTAssertEqual(p.areaForTesting(0)!.tabs.tabs.map(\.title), ["Alpha", "Beta"])
    }

    func testDraggingATabToAnEdgeOpensAPaneThere() {
        let p = panel()
        p.openConsole(connection: a.id, sql: "select 1")
        p.openConsole(connection: a.id, sql: "select 2")
        let first = ids(p)[0], second = ids(p)[1]
        XCTAssertTrue(p.drop(tab(p, second, in: 0), on: .edge(.bottom), ofPane: 0))
        XCTAssertEqual(p.panes.tree.panes.count, 2)
        let below = p.panes.panes(showing: second)[0]
        XCTAssertEqual(p.panes.tabs(in: 0), [first])
        p.layoutSubtreeIfNeeded()
        let top = p.areaForTesting(0)!, bottom = p.areaForTesting(below)!
        XCTAssertGreaterThan(bottom.convert(bottom.bounds, to: nil).height, 100)
        XCTAssertEqual(top.convert(top.bounds, to: nil).minX, bottom.convert(bottom.bounds, to: nil).minX, "one above the other")
        // A split inside a split.
        p.openConsole(connection: a.id, sql: "select 3")
        let third = p.panes.current!
        XCTAssertTrue(p.drop(tab(p, third, in: below), on: .edge(.right), ofPane: below))
        XCTAssertEqual(p.panes.tree.panes.count, 3)
        for id in [first, second, third] { XCTAssertNotNil(p.contentForTesting(id)?.window, "every pane shows its tab") }
    }

    func testAPaneClosesWithItsLastTab() {
        let p = panel()
        p.openConsole(connection: a.id, sql: "select 1")
        p.openConsole(connection: a.id, sql: "select 2")
        let first = ids(p)[0], second = ids(p)[1]
        _ = p.drop(tab(p, second, in: 0), on: .edge(.right), ofPane: 0)
        let right = p.panes.panes(showing: second)[0]
        // Dragged into the other pane, its own goes away.
        XCTAssertTrue(p.drop(tab(p, second, in: right), on: .center, ofPane: 0))
        XCTAssertFalse(p.panes.tree.isSplit)
        XCTAssertEqual(p.panes.tabs(in: 0), [first, second])
        // Dropping a pane's only tab on its own edge changes nothing.
        p.closeTab(second)
        XCTAssertFalse(p.drop(tab(p, first, in: 0), on: .edge(.right), ofPane: 0))
        XCTAssertFalse(p.panes.tree.isSplit)
    }

    func testTabsAreReorderedInTheirStrip() {
        let p = panel()
        for i in 1...3 { p.openConsole(connection: a.id, sql: "select \(i)") }
        let before = ids(p)
        XCTAssertTrue(p.drop(tab(p, before[2], in: 0), on: .strip(0), ofPane: 0))
        XCTAssertEqual(ids(p), [before[2], before[0], before[1]])
    }

    func testConsolesShrinkToTheirPane() {
        let p = panel(size: NSSize(width: 760, height: 400))
        p.openConsole(connection: a.id, sql: "select 1")
        p.layoutSubtreeIfNeeded()
        let console = content(p, 0)
        XCTAssertLessThanOrEqual(console.frame.width, 760 - 240)
        p.window?.setContentSize(NSSize(width: 420, height: 400))
        p.layoutSubtreeIfNeeded()
        XCTAssertEqual(p.window?.contentView?.frame.width, 420, "the console must not push the window wider")
        XCTAssertLessThanOrEqual(console.convert(console.bounds, to: nil).maxX, 420)
    }

    func testTheDividersStayWhereTheUserPutThem() {
        let store = DBTest.store([a], in: self)
        let p = panel(store)
        p.layoutSubtreeIfNeeded()
        XCTAssertEqual(p.splitForTesting.firstLength, 240)
        p.splitForTesting.moveDivider(toFirstLength: 330)
        p.splitForTesting.onUserMove?(p.splitForTesting.position)
        p.openConsole(connection: a.id, sql: "select 1")
        p.window?.setContentSize(NSSize(width: 1000, height: 600))
        p.layoutSubtreeIfNeeded()
        XCTAssertEqual(p.splitForTesting.firstLength, 330)
        let console = content(p, 0)
        console.splitForTesting.moveDivider(toFirstLength: 120)
        console.splitForTesting.onUserMove?(console.splitForTesting.position)
        // The next panel opens the same way.
        let next = panel(store)
        next.layoutSubtreeIfNeeded()
        XCTAssertEqual(next.splitForTesting.firstLength, 330)
        next.openConsole(connection: a.id, sql: "select 1")
        XCTAssertEqual(content(next, 0).splitForTesting.position, console.splitForTesting.position)
    }

    func testTabsThatDoNotFitAreReachable() {
        let bar = ConsoleTabBar(frame: NSRect(x: 0, y: 0, width: 300, height: 37))
        let tabs = (0..<8).map { ConsoleTabBar.Tab(id: "\($0)", title: "console_\($0)") }
        bar.show(Array(tabs.prefix(2)), selected: "0")
        bar.layoutSubtreeIfNeeded()
        XCTAssertFalse(bar.overflowShownForTesting)
        bar.show(tabs, selected: "7")
        bar.layoutSubtreeIfNeeded()
        XCTAssertTrue(bar.overflowShownForTesting)
        XCTAssertTrue(bar.visibleRectForTesting.contains(bar.itemForTesting("7")!.frame), "the selected tab is scrolled into view")
    }

    func testThePanesComeBackTheNextTime() async throws {
        let store = DBTest.store([a], in: self)
        let p = panel(store)
        await DBTest.settle()
        p.openConsole(connection: a.id)
        p.openConsole(connection: a.id)
        let names = p.consolesForTesting.map(\.title)
        let second = p.panes.current!
        XCTAssertTrue(p.drop(tab(p, second, in: 0), on: .edge(.right), ofPane: 0))
        await p.shutdown()
        let next = panel(store)
        await DBTest.until { next.openConsoleCountForTesting == 2 }
        XCTAssertEqual(next.consolesForTesting.map(\.title), names)
        XCTAssertEqual(next.panes.tree.panes.count, 2)
    }

    // MARK: Toolbar

    func testNewConsoleUsesTheConnectionSelectedInTheTree() async {
        let p = panel()
        _ = try? await p.serviceForTesting.connection(for: a.id)
        p.treeForTesting.selectConnectionForTesting(b.id)
        p.newConsoleForTesting()
        XCTAssertEqual(p.consolesForTesting.last?.connectionID, b.id)
    }

    func testDisconnectClosesOnlyTheSelectedConnection() async {
        let p = panel()
        _ = try? await p.serviceForTesting.connection(for: a.id)
        _ = try? await p.serviceForTesting.connection(for: b.id)
        p.treeForTesting.selectConnectionForTesting(b.id)
        XCTAssertTrue(p.disconnectButtonForTesting.isEnabled)
        p.disconnectForTesting()
        await DBTest.until { !p.serviceForTesting.isConnected(self.b.id) }
        XCTAssertFalse(p.serviceForTesting.isConnected(b.id))
        XCTAssertTrue(p.serviceForTesting.isConnected(a.id))
        XCTAssertFalse(p.disconnectButtonForTesting.isEnabled)
    }

    func testAConsoleOfADeletedConnectionDoesNotMoveToAnother() async {
        let store = DBTest.store([a, b], in: self)
        let p = panel(store)
        p.openConsole(connection: b.id, sql: "delete from t where id = 1")
        store.remove(id: b.id)
        await DBTest.settle()
        XCTAssertNil(content(p, 0).connectionID)
        content(p, 0).run(script: true)
        XCTAssertEqual(content(p, 0).statusTextForTesting, "Select a connection first.")
    }

    // MARK: Closing

    func testClosingATabWithAnOpenTransactionAsks() async {
        var asked: [String] = []
        var answer = DatabasePrompts.Answer.cancel
        DatabasePrompts.answerForTesting = { asked.append($0.title); return answer }
        let p = panel()
        p.openConsole(connection: a.id, sql: "start transaction; update t set x = 1 where id = 1", run: true)
        let console = content(p, 0), id = ids(p)[0]
        await console.waitForRunForTesting()
        XCTAssertTrue(console.hasOpenTransaction)
        p.closeTab(id)
        await DBTest.until { !asked.isEmpty }
        await DBTest.settle()
        XCTAssertEqual(asked, ["Commit the open transaction?"])
        XCTAssertEqual(p.openConsoleCountForTesting, 1, "Cancel keeps the tab")
        answer = .alternate
        p.closeTab(id)
        await DBTest.until { p.openConsoleCountForTesting == 0 }
        XCTAssertEqual(p.openConsoleCountForTesting, 0)
        XCTAssertTrue(opened.contains { $0.executed.last == "ROLLBACK" })
    }

    func testClosingATabWithPendingEditsAsks() async {
        var answer = DatabasePrompts.Answer.cancel
        DatabasePrompts.answerForTesting = { _ in answer }
        let p = panel()
        p.openConsole(connection: a.id, sql: "select 1")
        let grid = content(p, 0).gridForTesting
        grid.show(QueryResult(columns: ["id", "name"], rows: [["1", "x"]]), editing: .editable(
            EditableTable(database: "shop", table: "t", columns: [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI"), ColumnInfo(name: "name", type: "text", nullable: true, key: nil)], keyColumns: ["id"])))
        grid.setPendingForTesting(row: 0, col: 1, to: .text("y"))
        XCTAssertFalse(p.confirmClose(), "closing the window asks too")
        p.closeTab(ids(p)[0])
        await DBTest.settle()
        XCTAssertEqual(p.openConsoleCountForTesting, 1)
        answer = .confirm
        XCTAssertTrue(p.confirmClose())
        p.closeTab(ids(p)[0])
        await DBTest.until { p.openConsoleCountForTesting == 0 }
        XCTAssertEqual(p.openConsoleCountForTesting, 0)
    }

    func testAScratchConsoleIsSavedOnceTheUserEditsIt() {
        let store = DBTest.store([a], in: self)
        let p = panel(store)
        p.openConsole(connection: a.id, sql: "select 1")
        XCTAssertTrue(store.consoleFiles.list(connection: a.id).isEmpty, "a generated query is not kept as it is")
        let tv = content(p, 0).sqlTextViewForTesting
        tv.insertText("select 2;\n", replacementRange: NSRange(location: 0, length: 0))
        p.saveConsoles()
        let saved = store.consoleFiles.list(connection: a.id)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first.map(store.consoleFiles.read), "select 2;\nselect 1")
    }

    func testTheSameConsoleInTwoPlacesShowsWhatWasTypedLast() throws {
        let store = DBTest.store([a], in: self)
        let file = try XCTUnwrap(store.consoleFiles.create(connection: a.id, database: nil))
        let dock = panel(store), window = panel(store)
        dock.openConsoleFile(file); window.openConsoleFile(file)
        content(dock, 0).sqlTextViewForTesting.insertText("select 1", replacementRange: NSRange(location: 0, length: 0))
        dock.saveConsoles()
        XCTAssertEqual(content(window, 0).sqlText, "select 1")
        content(window, 0).sqlTextViewForTesting.insertText("; select 2", replacementRange: NSRange(location: 8, length: 0))
        window.saveConsoles()
        dock.saveConsoles()
        XCTAssertEqual(content(dock, 0).sqlText, "select 1; select 2")
        XCTAssertEqual(store.consoleFiles.read(file), "select 1; select 2")
    }

    func testSavingDoesNotWaitForTheDelay() {
        let store = DBTest.store([a], in: self)
        let p = panel(store)
        p.openConsole(connection: a.id)
        content(p, 0).sqlTextViewForTesting.insertText("select 9", replacementRange: NSRange(location: 0, length: 0))
        p.saveConsoles()
        XCTAssertEqual(store.consoleFiles.list(connection: a.id).first.map(store.consoleFiles.read), "select 9")
    }
}

final class TabDropTargetTests: XCTestCase {
    func testTheOuterQuarterIsAnEdge() {
        let size = NSSize(width: 400, height: 200)
        XCTAssertEqual(TabDropTarget.inContent(NSPoint(x: 200, y: 100), size: size), .center)
        XCTAssertEqual(TabDropTarget.inContent(NSPoint(x: 20, y: 100), size: size), .edge(.left))
        XCTAssertEqual(TabDropTarget.inContent(NSPoint(x: 390, y: 100), size: size), .edge(.right))
        XCTAssertEqual(TabDropTarget.inContent(NSPoint(x: 200, y: 10), size: size), .edge(.top))
        XCTAssertEqual(TabDropTarget.inContent(NSPoint(x: 200, y: 190), size: size), .edge(.bottom))
    }

    func testTheDraggedTabTravelsOnThePasteboard() {
        let pb = NSPasteboard(name: .init("moka-test-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let tab = DraggedConsoleTab(id: "x", pane: 3, window: 12)
        pb.clearContents()
        pb.writeObjects([tab.pasteboardItem])
        XCTAssertEqual(DraggedConsoleTab(pb), tab)
    }
}

/// One tunnel serves every session to the same server through the same jump host.
final class TunnelPoolTests: XCTestCase {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var _opened = 0, _closed = 0, _running = true
        var opened: Int { lock.withLock { _opened } }
        var closed: Int { lock.withLock { _closed } }
        var running: Bool { get { lock.withLock { _running } } set { lock.withLock { _running = newValue } } }
        func open() -> Int { lock.withLock { _opened += 1; _running = true; return _opened } }
        func close() { lock.withLock { _closed += 1 } }
    }

    private func pool(_ log: Log) -> TunnelPool {
        TunnelPool { _ in
            let n = log.open()
            try await Task.sleep(nanoseconds: 5_000_000)
            return .init(localPort: 40_000 + n, isRunning: { log.running }, close: { log.close() })
        }
    }
    private let key = TunnelPool.Key(ssh: SSHTunnelConfig(host: "jump", user: "me"), host: "db", port: 3306)

    func testSessionsShareATunnelUntilTheLastOneCloses() async throws {
        let log = Log(), pool = pool(log), key = key
        async let first = pool.lease(key)
        async let second = pool.lease(key)
        let (a, b) = try await (first, second)
        XCTAssertEqual(log.opened, 1)
        XCTAssertEqual(a.localPort, b.localPort)
        a.close(); a.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(log.closed, 0, "the other session still uses it")
        b.close()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(log.closed, 1)
        let c = try await pool.lease(key)
        XCTAssertEqual(c.localPort, 40_002)
    }

    func testATunnelThatDiedIsOpenedAgain() async throws {
        let log = Log(), pool = pool(log)
        let a = try await pool.lease(key)
        log.running = false
        let b = try await pool.lease(key)
        XCTAssertNotEqual(a.localPort, b.localPort)
    }
}
