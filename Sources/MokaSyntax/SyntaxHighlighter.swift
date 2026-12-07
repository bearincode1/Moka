import Foundation
import MokaCore

/// Incremental, line-state-based highlighter for one document.
public final class SyntaxHighlighter {
    public let language: Language
    private let lexer: Lexer
    private var lineStarts: [Int] = [0]
    private var states: [LState]
    private var lineTokens: [[Tok]] = [[]]
    private var length = 0
    private var scratch = [UInt16](repeating: 0, count: 256)

    public init(language: Language) {
        self.language = language
        lexer = Lexer(language: language)
        states = [lexer.initial]
    }

    private var isPlain: Bool { language == .plain }

    // MARK: Full lex

    public func reset(text: NSString) {
        length = text.length
        lineStarts.removeAll(keepingCapacity: true)
        states.removeAll(keepingCapacity: true)
        lineTokens.removeAll(keepingCapacity: true)
        if isPlain { lineStarts = [0]; states = [lexer.initial]; lineTokens = [[]]; return }
        var buf = [UInt16](repeating: 0, count: length + 1)
        if length > 0 { text.getCharacters(&buf, range: NSRange(location: 0, length: length)) }
        let n = length
        let est = max(16, n / 32)
        lineStarts.reserveCapacity(est); states.reserveCapacity(est); lineTokens.reserveCapacity(est)
        var state = lexer.initial
        buf.withUnsafeBufferPointer { bp in
            let base = bp.baseAddress!
            var ls = 0
            while true {
                var e = ls
                while e < n && base[e] != 10 { e += 1 }
                lineStarts.append(ls)
                states.append(state)
                lineTokens.append(lexer.lex(base + ls, count: e - ls, state: &state))
                if e >= n { break }
                ls = e + 1
            }
        }
    }

    // MARK: Incremental

    public func edit(text: NSString, editedRange: NSRange, changeInLength delta: Int) -> NSRange {
        if isPlain { length = text.length; return NSRange(location: min(editedRange.location, length), length: 0) }
        let oldLength = length
        length = text.length
        currentText = text
        defer { currentText = nil }
        let oldStart = min(max(0, editedRange.location), oldLength)
        let oldEnd = min(max(oldStart, editedRange.location + editedRange.length - delta), oldLength)
        let first = lineIndex(containing: oldStart)
        let lastOld = lineIndex(containing: oldEnd)
        let lastOldEnd = lastOld + 1 < lineStarts.count ? lineStarts[lastOld + 1] - 1 : oldLength
        let newRegionEnd = max(lineStarts[first], min(length, lastOldEnd + delta))
        let regionStart = lineStarts[first]

        // New line starts inside the region.
        var newStarts = [regionStart]
        if newRegionEnd > regionStart {
            let len = newRegionEnd - regionStart
            if scratch.count < len { scratch = [UInt16](repeating: 0, count: len + 256) }
            text.getCharacters(&scratch, range: NSRange(location: regionStart, length: len))
            for k in 0..<len where scratch[k] == 10 { newStarts.append(regionStart + k + 1) }
        }
        lineStarts.replaceSubrange(first...lastOld, with: newStarts)
        let placeholder = states[first]
        states.replaceSubrange(first...lastOld, with: [LState](repeating: placeholder, count: newStarts.count))
        lineTokens.replaceSubrange(first...lastOld, with: [[Tok]](repeating: [], count: newStarts.count))
        if delta != 0 {
            var k = first + newStarts.count
            while k < lineStarts.count { lineStarts[k] += delta; k += 1 }
        }

        let regionLast = first + newStarts.count - 1
        var k = first
        var cur = states[first]
        let total = lineStarts.count
        while k < total {
            if k > regionLast {
                if states[k] == cur { break }
                states[k] = cur
            } else if k > first {
                states[k] = cur
            }
            lexLine(k, state: &cur)
            k += 1
        }
        let end = k < total ? lineStarts[k] : length
        return NSRange(location: regionStart, length: max(0, end - regionStart))
    }

    private func lexLine(_ k: Int, state: inout LState) {
        let ls = lineStarts[k]
        let le = k + 1 < lineStarts.count ? lineStarts[k + 1] - 1 : length
        lineTokens[k] = [] // placeholder; replaced below
        let len = max(0, le - ls)
        if scratch.count < len + 1 { scratch = [UInt16](repeating: 0, count: len + 256) }
        guard let text = currentText else { return }
        if len > 0 { text.getCharacters(&scratch, range: NSRange(location: ls, length: len)) }
        scratch.withUnsafeBufferPointer { bp in
            lineTokens[k] = lexer.lex(bp.baseAddress!, count: len, state: &state)
        }
    }

    // `edit` sets this for the duration of the call.
    private var currentText: NSString?

    // MARK: Query

    public func tokens(in range: NSRange) -> [Token] {
        if isPlain || range.length <= 0 { return [] }
        var out: [Token] = []
        var k = lineIndex(containing: range.location)
        let maxLoc = range.location + range.length
        while k < lineStarts.count && lineStarts[k] < maxLoc {
            let ls = lineStarts[k]
            for t in lineTokens[k] {
                let s = ls + Int(t.s), e = s + Int(t.l)
                if e > range.location && s < maxLoc {
                    out.append(Token(range: NSRange(location: s, length: Int(t.l)), kind: t.k))
                }
            }
            k += 1
        }
        return out
    }

    private func lineIndex(containing offset: Int) -> Int {
        var lo = 0, hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if lineStarts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}
