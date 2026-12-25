import Foundation

/// The tabs of an area that can be divided into panes: which pane holds which tabs, in what order, and what each shows.
/// A tab (a file's path, a console's id) can be open in several panes at once. A pane never stays empty beside
/// another: closing or moving its last tab closes the pane. Pure data; the views follow it.
public struct PaneTabs: Codable, Equatable, Sendable {
    public private(set) var tree = PaneTree()
    /// The pane the user works in.
    public private(set) var focused = 0
    private var order: [Int: [String]] = [:]
    private var shown: [Int: String] = [:]

    public init() {}

    public func tabs(in pane: Int) -> [String] { order[pane] ?? [] }
    public func selected(in pane: Int) -> String? { shown[pane] ?? order[pane]?.first }
    public var current: String? { selected(in: focused) }
    public func panes(showing tab: String) -> [Int] { tree.panes.filter { tabs(in: $0).contains(tab) } }
    public func isOpen(_ tab: String) -> Bool { !panes(showing: tab).isEmpty }
    /// Every open tab once, in reading order.
    public var all: [String] {
        var seen = Set<String>()
        return tree.panes.flatMap(tabs(in:)).filter { seen.insert($0).inserted }
    }

    // MARK: Opening and choosing

    /// Adds `tab` after the pane's selected one (the focused pane unless given). Nothing is added where it already is.
    public mutating func open(_ tab: String, in pane: Int? = nil, select: Bool = true) {
        let pane = pane.flatMap { tree.contains($0) ? $0 : nil } ?? focused
        if !tabs(in: pane).contains(tab) {
            let at = shown[pane].flatMap { tabs(in: pane).firstIndex(of: $0) }.map { $0 + 1 } ?? tabs(in: pane).count
            order[pane, default: []].insert(tab, at: at)
        }
        if select { self.select(tab, in: pane) } else if shown[pane] == nil { shown[pane] = tab }
    }

    /// Shows `tab` in `pane` and moves the focus there.
    public mutating func select(_ tab: String, in pane: Int) {
        guard tabs(in: pane).contains(tab) else { return }
        shown[pane] = tab
        focused = pane
    }

    /// Shows `tab` where it is open, in the focused pane if that has it; opens it there when it is nowhere.
    public mutating func reveal(_ tab: String) {
        let holders = panes(showing: tab)
        guard let pane = holders.contains(focused) ? focused : holders.first else { return open(tab) }
        select(tab, in: pane)
    }

    public mutating func focus(_ pane: Int) { if tree.contains(pane) { focused = pane } }

    // MARK: Closing

    /// Closes `tab` in one pane. The tab after it takes its place, or the one before it.
    public mutating func close(_ tab: String, in pane: Int) {
        guard let i = tabs(in: pane).firstIndex(of: tab) else { return }
        order[pane]?.remove(at: i)
        let left = tabs(in: pane)
        if shown[pane] == tab { shown[pane] = left.isEmpty ? nil : left[min(i, left.count - 1)] }
        dropIfEmpty(pane)
    }

    /// Closes `tab` in every pane.
    public mutating func close(_ tab: String) { for pane in panes(showing: tab) { close(tab, in: pane) } }

    /// Closes the tabs not in `open` (files that are gone when a saved state comes back).
    public mutating func keep(only open: Set<String>) { for tab in all where !open.contains(tab) { close(tab) } }

    private mutating func dropIfEmpty(_ pane: Int) {
        guard tabs(in: pane).isEmpty, let heir = tree.remove(pane) else { return }
        order[pane] = nil
        shown[pane] = nil
        if focused == pane { focused = heir }
    }

    // MARK: Splitting and moving

    /// Opens a new pane beside `pane` with `tab` in it, and focuses it. With `move` the tab leaves `pane`, unless it is
    /// the only one there: the pane would vanish and nothing would be split, so it is shown in both.
    @discardableResult
    public mutating func split(_ pane: Int, at edge: PaneTree.Edge, with tab: String, move: Bool) -> Int? {
        guard let new = tree.split(pane, at: edge) else { return nil }
        order[new] = [tab]
        shown[new] = tab
        if move, tabs(in: pane).count > 1 { close(tab, in: pane) }
        focused = new
        return new
    }

    /// Moves `tab` to another pane, or to another place in its own strip (`index` counts the tabs as they are now).
    public mutating func move(_ tab: String, from: Int, to: Int, at index: Int? = nil) {
        guard let old = tabs(in: from).firstIndex(of: tab), tree.contains(to) else { return }
        if from == to {
            guard let index else { return }
            var strip = tabs(in: from)
            strip.remove(at: old)
            strip.insert(tab, at: min(max(index > old ? index - 1 : index, 0), strip.count))
            order[from] = strip
            return select(tab, in: from)
        }
        if !tabs(in: to).contains(tab) {
            var strip = tabs(in: to)
            strip.insert(tab, at: min(max(index ?? strip.count, 0), strip.count))
            order[to] = strip
        }
        close(tab, in: from)
        select(tab, in: to)
    }

    /// A file with another name keeps its place.
    public mutating func rename(_ tab: String, to new: String) {
        guard tab != new else { return }
        close(new)
        for pane in panes(showing: tab) { order[pane] = tabs(in: pane).map { $0 == tab ? new : $0 } }
        for (pane, t) in shown where t == tab { shown[pane] = new }
    }

    /// Brings every tab into one pane, keeping the tab in front.
    public mutating func unsplit() {
        guard tree.isSplit else { return }
        let front = current, everything = all
        tree = PaneTree(root: .pane(focused))
        order = [focused: everything]
        shown = [:]
        shown[focused] = front
    }

    public mutating func rotateSplit() { tree.rotateSplit(holding: focused) }
    public mutating func setFraction(_ fraction: Double, at path: PaneTree.Path) { tree.setFraction(fraction, at: path) }

    // MARK: Saving

    /// False for a saved state that does not hold together (edited by hand, or from a version that wrote it wrong).
    public var isConsistent: Bool {
        let panes = tree.panes
        return Set(panes).count == panes.count && panes.contains(focused)
            && Set(order.filter { !$0.value.isEmpty }.keys).isSubset(of: panes)
            && (!tree.isSplit || panes.allSatisfy { !tabs(in: $0).isEmpty })
            && order.values.allSatisfy { Set($0).count == $0.count }
    }
}
