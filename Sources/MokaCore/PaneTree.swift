import Foundation

/// How a tool's panes divide its area: a tree of side-by-side and stacked splits with a pane id at every leaf.
/// Pure data, so it can be saved with the window's state and tested without views.
public struct PaneTree: Codable, Equatable, Sendable {
    /// The side of a pane a new one opens on.
    public enum Edge: String, Codable, Sendable, CaseIterable {
        case left, right, top, bottom
        /// The two panes sit next to each other (otherwise one is above the other).
        public var sideBySide: Bool { self == .left || self == .right }
        /// The new pane comes before the one being split.
        var isLeading: Bool { self == .left || self == .top }
    }

    public indirect enum Node: Codable, Equatable, Sendable {
        case pane(Int)
        case split(sideBySide: Bool, fraction: Double, first: Node, second: Node)
    }

    /// The way from the root to a split: false for its first child, true for its second.
    public typealias Path = [Bool]

    public private(set) var root: Node

    public init(root: Node = .pane(0)) { self.root = root }

    /// Every pane, in reading order (left to right, top to bottom).
    public var panes: [Int] { Self.panes(of: root) }
    public var isSplit: Bool { if case .split = root { return true }; return false }
    public func contains(_ pane: Int) -> Bool { panes.contains(pane) }

    static func panes(of node: Node) -> [Int] {
        switch node {
        case .pane(let id): return [id]
        case .split(_, _, let a, let b): return panes(of: a) + panes(of: b)
        }
    }

    /// Divides `pane` in two halves and returns the new one, on the `edge` asked for; nil when there is no such pane.
    @discardableResult
    public mutating func split(_ pane: Int, at edge: Edge) -> Int? {
        guard contains(pane) else { return nil }
        // Ids are never reused while a higher one lives, so state kept per pane cannot land in another.
        let new = (panes.max() ?? 0) + 1
        root = Self.replacing(pane, in: root) {
            .split(sideBySide: edge.sideBySide, fraction: 0.5,
                   first: edge.isLeading ? .pane(new) : $0, second: edge.isLeading ? $0 : .pane(new))
        }
        return new
    }

    /// Takes `pane` away; its sibling grows into the room. Returns the pane that is now where it was (nil for the last
    /// pane, which stays, and for a pane that is not here).
    @discardableResult
    public mutating func remove(_ pane: Int) -> Int? {
        guard case .split = root, let path = path(to: pane), let last = path.last else { return nil }
        let parent = Array(path.dropLast())
        guard case .split(_, _, let first, let second)? = node(at: parent) else { return nil }
        let sibling = last ? first : second
        root = Self.setting(sibling, at: parent[...], in: root)
        let around = Self.panes(of: sibling)
        return last ? around.last : around.first
    }

    /// The pane next to `pane` on that side, nil at the edge of the area.
    public func neighbor(of pane: Int, toward edge: Edge) -> Int? {
        guard var path = path(to: pane) else { return nil }
        while let side = path.popLast() {
            guard case .split(let sideBySide, _, let first, let second)? = node(at: path),
                  sideBySide == edge.sideBySide, side == edge.isLeading else { continue }
            let around = Self.panes(of: edge.isLeading ? first : second)
            return edge.isLeading ? around.last : around.first
        }
        return nil
    }

    /// Next to `pane` in reading order, going round.
    public func next(after pane: Int) -> Int? {
        let all = panes
        guard all.count > 1, let i = all.firstIndex(of: pane) else { return nil }
        return all[(i + 1) % all.count]
    }

    /// Turns the split that holds `pane` from side by side to stacked, or back.
    public mutating func rotateSplit(holding pane: Int) {
        guard let path = path(to: pane), !path.isEmpty else { return }
        let parent = Array(path.dropLast())
        guard case .split(let sideBySide, let fraction, let first, let second)? = node(at: parent) else { return }
        root = Self.setting(.split(sideBySide: !sideBySide, fraction: fraction, first: first, second: second),
                            at: parent[...], in: root)
    }

    /// The first pane's share of the split at `path`.
    public mutating func setFraction(_ fraction: Double, at path: Path) {
        guard fraction.isFinite, case .split(let sideBySide, _, let first, let second)? = node(at: path) else { return }
        root = Self.setting(.split(sideBySide: sideBySide, fraction: min(max(fraction, 0.02), 0.98), first: first, second: second),
                            at: path[...], in: root)
    }

    public func node(at path: Path) -> Node? {
        var node = root
        for step in path {
            guard case .split(_, _, let first, let second) = node else { return nil }
            node = step ? second : first
        }
        return node
    }

    func path(to pane: Int) -> Path? { Self.path(to: pane, in: root) }

    private static func path(to pane: Int, in node: Node) -> Path? {
        switch node {
        case .pane(let id): return id == pane ? [] : nil
        case .split(_, _, let first, let second):
            if let p = path(to: pane, in: first) { return [false] + p }
            if let p = path(to: pane, in: second) { return [true] + p }
            return nil
        }
    }

    private static func replacing(_ pane: Int, in node: Node, with make: (Node) -> Node) -> Node {
        switch node {
        case .pane(let id): return id == pane ? make(node) : node
        case .split(let sideBySide, let fraction, let first, let second):
            return .split(sideBySide: sideBySide, fraction: fraction,
                          first: replacing(pane, in: first, with: make), second: replacing(pane, in: second, with: make))
        }
    }

    private static func setting(_ new: Node, at path: ArraySlice<Bool>, in node: Node) -> Node {
        guard let step = path.first, case .split(let sideBySide, let fraction, let first, let second) = node else { return new }
        let rest = path.dropFirst()
        return .split(sideBySide: sideBySide, fraction: fraction,
                      first: step ? first : setting(new, at: rest, in: first),
                      second: step ? setting(new, at: rest, in: second) : second)
    }
}
