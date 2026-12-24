import Foundation

/// A place of a file where Git could not choose between two versions, as it wrote it there: between "<<<<<<<" and
/// ">>>>>>>".
public struct ConflictText: Equatable, Sendable {
    public enum Side: Sendable { case ours, theirs, both }

    /// The names Git gives the two sides: "HEAD", a branch, a commit and its message.
    public let oursName: String, theirsName: String
    /// The lines of each side, with their endings.
    public let ours: String, theirs: String
    /// What both started from, when the user has Git write it (merge.conflictStyle diff3).
    public let base: String?
    /// The whole block in the text, markers included, in UTF-16 units.
    public let range: NSRange
    /// Zero-based lines: of the block, and of each side in it.
    public let lines: Range<Int>, oursLines: Range<Int>, theirsLines: Range<Int>

    /// What stays in place of the block.
    public func text(taking side: Side) -> String {
        switch side {
        case .ours: return ours
        case .theirs: return theirs
        case .both: return ours + theirs
        }
    }

    private enum Marker { case start, base, middle, end }

    /// Git's markers are exactly seven signs, with a space before a name. Longer ones belong to a conflict inside the
    /// common version.
    private static func marker(_ line: Substring) -> (Marker, name: String)? {
        guard let first = line.utf8.first, [60, 61, 62, 124].contains(first) else { return nil }
        let line = TextLines.withoutCarriageReturn(line)
        let rest = line.utf8.drop { $0 == first }
        guard line.utf8.count - rest.count == 7, rest.isEmpty || rest.first == 32 else { return nil }
        let name = String(Substring(rest)).trimmingCharacters(in: .whitespaces)
        switch first {
        case 60: return (.start, name)
        case 124: return (.base, name)
        case 61: return rest.isEmpty ? (.middle, "") : nil
        default: return (.end, name)
        }
    }

    /// The conflicts of a text, in order. A block without its middle or its end is none.
    public static func conflicts(in text: String) -> [ConflictText] {
        guard text.utf8.contains(60) else { return [] }
        var text = text
        text.makeContiguousUTF8()
        let lines = TextLines.split(text)
        var result: [ConflictText] = []
        var start: (line: Int, offset: Int, name: String)?, base: Int?, middle: Int?
        var offset = 0
        func joined(_ range: Range<Int>) -> String { range.map { lines[$0] + "\n" }.joined() }
        for (i, line) in lines.enumerated() {
            let isLast = i == lines.count - 1
            let length = line.utf16.count + (isLast ? 0 : 1)
            defer { offset += length }
            guard let (kind, name) = marker(line) else { continue }
            switch kind {
            case .start: start = (i, offset, name); base = nil; middle = nil
            case .base: if start != nil, middle == nil, base == nil { base = i }
            case .middle: if start != nil, middle == nil { middle = i }
            case .end:
                guard let from = start, let half = middle else { continue }
                let ours = from.line + 1..<(base ?? half), theirs = half + 1..<i
                result.append(ConflictText(oursName: from.name, theirsName: name, ours: joined(ours), theirs: joined(theirs),
                                           base: base.map { joined($0 + 1..<half) },
                                           range: NSRange(location: from.offset, length: offset + length - from.offset),
                                           lines: from.line..<i + 1, oursLines: ours, theirsLines: theirs))
                start = nil; base = nil; middle = nil
            }
        }
        return result
    }

    /// The text with every conflict settled the same way.
    public static func side(_ side: Side, of text: String) -> String {
        let result = NSMutableString(string: text)
        for c in conflicts(in: text).reversed() { result.replaceCharacters(in: c.range, with: c.text(taking: side)) }
        return result as String
    }
}
