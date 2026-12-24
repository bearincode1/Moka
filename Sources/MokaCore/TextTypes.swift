import Foundation

/// Zero-based line / UTF-16 column position (same convention as LSP).
public struct TextPosition: Codable, Hashable, Sendable, Comparable {
    public var line: Int
    public var character: Int
    public init(line: Int, character: Int) { self.line = line; self.character = character }
    public static func < (a: TextPosition, b: TextPosition) -> Bool {
        a.line != b.line ? a.line < b.line : a.character < b.character
    }
}

public struct TextRange: Codable, Hashable, Sendable {
    public var start: TextPosition
    public var end: TextPosition
    public init(start: TextPosition, end: TextPosition) { self.start = start; self.end = end }
}

/// A location in a file on disk (absolute path).
public struct SourceLocation: Hashable, Sendable {
    public var path: String
    public var range: TextRange
    /// Optional single line of context, for result lists.
    public var preview: String?
    public init(path: String, range: TextRange, preview: String? = nil) {
        self.path = path; self.range = range; self.preview = preview
    }
}

public enum DiagnosticSeverity: Int, Codable, Sendable { case error = 1, warning = 2, information = 3, hint = 4 }

public struct Diagnostic: Hashable, Sendable {
    public var range: TextRange
    public var severity: DiagnosticSeverity
    public var message: String
    public var source: String?
    public init(range: TextRange, severity: DiagnosticSeverity, message: String, source: String? = nil) {
        self.range = range; self.severity = severity; self.message = message; self.source = source
    }
}

public enum CompletionKind: String, Sendable {
    case method, function, constructor, field, variable, `class`, interface, module, property, keyword, snippet, constant, file, text, other
}

/// Text that goes in place of a range.
public struct TextEdit: Hashable, Sendable {
    public var range: TextRange
    public var newText: String
    public init(range: TextRange, newText: String) { self.range = range; self.newText = newText }
}

public struct CompletionItem: Hashable, Sendable {
    public var label: String
    public var detail: String?
    public var insertText: String
    public var kind: CompletionKind
    /// Text range to replace, if the provider specified one.
    public var replaceRange: TextRange?
    public var sortText: String?
    /// Edits elsewhere in the file that come with it: the import of a class.
    public var additionalEdits: [TextEdit] = []
    /// Set when the provider has to be asked for the rest of it (its import) once it is chosen.
    public var resolveID: Int?
    public init(label: String, detail: String? = nil, insertText: String? = nil, kind: CompletionKind = .other,
                replaceRange: TextRange? = nil, sortText: String? = nil) {
        self.label = label; self.detail = detail; self.insertText = insertText ?? label
        self.kind = kind; self.replaceRange = replaceRange; self.sortText = sortText
    }
}

/// The parameters of the call the caret is in.
public struct SignatureHelp: Hashable, Sendable {
    public struct Signature: Hashable, Sendable {
        public var label: String
        /// Where each parameter is in `label`.
        public var parameters: [NSRange]
        /// The one being written; nil past the last.
        public var activeParameter: Int?
        public init(label: String, parameters: [NSRange] = [], activeParameter: Int? = nil) {
            self.label = label; self.parameters = parameters; self.activeParameter = activeParameter
        }
    }
    /// One per overload; never empty.
    public var signatures: [Signature]
    public var active: Int
    public init(signatures: [Signature], active: Int = 0) { self.signatures = signatures; self.active = active }
}

/// A named symbol in source (class, method, function...).
public struct SymbolInfo: Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case `class`, interface, trait, `enum`, function, method, property, constant, route, service, configKey, template, other
    }
    public var name: String
    /// Fully qualified name when known, e.g. `App\Models\User::save`.
    public var qualifiedName: String
    public var kind: Kind
    public var location: SourceLocation
    public init(name: String, qualifiedName: String, kind: Kind, location: SourceLocation) {
        self.name = name; self.qualifiedName = qualifiedName; self.kind = kind; self.location = location
    }
}

public extension String {
    /// Converts a zero-based (line, utf16 column) into a UTF-16 offset in this string. Clamps.
    func utf16Offset(of pos: TextPosition) -> Int {
        let ns = self as NSString
        var line = 0
        var idx = 0
        let len = ns.length
        while line < pos.line && idx < len {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: idx, length: len - idx))
            if r.location == NSNotFound { return len }
            idx = r.location + 1
            line += 1
        }
        // clamp to end of line
        let lineEnd: Int = {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: idx, length: len - idx))
            return r.location == NSNotFound ? len : r.location
        }()
        return min(idx + max(0, pos.character), lineEnd)
    }

    /// Converts a UTF-16 offset to a zero-based (line, utf16 column) position.
    func position(ofUTF16Offset offset: Int) -> TextPosition {
        let ns = self as NSString
        let target = min(max(0, offset), ns.length)
        var line = 0
        var lineStart = 0
        var idx = 0
        while idx < target {
            let r = ns.range(of: "\n", options: [], range: NSRange(location: idx, length: target - idx))
            if r.location == NSNotFound { break }
            line += 1
            idx = r.location + 1
            lineStart = idx
        }
        return TextPosition(line: line, character: target - lineStart)
    }
}

/// A changed-line marker for the editor gutter (vs. git HEAD).
public struct LineChange: Hashable, Sendable {
    public enum Kind: Sendable { case added, modified, deleted }
    /// Zero-based first line in the *current* text.
    public var line: Int
    /// Number of lines affected in current text (0 for pure deletions).
    public var count: Int
    public var kind: Kind
    public init(line: Int, count: Int, kind: Kind) { self.line = line; self.count = count; self.kind = kind }
}
