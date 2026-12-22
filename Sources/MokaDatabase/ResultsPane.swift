import AppKit
import MokaCore

/// What is under a console's editor: a tab for each result of the last run, and the Output log.
@MainActor
final class ResultsPane: ThemedView {
    struct Page {
        let grid: ResultsGridView
        var title: String
        /// The statement that gave this result, to load it again.
        var sql: String
        /// The schema it ran in.
        var database: String?
        /// How many rows were asked for.
        var limit = 0
    }
    /// One result of a run.
    struct Found { var title: String; var sql: String; var database: String?; var limit: Int; var result: QueryResult }
    /// There is always one page; before the first run it is empty.
    private(set) var pages: [Page] = []
    let output = OutputView()
    private let strip = FolioTabStrip(titles: ["Results", "Output"])
    private let makeGrid: () -> ResultsGridView
    /// New results are in the grids.
    var onShow: (() -> Void)?
    /// More tabs than this would be unreadable; the Output log still lists every statement.
    static let limit = 12

    init(makeGrid: @escaping () -> ResultsGridView) {
        self.makeGrid = makeGrid
        super.init(frame: .zero)
        strip.translatesAutoresizingMaskIntoConstraints = false
        output.translatesAutoresizingMaskIntoConstraints = false
        output.isHidden = true
        addSubview(strip); addSubview(output)
        pin(output)
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: topAnchor), strip.leadingAnchor.constraint(equalTo: leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        strip.onSelect = { [weak self] i in self?.show(i) }
        add(title: "Results", sql: "")
        show(0)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func pin(_ v: NSView) {
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: strip.bottomAnchor), v.bottomAnchor.constraint(equalTo: bottomAnchor),
            v.leadingAnchor.constraint(equalTo: leadingAnchor), v.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    private func add(title: String, sql: String) {
        let grid = makeGrid()
        grid.translatesAutoresizingMaskIntoConstraints = false
        addSubview(grid)
        pin(grid)
        pages.append(Page(grid: grid, title: title, sql: sql))
    }

    var grids: [ResultsGridView] { pages.map(\.grid) }
    /// The grid on screen, or the first one behind the Output tab.
    var currentGrid: ResultsGridView { pages[min(strip.selectedIndex, pages.count - 1)].grid }
    var showsOutput: Bool { strip.selectedIndex >= pages.count }
    var titlesForTesting: [String] { strip.buttons.map(\.title) }

    private func show(_ i: Int) {
        for (j, p) in pages.enumerated() { p.grid.isHidden = j != i }
        output.isHidden = i < pages.count
    }
    func setLimit(_ limit: Int, of grid: ResultsGridView) {
        if let i = pages.firstIndex(where: { $0.grid === grid }) { pages[i].limit = limit }
    }
    func select(page i: Int) { strip.select(min(i, pages.count - 1), notify: true) }
    func selectOutput() { strip.select(pages.count, notify: true) }

    /// Replaces the results with those of a new run and shows the last one. Grids are reused, so column widths of the same
    /// query survive.
    func show(_ results: [Found]) {
        let shown = results.prefix(Self.limit)
        guard !shown.isEmpty else { return }
        while pages.count > shown.count { pages.removeLast().grid.removeFromSuperview() }
        while pages.count < shown.count { add(title: "", sql: "") }
        for (i, r) in shown.enumerated() {
            pages[i].title = shown.count == 1 ? "Results" : r.title
            pages[i].sql = r.sql
            pages[i].database = r.database
            pages[i].limit = r.limit
            pages[i].grid.tableNameHint = SQLText.tableName(in: r.sql) ?? "table_name"
            pages[i].grid.show(r.result)
        }
        onShow?()
        strip.setTitles(pages.map(\.title) + ["Output"])
        select(page: shown.count - 1)
    }
}
