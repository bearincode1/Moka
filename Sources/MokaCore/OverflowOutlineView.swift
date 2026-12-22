import AppKit

/// Single-column outline whose rows stay one line high however narrow its panel gets. The column is kept at least as
/// wide as the widest row, so a narrow panel hides the end of long names under its edge and scrolls sideways to show
/// them, instead of wrapping or truncating them. When every row fits, the column fills the visible width.
///
/// Set `rowContentWidth` to the width a row's cell needs, not counting its indentation; the column is refitted after
/// every reload, expand and collapse, and whenever the panel is resized. Cells should use one-line labels that clip
/// (`lineBreakMode = .byClipping`).
open class OverflowOutlineView: NSOutlineView {
    /// Width of the cell content of a row, without its indentation.
    public var rowContentWidth: ((Int) -> CGFloat)? { didSet { fitColumnToContent() } }
    /// Room left after the widest row.
    public var trailingSlack: CGFloat = 8
    /// Column width the widest row needs, from the last measurement.
    private var contentWidth: CGFloat = 0
    private var observers: [NSObjectProtocol] = []
    private var clipObserver: NSObjectProtocol?
    private var fitScheduled = false

    public override init(frame: NSRect) {
        super.init(frame: frame)
        // The column width is managed here: AppKit's autoresizing would squeeze it back to the visible width.
        columnAutoresizingStyle = .noColumnAutoresizing
        for name in [NSOutlineView.itemDidExpandNotification, NSOutlineView.itemDidCollapseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleFit() }
            })
        }
    }

    public required init?(coder: NSCoder) { fatalError() }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        clipObserver.map(NotificationCenter.default.removeObserver)
    }

    open override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        clipObserver.map(NotificationCenter.default.removeObserver)
        clipObserver = nil
        guard let scroll = enclosingScrollView else { return }
        scroll.hasHorizontalScroller = true
        let clip = scroll.contentView
        clip.postsFrameChangedNotifications = true
        clipObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyColumnWidth() }
        }
        applyColumnWidth()
    }

    open override func reloadData() {
        super.reloadData()
        fitColumnToContent()
    }

    open override func reloadItem(_ item: Any?, reloadChildren: Bool) {
        super.reloadItem(item, reloadChildren: reloadChildren)
        scheduleFit()
    }

    /// Expanding or reloading many items at once (restoring a tree, a checkout) refits once, not per item.
    private func scheduleFit() {
        guard !fitScheduled else { return }
        fitScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            fitScheduled = false
            fitColumnToContent()
        }
    }

    /// Measures the rows again and sizes the column for the widest one.
    public func fitColumnToContent() {
        guard let column = outlineTableColumn ?? tableColumns.first, let measure = rowContentWidth else { return }
        let columnIndex = tableColumns.firstIndex(of: column) ?? 0
        let columnStart = rect(ofColumn: columnIndex).minX
        var widest: CGFloat = 0
        for row in 0..<numberOfRows {
            let indent = frameOfCell(atColumn: columnIndex, row: row).minX - columnStart
            widest = max(widest, indent + measure(row))
        }
        contentWidth = ceil(widest + trailingSlack)
        applyColumnWidth()
    }

    /// The widest row's width, or the visible width when everything fits.
    private func applyColumnWidth() {
        guard rowContentWidth != nil, let column = outlineTableColumn ?? tableColumns.first else { return }
        let visible = (enclosingScrollView?.contentView.bounds.width ?? 0) - intercellSpacing.width
        let width = max(contentWidth, visible.rounded(.down), column.minWidth)
        guard column.width != width else { return }
        column.width = width
        tile()   // resize the outline and its cells now, not on the next pass
    }

    /// Width a one-line label needs for `text`, including the label's own padding.
    public static func labelWidth(_ text: NSAttributedString) -> CGFloat {
        text.length == 0 ? 0 : ceil(text.size().width) + 4
    }
}
