import AppKit
import XCTest
import MokaCore
@testable import MokaDatabase

/// Selection, order and clipboard of the results grid, without a view.
final class GridModelTests: XCTestCase {
    func testKeyboardMovesAndExtends() {
        var s = GridSelection()
        let size = (rows: 3, cols: 3)
        s.move(rows: 1, cols: 0, extending: false, in: size)
        XCTAssertEqual(s.focus, GridCellID(row: 0, col: 0), "the first key lands on the first cell")
        s.move(rows: 1, cols: 1, extending: false, in: size)
        s.move(rows: 0, cols: 1, extending: true, in: size)
        s.move(rows: 5, cols: 0, extending: true, in: size)
        XCTAssertEqual(s.rows, IndexSet(1...2))
        XCTAssertEqual(s.cols, IndexSet(1...2))
        XCTAssertNil(s.single)
        s.select(GridCellID(row: 0, col: 2))
        s.step(backwards: false, in: size)
        XCTAssertEqual(s.focus, GridCellID(row: 1, col: 0), "Tab goes on in the next row")
        s.clip(to: (rows: 1, cols: 3))
        XCTAssertTrue(s.isEmpty)
    }

    func testSortsNumbersAsNumbersAndNullFirst() {
        let rows: [[String?]] = [["10", "b"], ["9", "a"], [nil, "c"], ["-1.5", "a"], ["10", "a"]]
        var a = RowArrangement()
        a.sort = [GridSort(field: 0, ascending: true)]
        XCTAssertEqual(a.order(rows), [2, 3, 1, 0, 4], "equal values keep their order")
        a.sort = [GridSort(field: 0, ascending: false), GridSort(field: 1, ascending: true)]
        XCTAssertEqual(a.order(rows), [4, 0, 1, 3, 2])
        a.sort = [GridSort(field: 0, ascending: true)]
        XCTAssertEqual(a.order([["9223372036854775807"], ["9223372036854775806"]]), [1, 0], "beyond what a double can tell apart")
    }

    func testFiltersByTextAndByValue() {
        let rows: [[String?]] = [["1", "Ana"], ["2", nil], ["3", "banana"]]
        var a = RowArrangement()
        XCTAssertNil(a.order(rows))
        a.term = "ANA"
        XCTAssertEqual(a.order(rows), [0, 2])
        a.term = ""
        a.values = [.init(field: 1, value: nil)]
        XCTAssertEqual(a.order(rows), [1])
        a.values = [.init(field: 1, value: nil, excludes: true), .init(field: 0, value: "1", excludes: true)]
        XCTAssertEqual(a.order(rows), [2])
    }

    func testColumnLayoutFollowsNames() {
        let ids = ColumnLayout.ids(["id", "name", "id"])
        XCTAssertEqual(ids, ["id", "name", "id#2"])
        var l = ColumnLayout()
        XCTAssertEqual(l.fields(ids), [0, 1, 2])
        l.order = ["name", "id", "gone"]
        XCTAssertEqual(l.fields(["id", "name"]), [1, 0])
        XCTAssertEqual(l.fields(["id", "name", "new"]), [1, 0, 2])
        l.hidden = ["name"]
        XCTAssertEqual(l.fields(["id", "name"]), [0])
    }

    func testDelimitedText() {
        XCTAssertEqual(DelimitedText.parse("a,b\n1,\"x, \"\"y\"\"\nz\"\r\n2,\n", separator: ","), [["a", "b"], ["1", "x, \"y\"\nz"], ["2", ""]])
        XCTAssertEqual(DelimitedText.parse("", separator: ","), [])
        XCTAssertEqual(DelimitedText.separator(of: "a;b;c,d\n1,2,3,4,5"), ";")
    }

    func testPrettyJSONKeepsTokens() {
        XCTAssertEqual(JSONLite.pretty(#"{"a":1.10,"b":[1,"x,\"y"],"c":{},"d":[]}"#),
                       "{\n  \"a\": 1.10,\n  \"b\": [\n    1,\n    \"x,\\\"y\"\n  ],\n  \"c\": {},\n  \"d\": []\n}")
        XCTAssertNil(JSONLite.pretty("{nope"))
    }
}

/// The results grid as the user works with it.
@MainActor
final class DataGridTests: XCTestCase {
    private let columns = [ColumnInfo(name: "id", type: "int", nullable: false, key: "PRI", isAutoIncrement: true),
                           ColumnInfo(name: "name", type: "varchar(20)", nullable: true),
                           ColumnInfo(name: "note", type: "text", nullable: false)]
    private var table: EditableTable { EditableTable(database: "d", table: "t", columns: columns, keyColumns: ["id"]) }
    private let rows: [[String?]] = [["1", "a", "x"], ["2", nil, "y"], ["3", "c", "z"]]
    private var suite: UserDefaults!

    override func setUp() async throws {
        let name = "moka-grid-\(UUID().uuidString)"
        suite = UserDefaults(suiteName: name)
        DatabaseLayout.defaults = suite
        addTeardownBlock { @MainActor in
            DatabaseLayout.defaults = .standard
            UserDefaults().removePersistentDomain(forName: name)
        }
    }

    private func make(editable: Bool = true, rows: [[String?]]? = nil) -> (ResultsGridView, DataGridView, NSWindow) {
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        let w = DBTest.host(grid, in: self)
        grid.tableNameHint = "t"
        grid.show(QueryResult(columns: ["id", "name", "note"], columnTypes: ["int", "varchar", "text"], rows: rows ?? self.rows),
                  editing: editable ? .editable(table) : .none)
        grid.layoutSubtreeIfNeeded()
        grid.dataGridForTesting.focusBody()
        return (grid, grid.dataGridForTesting, w)
    }
    private func press(_ code: UInt16, _ mods: NSEvent.ModifierFlags = [], characters: String = "", in w: NSWindow) {
        w.firstResponder?.keyDown(with: DBTest.key(code, mods, characters: characters))
    }

    func testEnterEditsTheCellTheUserIsOn() throws {
        let (grid, data, w) = make()
        data.select { $0.select(GridCellID(row: 2, col: 1)) }
        press(36, characters: "\r", in: w)
        XCTAssertEqual(data.editing, GridCellID(row: 2, col: 1))
        XCTAssertEqual(data.editorForTesting?.stringValue, "c")
        grid.commitActiveEdit()
        XCTAssertFalse(grid.hasPendingChanges)
    }

    func testTypingReplacesTheCellAndTabGoesOn() throws {
        let (grid, data, w) = make()
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        press(0, characters: "q", in: w)
        let editor = try XCTUnwrap(w.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "q")
        editor.insertText("r", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(grid.model?.display(row: 0, col: 1), .value("qr"))
        XCTAssertEqual(data.selection.focus, GridCellID(row: 0, col: 2))
        XCTAssertTrue(data.bodyHasFocus)
    }

    func testEscapeDropsWhatWasTyped() throws {
        let (grid, data, w) = make()
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        press(0, characters: "q", in: w)
        try XCTUnwrap(w.firstResponder as? NSTextView).doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(grid.hasPendingChanges)
        XCTAssertFalse(data.isEditing)
    }

    func testCopiesOneCellAsItsValueAndARangeInTheChosenFormat() {
        let (grid, data, _) = make()
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        grid.copySelection()
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "a")
        data.select { $0.extend(to: GridCellID(row: 1, col: 2)) }
        grid.copySelection(as: .tsv, header: true)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "name\tnote\na\tx\n\ty")
    }

    func testPastesARangeAndAddsRows() {
        let (grid, data, _) = make()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("p\tq\nr\ts\n", forType: .string)
        data.select { $0.select(GridCellID(row: 2, col: 1)) }
        grid.paste()
        XCTAssertEqual(grid.shownRowsForTesting, [["1", "a", "x"], ["2", "NULL", "y"], ["3", "p", "q"], ["", "r", "s"]])
        XCTAssertEqual(grid.pendingChangeCount, 2)
    }

    func testNullSurvivesCopyAndPasteAndOneValueFillsTheSelection() {
        let (grid, data, _) = make()
        data.select { $0.select(GridCellID(row: 1, col: 1)) }
        grid.copySelection()
        data.select { $0.select(GridCellID(row: 0, col: 1)); $0.extend(to: GridCellID(row: 2, col: 2)) }
        grid.paste()
        XCTAssertEqual(grid.model?.display(row: 0, col: 1), .value(nil))
        XCTAssertEqual(grid.model?.display(row: 2, col: 1), .value(nil))
        XCTAssertEqual(grid.model?.display(row: 0, col: 2), .value("x"), "a column that cannot be NULL is left alone")
        XCTAssertTrue(grid.noteTextForTesting.contains("skipped"))
    }

    func testDuplicateLeavesTheNumberedKeyToTheServer() {
        let (grid, _, _) = make()
        grid.selectRowsForTesting([0, 1])
        XCTAssertTrue(grid.duplicateSelectedRows())
        XCTAssertEqual(grid.model?.statements().map(\.sql), ["INSERT INTO `d`.`t` (`name`, `note`) VALUES ('a', 'x')",
                                                              "INSERT INTO `d`.`t` (`name`, `note`) VALUES (NULL, 'y')"])
    }

    func testHeaderSortsTheLoadedRowsAndEditsStillHitTheRightOne() {
        let (grid, data, _) = make()
        grid.toggleSort(0)
        grid.toggleSort(0)
        XCTAssertEqual(grid.shownRowsForTesting.map { $0[0] }, ["3", "2", "1"])
        XCTAssertEqual(data.sortMark(0)?.ascending, false)
        grid.beginEdit(row: 0, col: 1)
        data.editorForTesting?.stringValue = "changed"
        grid.commitActiveEdit()
        XCTAssertEqual(grid.model?.statements().map(\.sql), ["UPDATE `d`.`t` SET `name` = 'changed' WHERE `id` = 3 LIMIT 1"])
        grid.toggleSort(0)
        XCTAssertEqual(grid.shownRowsForTesting.map { $0[0] }, ["1", "2", "3"])
    }

    func testColumnsStayAsTheUserLeftThem() {
        let (grid, data, _) = make()
        data.moveColumn(0, to: 3)
        data.resizeForTesting(0, to: 333)
        XCTAssertEqual(data.columns.map(\.id), ["name", "note", "id"])
        grid.show(QueryResult(columns: ["id", "name", "note"], rows: rows))
        XCTAssertEqual(data.columns.map(\.id), ["name", "note", "id"], "the same query again")
        let (_, other, _) = make()
        XCTAssertEqual(other.columns.map(\.id), ["name", "note", "id"], "and in another tab or after a restart")
        XCTAssertEqual(other.columns[0].width, 333)
    }

    func testHiddenColumnsAreLeftOutOfTheGridAndOfCopies() throws {
        let (grid, data, _) = make()
        let hide = try XCTUnwrap(grid.menu(forColumn: 1)?.items.first { $0.title == "Hide Column" })
        _ = hide.target?.perform(hide.action, with: hide)
        XCTAssertEqual(data.columns.map(\.id), ["id", "note"])
        grid.copySelection(as: .tsv, header: true)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "id\tnote\n1\tx\n2\ty\n3\tz")
        let columns = try XCTUnwrap(grid.menu(forColumn: 0)?.items.first { $0.title == "Columns" }?.submenu)
        let all = try XCTUnwrap(columns.items.first)
        _ = all.target?.perform(all.action, with: all)
        XCTAssertEqual(data.columns.count, 3)
    }

    func testABigResultIsFilteredInTheBackground() async {
        let many: [[String?]] = (0..<20_000).map { ["\($0)", "n\($0 % 7)", "text"] }
        let (grid, data, _) = make(editable: false, rows: many)
        XCTAssertEqual(data.rowCount, 20_000)
        grid.toggleSort(0); grid.toggleSort(0)
        XCTAssertEqual(grid.shownRowsForTesting.first?[0], "0", "the main thread did not wait for it")
        await grid.waitForArrangementForTesting()
        XCTAssertEqual(grid.shownRowsForTesting.first?[0], "19999")
    }

    func testOnlyTheCellsOnScreenAreAskedFor() {
        let names = (0..<800).map { "c\($0)" }
        let grid = ResultsGridView(frame: NSRect(x: 0, y: 0, width: 700, height: 300))
        DBTest.host(grid, size: NSSize(width: 700, height: 300), in: self)
        grid.show(QueryResult(columns: names, rows: (0..<500).map { r in names.map { "\(r)-\($0)" } }))
        let data = grid.dataGridForTesting
        var asked = 0
        let cell = data.cell
        data.cell = { asked += 1; return cell($0, $1) }
        let body = data.bodyForTesting
        let rep = body.bitmapImageRepForCachingDisplay(in: body.visibleRect)!
        body.cacheDisplay(in: body.visibleRect, to: rep)
        XCTAssertGreaterThan(asked, 0)
        XCTAssertLessThan(asked, 400, "a screenful, not 800 columns a row")
    }

    /// The gutter and the header used to paint over everything beside them.
    func testCellsShowInThePicture() throws {
        let (grid, data, _) = make()
        data.select({ $0.clear() }, reveal: false)
        let rep = try XCTUnwrap(grid.bitmapImageRepForCachingDisplay(in: grid.bounds))
        grid.cacheDisplay(in: grid.bounds, to: rep)
        func colours(_ r: NSRect) -> Int {
            let scale = CGFloat(rep.pixelsWide) / grid.bounds.width
            var seen = Set<String>()
            for x in stride(from: r.minX, to: r.maxX, by: 1) { for y in stride(from: r.minY, to: r.maxY, by: 1) {
                if let c = rep.colorAt(x: Int(x * scale), y: Int(y * scale)) { seen.insert("\(Int(c.redComponent * 255)) \(Int(c.greenComponent * 255))") }
            } }
            return seen.count
        }
        let cells = NSRect(x: data.gutterWidth, y: 32 + DataGridView.headerHeight, width: 200, height: 60)
        XCTAssertGreaterThan(colours(cells), 3, "text and grid lines, not one flat colour")
        XCTAssertGreaterThan(colours(NSRect(x: 60, y: 2, width: 200, height: 28)), 3, "the toolbar above the grid")
    }

    func testLongTextOpensInTheDockedEditor() throws {
        let (grid, data, w) = make(rows: [["1", "line one\nline two", "x"]])
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        press(36, characters: "\r", in: w)
        XCTAssertTrue(grid.valuePaneShownForTesting)
        XCTAssertFalse(data.isEditing)
        let text = grid.valuePaneForTesting.textForTesting
        XCTAssertTrue(w.firstResponder === text)
        XCTAssertEqual(text.string, "line one\nline two")
        text.insertText("new\ntext", replacementRange: NSRange(location: 0, length: (text.string as NSString).length))
        XCTAssertTrue(grid.isEditingCell)
        data.focusBody()
        XCTAssertEqual(grid.model?.display(row: 0, col: 1), .value("new\ntext"))
    }

    func testFormattedJSONInATextColumnIsNotStoredUnlessTyped() {
        let (grid, data, _) = make(rows: [["1", #"{"a":1}"#, "x"]])
        grid.showValuePane(true)
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        XCTAssertEqual(grid.valuePaneForTesting.textForTesting.string, #"{"a":1}"#)
        data.select { $0.select(GridCellID(row: 0, col: 2)) }
        XCTAssertFalse(grid.hasPendingChanges)
    }

    func testReadOnlyResultsShowValuesButTakeNoEdits() {
        let (grid, data, w) = make(editable: false)
        data.select { $0.select(GridCellID(row: 0, col: 1)) }
        press(0, characters: "q", in: w)
        XCTAssertFalse(data.isEditing)
        XCTAssertFalse(grid.valuePaneForTesting.textForTesting.isEditable)
        XCTAssertFalse(grid.menu(forCell: GridCellID(row: 0, col: 1)).items.contains { $0.title == "Set NULL" })
    }

    func testFilterByValueFromTheMenu() throws {
        let (grid, _, _) = make()
        let item = try XCTUnwrap(grid.menu(forCell: GridCellID(row: 0, col: 1)).items.first { $0.title == "Exclude This Value" })
        _ = item.target?.perform(item.action, with: item)
        XCTAssertEqual(grid.shownRowsForTesting.map { $0[0] }, ["2", "3"])
        XCTAssertEqual(grid.countTextForTesting, "2 of 3 rows")
        grid.addRow()
        XCTAssertEqual(grid.shownRowsForTesting.count, 3, "a new row shows whatever the filter says")
    }

    func testCountsWhatIsSelected() {
        let (grid, data, _) = make()
        data.select { $0.selectColumns(0, 0, lastRow: 2) }
        XCTAssertEqual(grid.countTextForTesting, "3 rows · 3 cells · sum 6 · avg 2")
    }
}
