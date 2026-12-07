import Foundation

public enum ReviewNavigation: Sendable {
    case previousChange, nextChange, previousFinding, nextFinding
}

public struct ReviewPosition: Hashable, Sendable {
    public var file: String
    public var line: Int
    public init(file: String, line: Int) { self.file = file; self.line = line }
}

/// Where "next change" and "next finding" go. Pure, so the navigation can be tested without a window.
public enum ReviewPositions {
    /// The first changed head line of every hunk, in file order.
    public static func changes(in diff: ReviewDiff) -> [ReviewPosition] {
        var out: [ReviewPosition] = []
        for file in diff.files {
            for hunk in file.hunks {
                let changed = hunk.lines.first { $0.kind == .addition }
                let fallback = hunk.lines.first { $0.kind != .deletion }
                guard let line = (changed ?? fallback)?.newLine else { continue }
                out.append(ReviewPosition(file: file.path, line: line))
            }
        }
        return out.sorted()
    }

    /// Anchored findings, in file and line order.
    public static func findings(_ findings: [ReviewFinding]) -> [ReviewPosition] {
        findings.filter(\.anchored).map { ReviewPosition(file: $0.file, line: $0.line) }.sorted()
    }

    /// The position after (or before) `current`, wrapping around. Without a current position: the first, or the last.
    public static func step(from current: ReviewPosition?, in positions: [ReviewPosition],
                            forward: Bool) -> ReviewPosition? {
        guard !positions.isEmpty else { return nil }
        guard let current else { return forward ? positions.first : positions.last }
        if forward {
            return positions.first { $0 > current } ?? positions.first
        }
        return positions.last { $0 < current } ?? positions.last
    }

    /// The first changed line of one file, for opening it from the file list.
    public static func firstChange(in file: ReviewDiffFile) -> Int {
        for hunk in file.hunks {
            if let line = (hunk.lines.first { $0.kind == .addition } ?? hunk.lines.first { $0.kind != .deletion })?.newLine {
                return line
            }
        }
        return 1
    }
}

extension ReviewPosition: Comparable {
    public static func < (a: ReviewPosition, b: ReviewPosition) -> Bool {
        a.file == b.file ? a.line < b.line : a.file < b.file
    }
}
