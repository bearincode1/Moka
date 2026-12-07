import Foundation

/// Pure offset maths for multi-caret editing.
public enum MultiEdit {
    public struct Edit: Equatable, Sendable {
        public var range: NSRange
        public var text: String
        public init(range: NSRange, text: String) { self.range = range; self.text = text }
    }
    public struct Result: Equatable, Sendable {
        /// Edits in the order they must be applied (last position first, so earlier ranges stay valid).
        public var edits: [Edit]
        /// Caret (empty) ranges after all edits, in ascending order, one per input range.
        public var carets: [NSRange]
    }

    /// Sorts ranges and merges overlapping ones (and duplicate carets). Returns the new index of `primary`.
    public static func normalize(_ ranges: [NSRange], primary: Int) -> (ranges: [NSRange], primary: Int) {
        let order = ranges.indices.sorted { ranges[$0].location != ranges[$1].location ? ranges[$0].location < ranges[$1].location : ranges[$0].length < ranges[$1].length }
        var out: [NSRange] = []
        var newPrimary = 0
        for idx in order {
            let r = ranges[idx]
            if let last = out.last, r.location < NSMaxRange(last) || (r.length == 0 && last.length == 0 && r.location == last.location) || (r.location == last.location) {
                let end = max(NSMaxRange(last), NSMaxRange(r))
                out[out.count - 1] = NSRange(location: last.location, length: end - last.location)
            } else {
                out.append(r)
            }
            if idx == primary { newPrimary = out.count - 1 }
        }
        return (out, newPrimary)
    }

    /// Replaces every (sorted, non-overlapping) range with the matching text.
    public static func replace(ranges: [NSRange], with texts: [String]) -> Result {
        precondition(ranges.count == texts.count)
        var delta = 0
        var carets: [NSRange] = []
        var edits: [Edit] = []
        for (r, t) in zip(ranges, texts) {
            let len = (t as NSString).length
            carets.append(NSRange(location: r.location + delta + len, length: 0))
            delta += len - r.length
            edits.append(Edit(range: r, text: t))
        }
        return Result(edits: edits.reversed(), carets: carets)
    }

    /// Ranges to delete for backspace: selections as is, carets delete the previous character
    /// (a whole surrogate pair, or an empty bracket/quote pair around the caret).
    public static func backspaceRanges(text: NSString, ranges: [NSRange]) -> [NSRange] {
        ranges.map { r in
            if r.length > 0 || r.location == 0 { return r }
            let prev = text.character(at: r.location - 1)
            if r.location < text.length {
                let next = text.character(at: r.location)
                let pairs: [UInt16: UInt16] = [40: 41, 91: 93, 123: 125, 34: 34, 39: 39, 96: 96]
                if pairs[prev] == next { return NSRange(location: r.location - 1, length: 2) }
            }
            if prev >= 0xDC00 && prev <= 0xDFFF && r.location >= 2 { return NSRange(location: r.location - 2, length: 2) }
            return NSRange(location: r.location - 1, length: 1)
        }
    }

    public static func deleteForwardRanges(text: NSString, ranges: [NSRange]) -> [NSRange] {
        ranges.map { r in
            if r.length > 0 || r.location >= text.length { return r }
            let c = text.character(at: r.location)
            if c >= 0xD800 && c <= 0xDBFF && r.location + 1 < text.length { return NSRange(location: r.location, length: 2) }
            return NSRange(location: r.location, length: 1)
        }
    }

    /// Next occurrence of `needle` at/after `from`, wrapping around, skipping ranges in `excluding`.
    public static func nextOccurrence(in text: NSString, needle: String, from: Int, excluding: [NSRange]) -> NSRange? {
        let nlen = (needle as NSString).length
        guard nlen > 0, text.length >= nlen else { return nil }
        func ok(_ r: NSRange) -> Bool { !excluding.contains { NSIntersectionRange($0, r).length > 0 || $0 == r } }
        var pos = min(max(0, from), text.length)
        var wrapped = false
        while true {
            let searchRange = wrapped ? NSRange(location: 0, length: min(text.length, from + nlen)) : NSRange(location: pos, length: text.length - pos)
            if searchRange.length < nlen { if wrapped { return nil } else { wrapped = true; pos = 0; continue } }
            let r = text.range(of: needle, options: .literal, range: searchRange)
            if r.location == NSNotFound {
                if wrapped { return nil }
                wrapped = true; pos = 0; continue
            }
            if ok(r) { return r }
            pos = NSMaxRange(r)
            if wrapped && pos >= from + nlen { return nil }
            if !wrapped && pos >= text.length { wrapped = true; pos = 0 }
        }
    }

    public static func allOccurrences(in text: NSString, needle: String, limit: Int = 10000) -> [NSRange] {
        let nlen = (needle as NSString).length
        guard nlen > 0 else { return [] }
        var out: [NSRange] = []
        var pos = 0
        while pos + nlen <= text.length, out.count < limit {
            let r = text.range(of: needle, options: .literal, range: NSRange(location: pos, length: text.length - pos))
            if r.location == NSNotFound { break }
            out.append(r)
            pos = NSMaxRange(r)
        }
        return out
    }
}
