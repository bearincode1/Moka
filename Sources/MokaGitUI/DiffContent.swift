import Foundation
import MokaCore
import MokaSyntax

/// The two versions a viewer was asked to compare, and how.
struct DiffRequest: Hashable, Sendable {
    var left: String, right: String
    var language: Language
    var ignoresWhitespace: Bool

    var length: Int { left.utf8.count + right.utf8.count }
}

/// Everything a viewer needs to draw a comparison: what changed, and the colours of each version's own text. Each
/// version is highlighted by itself, so a comment that was opened in one cannot swallow lines of the other.
struct DiffContent: Sendable {
    let comparison: DiffComparison
    /// The syntax tokens of each line, their ranges counted from the start of the line.
    let oldTokens: [[Token]], newTokens: [[Token]]

    fileprivate init(_ r: DiffRequest) {
        comparison = DiffComparison(old: r.left, new: r.right, ignoringWhitespace: r.ignoresWhitespace)
        oldTokens = DiffStore.tokens(comparison.old.lines, of: r.left, r.language)
        newTokens = DiffStore.tokens(comparison.new.lines, of: r.right, r.language)
    }
}

/// Makes comparisons and remembers the latest ones, so that going back to a file, or changing how it is shown, is instant.
/// Long files are compared and highlighted away from the main thread; for the rest that would only add a flash.
enum DiffStore {
    /// About a thousand lines in all, compared and highlighted well within a screen refresh.
    static let immediateLength = 60_000
    /// Versions longer than this are shown without syntax colours.
    private static let highlightedLength = 3_000_000

    private struct Highlight: Hashable, Sendable { var text: String, language: Language }
    private static let contents = Recent<DiffRequest, DiffContent>(limit: 16)
    private static let highlights = Recent<Highlight, [[Token]]>(limit: 24)

    /// The comparison if it is known already, or short enough to make right here.
    static func ready(_ r: DiffRequest) -> DiffContent? {
        if let known = contents[r] { return known }
        return r.length <= immediateLength ? make(r) : nil
    }

    static func content(for r: DiffRequest) async -> DiffContent {
        await Task.detached(priority: .userInitiated) { contents[r] ?? make(r) }.value
    }

    private static func make(_ r: DiffRequest) -> DiffContent {
        let content = DiffContent(r)
        contents[r] = content
        return content
    }

    fileprivate static func tokens(_ lines: [Substring], of text: String, _ language: Language) -> [[Token]] {
        guard language != .plain, text.utf8.count < highlightedLength else { return [] }
        let key = Highlight(text: text, language: language)
        if let known = highlights[key] { return known }
        let highlighter = SyntaxHighlighter(language: language)
        highlighter.reset(text: lines.joined(separator: "\n") as NSString)
        var start = 0
        let tokens = lines.map { line in
            let length = line.utf16.count
            defer { start += length + 1 }
            return highlighter.tokens(in: NSRange(location: start, length: length)).map {
                Token(range: NSRange(location: $0.range.location - start, length: $0.range.length), kind: $0.kind)
            }
        }
        highlights[key] = tokens
        return tokens
    }
}

/// The latest values by key; the one used longest ago makes room for a new one.
private final class Recent<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var values: [Key: (value: Value, used: Int)] = [:]
    private var clock = 0

    init(limit: Int) { self.limit = limit }

    subscript(key: Key) -> Value? {
        get {
            lock.withLock {
                guard let known = values[key] else { return nil }
                clock += 1
                values[key] = (known.value, clock)
                return known.value
            }
        }
        set {
            lock.withLock {
                clock += 1
                values[key] = newValue.map { ($0, clock) }
                if values.count > limit, let oldest = values.min(by: { $0.value.used < $1.value.used })?.key { values[oldest] = nil }
            }
        }
    }
}
