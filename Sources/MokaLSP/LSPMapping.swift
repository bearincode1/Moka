import Foundation
import MokaCore

/// Pure conversions between LSP JSON and MokaCore types.
public enum LSPMapping {
    // MARK: URIs

    public static func uri(forPath path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ";?#[]")
        let abs = path.hasPrefix("/") ? path : "/" + path
        return "file://" + (abs.addingPercentEncoding(withAllowedCharacters: allowed) ?? abs)
    }

    public static func path(forURI uri: String) -> String? {
        guard uri.hasPrefix("file:") else { return nil }
        if let url = URL(string: uri), url.isFileURL { return url.path }
        var s = String(uri.dropFirst("file:".count))
        while s.hasPrefix("//") && !s.hasPrefix("///") { s = String(s.dropFirst()) }
        if s.hasPrefix("//") { s = String(s.dropFirst(2)) }
        return s.removingPercentEncoding ?? s
    }

    // MARK: Positions / ranges

    public static func json(_ p: TextPosition) -> JSONValue {
        .object(["line": .number(Double(p.line)), "character": .number(Double(p.character))])
    }

    public static func position(_ v: JSONValue?) -> TextPosition? {
        guard let l = v?["line"]?.intValue, let c = v?["character"]?.intValue else { return nil }
        return TextPosition(line: l, character: c)
    }

    public static func range(_ v: JSONValue?) -> MokaCore.TextRange? {
        guard let s = position(v?["start"]), let e = position(v?["end"]) else { return nil }
        return MokaCore.TextRange(start: s, end: e)
    }

    // MARK: Diagnostics

    public static func diagnostics(_ v: JSONValue?) -> [Diagnostic] {
        (v?.arrayValue ?? []).compactMap { d in
            guard let r = range(d["range"]), let msg = d["message"]?.stringValue else { return nil }
            let sev = DiagnosticSeverity(rawValue: d["severity"]?.intValue ?? 1) ?? .error
            return Diagnostic(range: r, severity: sev, message: msg, source: d["source"]?.stringValue)
        }
    }

    // MARK: Completion

    public static func completionKind(_ n: Int?) -> CompletionKind {
        switch n {
        case 1: return .text
        case 2: return .method
        case 3: return .function
        case 4: return .constructor
        case 5: return .field
        case 6: return .variable
        case 7, 13, 22: return .class
        case 8: return .interface
        case 9: return .module
        case 10: return .property
        case 14: return .keyword
        case 15: return .snippet
        case 17, 19: return .file
        case 20, 21: return .constant
        default: return .other
        }
    }

    /// Removes snippet syntax: `$1`, `${1:foo}` -> `foo`, `${1|a,b|}` -> `a`, `$0`; honours `\$` escapes.
    public static func stripSnippet(_ s: String) -> String {
        guard s.contains("$") || s.contains("\\") else { return s }
        let chars = Array(s)
        var i = 0
        return parseSnippet(chars, &i, inBrace: false)
    }

    private static func parseSnippet(_ c: [Character], _ i: inout Int, inBrace: Bool) -> String {
        var out = ""
        func isIdent(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber || ch == "_" }
        while i < c.count {
            let ch = c[i]
            if ch == "\\", i + 1 < c.count, "$}\\".contains(c[i + 1]) {
                out.append(c[i + 1]); i += 2
            } else if ch == "$", i + 1 < c.count {
                let n = c[i + 1]
                if n.isNumber {
                    i += 1
                    while i < c.count, c[i].isNumber { i += 1 }
                } else if n == "{" {
                    i += 2
                    while i < c.count, isIdent(c[i]) { i += 1 }
                    if i < c.count, c[i] == ":" {
                        i += 1
                        out += parseSnippet(c, &i, inBrace: true)
                    } else if i < c.count, c[i] == "|" {
                        i += 1
                        var choice = ""
                        while i < c.count, c[i] != "|", c[i] != "," { choice.append(c[i]); i += 1 }
                        while i < c.count, c[i] != "}" { i += 1 }
                        if i < c.count { i += 1 }
                        out += choice
                    } else {
                        while i < c.count, c[i] != "}" { i += 1 }
                        if i < c.count { i += 1 }
                    }
                } else if n.isLetter || n == "_" {
                    i += 1
                    while i < c.count, isIdent(c[i]) { i += 1 }
                } else {
                    out.append(ch); i += 1
                }
            } else if ch == "}", inBrace {
                i += 1
                return out
            } else {
                out.append(ch); i += 1
            }
        }
        return out
    }

    public static func completionItems(_ v: JSONValue?) -> [CompletionItem] {
        guard let v else { return [] }
        let items: [JSONValue]
        if let a = v.arrayValue { items = a } else if let a = v["items"]?.arrayValue { items = a } else { return [] }
        return items.compactMap(completionItem)
    }

    public static func completionItem(_ v: JSONValue) -> CompletionItem? {
        guard let label = v["label"]?.stringValue else { return nil }
        let kind = completionKind(v["kind"]?.intValue)
        var replace: MokaCore.TextRange?
        var text: String?
        if let te = v["textEdit"], te.objectValue != nil {
            text = te["newText"]?.stringValue
            replace = range(te["range"]) ?? range(te["replace"]) ?? range(te["insert"])
        }
        if text == nil { text = v["insertText"]?.stringValue }
        var insert = text ?? label
        if v["insertTextFormat"]?.intValue == 2 { insert = stripSnippet(insert) }
        var detail = v["detail"]?.stringValue
        if detail == nil, let d = v["labelDetails"]?["detail"]?.stringValue { detail = d }
        var item = CompletionItem(label: label, detail: detail, insertText: insert, kind: kind,
                                  replaceRange: replace, sortText: v["sortText"]?.stringValue)
        item.additionalEdits = textEdits(v["additionalTextEdits"])
        return item
    }

    public static func textEdits(_ v: JSONValue?) -> [TextEdit] {
        (v?.arrayValue ?? []).compactMap { e in
            guard let r = range(e["range"]), let t = e["newText"]?.stringValue else { return nil }
            return TextEdit(range: r, newText: t)
        }
    }

    // MARK: Parameters of a call

    public static func signatureHelp(_ v: JSONValue?) -> SignatureHelp? {
        let shared = v?["activeParameter"]?.intValue
        let signatures = (v?["signatures"]?.arrayValue ?? []).compactMap { s -> SignatureHelp.Signature? in
            guard let label = s["label"]?.stringValue else { return nil }
            let text = label as NSString
            // A parameter is given by its place in the label or by its text, looked for after the one before it.
            let open = text.range(of: "(")
            var from = open.location == NSNotFound ? 0 : NSMaxRange(open)
            let parameters = (s["parameters"]?.arrayValue ?? []).map { p -> NSRange in
                var found = NSRange(location: NSNotFound, length: 0)
                if let place = p["label"]?.arrayValue, let start = place.first?.intValue, let end = place.last?.intValue,
                   start >= 0, start <= end, end <= text.length {
                    found = NSRange(location: start, length: end - start)
                } else if let name = p["label"]?.stringValue {
                    found = text.range(of: name, range: NSRange(location: from, length: text.length - from))
                }
                if found.location == NSNotFound { return NSRange(location: from, length: 0) }
                from = NSMaxRange(found)
                return found
            }
            let active = s["activeParameter"]?.intValue ?? shared ?? 0
            return SignatureHelp.Signature(label: label, parameters: parameters,
                                           activeParameter: parameters.indices.contains(active) ? active : nil)
        }
        guard !signatures.isEmpty else { return nil }
        let active = v?["activeSignature"]?.intValue ?? 0
        return SignatureHelp(signatures: signatures, active: signatures.indices.contains(active) ? active : 0)
    }

    // MARK: Locations

    public static func locations(_ v: JSONValue?) -> [SourceLocation] {
        guard let v, !v.isNull else { return [] }
        let list = v.arrayValue ?? [v]
        return list.compactMap { l in
            if let uri = l["uri"]?.stringValue, let p = path(forURI: uri) {
                return SourceLocation(path: p, range: range(l["range"]) ?? zeroRange)
            }
            if let uri = l["targetUri"]?.stringValue, let p = path(forURI: uri) {
                let r = range(l["targetSelectionRange"]) ?? range(l["targetRange"]) ?? zeroRange
                return SourceLocation(path: p, range: r)
            }
            return nil
        }
    }

    static let zeroRange = MokaCore.TextRange(start: TextPosition(line: 0, character: 0), end: TextPosition(line: 0, character: 0))

    // MARK: Hover

    public static func hover(_ v: JSONValue?) -> String? {
        guard let c = v?["contents"] else { return nil }
        func one(_ x: JSONValue) -> String? {
            if let s = x.stringValue { return s }
            if let value = x["value"]?.stringValue {
                if let lang = x["language"]?.stringValue { return "```\(lang)\n\(value)\n```" }
                return value
            }
            return nil
        }
        let text: String?
        if let a = c.arrayValue { text = a.compactMap(one).joined(separator: "\n\n") } else { text = one(c) }
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    // MARK: Symbols

    public static func symbolKind(_ n: Int?) -> SymbolInfo.Kind {
        switch n {
        case 5, 23: return .class
        case 6, 9: return .method
        case 7, 8: return .property
        case 10: return .enum
        case 22: return .constant
        case 11: return .interface
        case 12: return .function
        case 14: return .constant
        default: return .other
        }
    }

    private static func isMember(_ k: SymbolInfo.Kind) -> Bool { k == .method || k == .property || k == .constant }

    /// Maps documentSymbol results (hierarchical DocumentSymbol[] or flat SymbolInformation[]), flattened.
    public static func documentSymbols(_ v: JSONValue?, path: String) -> [SymbolInfo] {
        var out: [SymbolInfo] = []
        func walk(_ s: JSONValue, parent: String?, parentKind: SymbolInfo.Kind?) {
            guard let name = s["name"]?.stringValue else { return }
            let kind = symbolKind(s["kind"]?.intValue)
            if s["location"] != nil {
                // SymbolInformation
                let loc = locations(s["location"]).first ?? SourceLocation(path: path, range: zeroRange)
                out.append(SymbolInfo(name: name, qualifiedName: qualify(container: s["containerName"]?.stringValue, name: name, kind: kind),
                                      kind: kind, location: loc))
                return
            }
            let r = range(s["selectionRange"]) ?? range(s["range"]) ?? zeroRange
            let q: String
            if let parent, !parent.isEmpty { q = parent + (isMember(kind) ? "::" : "\\") + name } else { q = name }
            out.append(SymbolInfo(name: name, qualifiedName: q, kind: kind, location: SourceLocation(path: path, range: r)))
            for child in s["children"]?.arrayValue ?? [] { walk(child, parent: q, parentKind: kind) }
        }
        for s in v?.arrayValue ?? [] { walk(s, parent: nil, parentKind: nil) }
        return out
    }

    public static func workspaceSymbols(_ v: JSONValue?) -> [SymbolInfo] {
        (v?.arrayValue ?? []).compactMap { s in
            guard let name = s["name"]?.stringValue,
                  let uri = s["location"]?["uri"]?.stringValue, let p = path(forURI: uri) else { return nil }
            let kind = symbolKind(s["kind"]?.intValue)
            let r = range(s["location"]?["range"]) ?? zeroRange
            return SymbolInfo(name: name, qualifiedName: qualify(container: s["containerName"]?.stringValue, name: name, kind: kind),
                              kind: kind, location: SourceLocation(path: p, range: r))
        }
    }

    static func qualify(container: String?, name: String, kind: SymbolInfo.Kind) -> String {
        guard let c = container, !c.isEmpty else { return name }
        if isMember(kind) { return "\(c)::\(name)" }
        return c.contains("\\") ? "\(c)\\\(name)" : "\(c).\(name)"
    }

    // MARK: Workspace edits

    /// Extracts `changes` / `documentChanges` text edits keyed by absolute path.
    public static func workspaceEdit(_ v: JSONValue?) -> [String: [(MokaCore.TextRange, String)]] {
        var out: [String: [(MokaCore.TextRange, String)]] = [:]
        func edits(_ a: [JSONValue]?) -> [(MokaCore.TextRange, String)] {
            (a ?? []).compactMap { e in
                guard let r = range(e["range"]), let t = e["newText"]?.stringValue else { return nil }
                return (r, t)
            }
        }
        if let changes = v?["changes"]?.objectValue {
            for (uri, list) in changes {
                if let p = path(forURI: uri) { out[p, default: []] += edits(list.arrayValue) }
            }
        }
        for dc in v?["documentChanges"]?.arrayValue ?? [] {
            if let uri = dc["textDocument"]?["uri"]?.stringValue, let p = path(forURI: uri) {
                out[p, default: []] += edits(dc["edits"]?.arrayValue)
            }
        }
        return out
    }
}


/// A quick-fix / refactoring offered by the server (LSP CodeAction or bare Command).
public struct CodeAction: Sendable {
    public var title: String
    public var kind: String?
    public var isPreferred: Bool
    public var edit: [String: [(MokaCore.TextRange, String)]]
    public var command: (name: String, arguments: JSONValue?)?
    /// Original JSON, needed for codeAction/resolve.
    public var raw: JSONValue?

    public init?(json: JSONValue) {
        guard let title = json["title"]?.stringValue else { return nil }
        self.title = title
        self.raw = json
        // A bare Command has "command" as a string.
        if let cmd = json["command"]?.stringValue {
            kind = nil; isPreferred = false; edit = [:]
            command = (cmd, json["arguments"])
            return
        }
        kind = json["kind"]?.stringValue
        isPreferred = json["isPreferred"]?.boolValue ?? false
        edit = LSPMapping.workspaceEdit(json["edit"])
        if let c = json["command"], let name = c["command"]?.stringValue { command = (name, c["arguments"]) } else { command = nil }
    }
}
