import Foundation

/// Where every block of a recipe sits on the recipe map: a left-to-right row of boxes joined by short lines, wrapping
/// to a width. A loop is a group around its children, laid out the same way inside its padding; the branches of a
/// parallel are stacked between a fork and a join line; a sequence is its children in a row with no frame of its own.
/// Pure geometry in flipped coordinates (y grows downwards): nothing here is stored, it is derived from the recipe.
struct RecipeMapLayout: Equatable {
    enum Kind: Equatable { case leaf, gate, loop, parallel, sequence }

    struct Block: Equatable {
        let id: String
        let kind: Kind
        let frame: CGRect
        /// 0 for a top-level node.
        let depth: Int
    }

    struct Line: Equatable {
        let from: CGPoint
        let to: CGPoint
    }

    struct Metrics {
        /// The line between two neighbours on a row.
        var connector: CGFloat = 16
        var rowGap: CGFloat = 12
        /// Around a loop's children; `groupHeader` above them, for the loop's title.
        var groupPadding: CGFloat = 10
        var groupHeader: CGFloat = 24
        /// Between the branches of a parallel, and from its fork and join lines to the branches.
        var branchGap: CGFloat = 6
        var rail: CGFloat = 9
        /// What an empty loop, parallel or sequence holds.
        var emptySize = CGSize(width: 64, height: 40)
    }

    let size: CGSize
    /// In reading order (pre-order), containers included; a container's frame contains its children's.
    let blocks: [Block]
    let lines: [Line]

    static let empty = RecipeMapLayout(size: .zero, blocks: [], lines: [])

    /// Lays `nodes` out in `width`. `measure` gives the size of a step, review, command or gate box. A box wider than
    /// `width` keeps its size (the picture is then wider than asked).
    /// `header` gives the width of a loop's corner text: the group is at least wide enough to show it.
    static func make(_ nodes: [WorkflowNode], width: CGFloat, metrics: Metrics = Metrics(),
                     header: @escaping (WorkflowNode) -> CGFloat = { _ in 0 },
                     measure: (WorkflowNode) -> CGSize) -> RecipeMapLayout {
        guard !nodes.isEmpty else { return .empty }
        let piece = withoutActuallyEscaping(measure) { measure in
            Builder(metrics: metrics, measure: measure, header: header).chain(nodes, width: max(width, 1), depth: 0)
        }
        return RecipeMapLayout(size: piece.size, blocks: piece.blocks, lines: piece.lines)
    }

    func block(_ id: String) -> Block? { blocks.first { $0.id == id } }

    /// The innermost block at a point.
    func block(at point: CGPoint) -> Block? { blocks.last { $0.frame.contains(point) } }
}

/// A laid-out part of the picture, with its own origin at (0, 0).
private struct Piece {
    var size: CGSize = .zero
    var blocks: [RecipeMapLayout.Block] = []
    var lines: [RecipeMapLayout.Line] = []

    func moved(_ dx: CGFloat, _ dy: CGFloat) -> Piece {
        Piece(size: size,
              blocks: blocks.map { .init(id: $0.id, kind: $0.kind, frame: $0.frame.offsetBy(dx: dx, dy: dy), depth: $0.depth) },
              lines: lines.map { .init(from: CGPoint(x: $0.from.x + dx, y: $0.from.y + dy),
                                       to: CGPoint(x: $0.to.x + dx, y: $0.to.y + dy)) })
    }
}

private struct Builder {
    let metrics: RecipeMapLayout.Metrics
    let measure: (WorkflowNode) -> CGSize
    let header: (WorkflowNode) -> CGFloat

    /// A row of items joined by connectors, wrapping at `width`. An item that does not fit in what is left of a row
    /// starts a new one; one wider than a whole row is laid out again at the row's width, so a group wraps inside.
    func chain(_ nodes: [WorkflowNode], width: CGFloat, depth: Int) -> Piece {
        let m = metrics
        var rows: [[(piece: Piece, x: CGFloat)]] = [[]]
        var x: CGFloat = 0
        for node in nodes {
            var piece = item(node, width: .infinity, depth: depth)
            if !rows[rows.count - 1].isEmpty {
                if x + m.connector + piece.size.width <= width {
                    x += m.connector
                } else {
                    rows.append([])
                    x = m.connector / 2
                }
            }
            if piece.size.width > width - x { piece = item(node, width: max(width - x, 1), depth: depth) }
            rows[rows.count - 1].append((piece, x))
            x += piece.size.width
        }

        var out = Piece()
        var y: CGFloat = 0
        for (r, row) in rows.enumerated() {
            let height = row.map(\.piece.size.height).max() ?? 0
            let mid = y + height / 2
            for (i, entry) in row.enumerated() {
                let placed = entry.piece.moved(entry.x, y + (height - entry.piece.size.height) / 2)
                out.blocks += placed.blocks
                out.lines += placed.lines
                out.size.width = max(out.size.width, entry.x + entry.piece.size.width)
                if i > 0 {
                    let previous = row[i - 1]
                    out.lines.append(.init(from: CGPoint(x: previous.x + previous.piece.size.width, y: mid),
                                           to: CGPoint(x: entry.x, y: mid)))
                }
            }
            // Where the row breaks: a stub after its last item, and one before the first item of the next row.
            if r > 0, let first = row.first {
                out.lines.append(.init(from: CGPoint(x: 0, y: mid), to: CGPoint(x: first.x, y: mid)))
            }
            if r < rows.count - 1, let last = row.last {
                let end = last.x + last.piece.size.width
                out.lines.append(.init(from: CGPoint(x: end, y: mid), to: CGPoint(x: end + m.connector / 2, y: mid)))
            }
            y += height + (r < rows.count - 1 ? m.rowGap : 0)
        }
        out.size.height = y
        return out
    }

    func item(_ node: WorkflowNode, width: CGFloat, depth: Int) -> Piece {
        let m = metrics
        func block(_ kind: RecipeMapLayout.Kind, _ size: CGSize) -> RecipeMapLayout.Block {
            .init(id: node.id, kind: kind, frame: CGRect(origin: .zero, size: size), depth: depth)
        }
        switch node {
        case .step, .review, .command:
            let size = measure(node)
            return Piece(size: size, blocks: [block(.leaf, size)])
        case .approval:
            let size = measure(node)
            return Piece(size: size, blocks: [block(.gate, size)])
        case .loop(let loop):
            let inner = loop.steps.isEmpty ? Piece(size: m.emptySize)
                : chain(loop.steps, width: max(width - 2 * m.groupPadding, 1), depth: depth + 1)
            let size = CGSize(width: max(inner.size.width, min(header(node), max(width - 2 * m.groupPadding, 1))) + 2 * m.groupPadding,
                              height: inner.size.height + m.groupHeader + m.groupPadding)
            let placed = inner.moved(m.groupPadding, m.groupHeader)
            return Piece(size: size, blocks: [block(.loop, size)] + placed.blocks, lines: placed.lines)
        case .sequence(let sequence):
            let inner = sequence.steps.isEmpty ? Piece(size: m.emptySize) : chain(sequence.steps, width: width, depth: depth + 1)
            return Piece(size: inner.size, blocks: [block(.sequence, inner.size)] + inner.blocks, lines: inner.lines)
        case .parallel(let parallel):
            guard !parallel.branches.isEmpty else {
                let size = CGSize(width: m.emptySize.width + 2 * m.rail, height: m.emptySize.height)
                return Piece(size: size, blocks: [block(.parallel, size)])
            }
            var out = Piece()
            var y: CGFloat = 0
            var centres: [(y: CGFloat, end: CGFloat)] = []
            for (i, branch) in parallel.branches.enumerated() {
                let piece = item(branch, width: max(width - 2 * m.rail, 1), depth: depth + 1)
                let placed = piece.moved(m.rail, y)
                out.blocks += placed.blocks
                out.lines += placed.lines
                out.size.width = max(out.size.width, piece.size.width)
                centres.append((y + piece.size.height / 2, m.rail + piece.size.width))
                y += piece.size.height + (i < parallel.branches.count - 1 ? m.branchGap : 0)
            }
            let size = CGSize(width: out.size.width + 2 * m.rail, height: y)
            // The fork and the join: a line down each side, and a tick from it to every branch.
            let top = centres.first?.y ?? 0, bottom = centres.last?.y ?? 0
            out.lines.append(.init(from: CGPoint(x: 0, y: top), to: CGPoint(x: 0, y: bottom)))
            out.lines.append(.init(from: CGPoint(x: size.width, y: top), to: CGPoint(x: size.width, y: bottom)))
            for c in centres {
                out.lines.append(.init(from: CGPoint(x: 0, y: c.y), to: CGPoint(x: m.rail, y: c.y)))
                out.lines.append(.init(from: CGPoint(x: c.end, y: c.y), to: CGPoint(x: size.width, y: c.y)))
            }
            return Piece(size: size, blocks: [block(.parallel, size)] + out.blocks, lines: out.lines)
        }
    }
}
