import AppKit

/// Shows a `PaneTree`: nested `PaneSplitView`s with the owner's view at every leaf. The leaf views are kept as the tree
/// changes, so an editor keeps its scroll position when a pane beside it opens or closes.
@MainActor
public final class PaneTreeView: NSView {
    /// The view of a pane. Asked for once per `show`, and must return the same view for the same pane.
    public var viewForPane: ((Int) -> NSView)?
    /// The user moved a divider: the split's path in the tree and the first pane's new share.
    public var onFractionChange: ((PaneTree.Path, Double) -> Void)?
    /// The least size of one pane; a split needs room for all the panes in it.
    public var minimumPane = NSSize(width: 160, height: 90)

    public private(set) var tree: PaneTree?
    private var content: NSView?

    public override var isFlipped: Bool { true }

    public func show(_ tree: PaneTree) {
        if let shown = self.tree, Self.sameShape(shown.root, tree.root), content != nil {
            self.tree = tree
            if let content { apply(tree.root, to: content) }
            return
        }
        self.tree = tree
        let old = content
        let new = build(tree.root, path: [])
        if new !== old {
            // `build` took the leaves into the new splits. What is still here is an old split, or a pane that was closed.
            if old?.superview === self { old?.removeFromSuperview() }
            new.translatesAutoresizingMaskIntoConstraints = true
            new.autoresizingMask = [.width, .height]
            new.frame = bounds
            addSubview(new)
        }
        content = new
        needsLayout = true
    }

    /// The smallest size `node`'s panes fit in.
    public func minimumSize(of node: PaneTree.Node) -> NSSize {
        guard case .split(let sideBySide, _, let first, let second) = node else { return minimumPane }
        let a = minimumSize(of: first), b = minimumSize(of: second)
        return sideBySide ? NSSize(width: a.width + b.width + 1, height: max(a.height, b.height))
                          : NSSize(width: max(a.width, b.width), height: a.height + b.height + 1)
    }

    /// Whether `pane` has room for another beside it on that side.
    public func hasRoom(toSplit pane: Int, at edge: PaneTree.Edge) -> Bool {
        guard let view = viewForPane?(pane), view.isDescendant(of: self), bounds.width > 0 else { return true }
        return edge.sideBySide ? view.bounds.width >= 2 * minimumPane.width + 1 : view.bounds.height >= 2 * minimumPane.height + 1
    }

    public override func layout() {
        super.layout()
        content?.frame = bounds
    }

    /// Same splits over the same panes: only the shares differ.
    private static func sameShape(_ a: PaneTree.Node, _ b: PaneTree.Node) -> Bool {
        switch (a, b) {
        case (.pane(let x), .pane(let y)): return x == y
        case (.split(let s, _, let a1, let a2), .split(let t, _, let b1, let b2)):
            return s == t && sameShape(a1, b1) && sameShape(a2, b2)
        default: return false
        }
    }

    private func apply(_ node: PaneTree.Node, to view: NSView) {
        guard case .split(_, let fraction, let first, let second) = node, let split = view as? PaneSplitView else { return }
        split.position = .fraction(CGFloat(fraction))
        if let v = split.first { apply(first, to: v) }
        if let v = split.second { apply(second, to: v) }
    }

    private func build(_ node: PaneTree.Node, path: PaneTree.Path) -> NSView {
        switch node {
        case .pane(let id):
            return viewForPane?(id) ?? NSView()
        case .split(let sideBySide, let fraction, let first, let second):
            let split = PaneSplitView(sideBySide: sideBySide, position: .fraction(CGFloat(fraction)))
            split.defaultPosition = .fraction(0.5)
            let a = minimumSize(of: first), b = minimumSize(of: second)
            split.minimums = sideBySide ? (a.width, b.width) : (a.height, b.height)
            split.setPanes(build(first, path: path + [false]), build(second, path: path + [true]))
            split.onUserMove = { [weak self] position in
                guard let self, case .fraction(let f) = position else { return }
                self.tree?.setFraction(Double(f), at: path)
                self.onFractionChange?(path, Double(f))
            }
            return split
        }
    }
}
