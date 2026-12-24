import Foundation

/// What a project's `.editorconfig` files say about one file (editorconfig.org). nil: nothing said, Moka's settings hold.
public struct EditorConfig: Equatable, Sendable {
    public var insertSpaces: Bool?
    /// Columns of one step of indentation. Moka shows tabs as wide as it indents.
    public var width: Int?
    public var lineEnding: String?
    public var trimsTrailingSpace: Bool?
    public var endsWithNewline: Bool?

    public init(insertSpaces: Bool? = nil, width: Int? = nil, lineEnding: String? = nil, trimsTrailingSpace: Bool? = nil, endsWithNewline: Bool? = nil) {
        self.insertSpaces = insertSpaces; self.width = width; self.lineEnding = lineEnding
        self.trimsTrailingSpace = trimsTrailingSpace; self.endsWithNewline = endsWithNewline
    }

    public static let fileName = ".editorconfig"

    // MARK: Reading

    private struct File { var date: Date?, isRoot = false, sections: [(pattern: String, values: [String: String])] = [] }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var read: [String: File] = [:]

    /// The rules for a file: those of the folders above it, up to a `root = true`, where the nearest goes first.
    public static func rules(forFile path: String) -> EditorConfig {
        var values: [String: String] = [:]
        var files: [(folder: String, file: File)] = []
        var folder = (path as NSString).deletingLastPathComponent
        while true {
            if let f = file(in: folder) {
                files.append((folder, f))
                if f.isRoot { break }
            }
            guard folder.count > 1 else { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        for (folder, file) in files.reversed() {
            let inside = String(path.dropFirst(folder == "/" ? 1 : folder.count + 1))
            for s in file.sections where matches(s.pattern, inside) { values.merge(s.values) { $1 } }
        }
        return EditorConfig(values)
    }

    private static func file(in folder: String) -> File? {
        let path = (folder as NSString).appendingPathComponent(fileName)
        guard let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let known = read[path], known.date == date { return known }
        var f = parse((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
        f.date = date
        read[path] = f
        return f
    }

    private static func parse(_ text: String) -> File {
        var f = File()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces.union(["\u{FEFF}"]))
            guard let first = line.first, first != "#", first != ";" else { continue }
            if first == "[", let end = line.lastIndex(of: "]") {
                f.sections.append((String(line[line.index(after: line.startIndex)..<end]), [:]))
            } else if let eq = line.firstIndex(of: "=") {
                let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                var value = String(line[line.index(after: eq)...])
                if let note = value.range(of: #"\s[#;]"#, options: .regularExpression) { value = String(value[..<note.lowerBound]) }
                value = value.trimmingCharacters(in: .whitespaces).lowercased()
                if f.sections.isEmpty { if key == "root" { f.isRoot = value == "true" } }
                else { f.sections[f.sections.count - 1].values[key] = value }
            }
        }
        return f
    }

    private init(_ v: [String: String]) {
        switch v["indent_style"] { case "space": insertSpaces = true; case "tab": insertSpaces = false; default: break }
        let tab = v["tab_width"].flatMap(Int.init), size = v["indent_size"].flatMap(Int.init)
        width = (insertSpaces == false ? tab ?? size : size ?? tab).flatMap { (1...16).contains($0) ? $0 : nil }
        lineEnding = v["end_of_line"].flatMap { ["lf": "\n", "crlf": "\r\n", "cr": "\r"][$0] }
        trimsTrailingSpace = v["trim_trailing_whitespace"].flatMap(Bool.init)
        endsWithNewline = v["insert_final_newline"].flatMap(Bool.init)
    }

    // MARK: Patterns

    /// Whether a section's pattern takes in a file, by its path from the folder of the `.editorconfig`.
    static func matches(_ pattern: String, _ path: String) -> Bool {
        var glob = pattern
        if glob.hasPrefix("/") { glob.removeFirst() } else if !glob.contains("/") { glob = "**/" + glob }
        return path.range(of: "^" + regex(Array(glob)) + "$", options: .regularExpression) != nil
    }

    private static func regex(_ g: [Character]) -> String {
        var out = "", i = 0
        func escaped(_ c: Character) -> String { NSRegularExpression.escapedPattern(for: String(c)) }
        while i < g.count {
            switch g[i] {
            case "\\" where i + 1 < g.count: i += 1; out += escaped(g[i])
            case "*":
                if i + 1 < g.count, g[i + 1] == "*" {
                    i += 1
                    if i + 1 < g.count, g[i + 1] == "/", i < 2 || g[i - 2] == "/" { i += 1; out += "(?:.*/)?" } else { out += ".*" }
                } else { out += "[^/]*" }
            case "?": out += "[^/]"
            case "[":
                guard let end = g[(i + 1)...].firstIndex(of: "]"), end > i + 1, !g[i..<end].contains("/") else { out += "\\["; break }
                var set = String(g[(i + 1)..<end]).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[")
                if set.hasPrefix("!") { set = "^" + set.dropFirst() }
                out += "[\(set)]"; i = end
            case "{":
                var depth = 0, parts: [[Character]] = [[]], end: Int?
                for j in i..<g.count {
                    if g[j] == "{" { depth += 1; if depth == 1 { continue } }
                    if g[j] == "}" { depth -= 1; if depth == 0 { end = j; break } }
                    if g[j] == ",", depth == 1 { parts.append([]) } else { parts[parts.count - 1].append(g[j]) }
                }
                guard let end else { out += "\\{"; break }
                let bounds = String(parts[0]).components(separatedBy: "..").compactMap(Int.init)
                if parts.count > 1 { out += "(?:" + parts.map(regex).joined(separator: "|") + ")" }
                else if bounds.count == 2, abs(bounds[0] - bounds[1]) <= 10_000 {
                    out += "(?:" + (min(bounds[0], bounds[1])...max(bounds[0], bounds[1])).map(String.init).joined(separator: "|") + ")"
                } else { out += "\\{" + regex(parts[0]) + "\\}" }
                i = end
            default: out += escaped(g[i])
            }
            i += 1
        }
        return out
    }

    // MARK: Using them

    public func applied(to settings: AppSettings) -> AppSettings {
        var s = settings
        if let insertSpaces { s.insertSpaces = insertSpaces }
        if let width { s.tabWidth = width }
        return s
    }

    /// The text as it is to be written, and where a caret (UTF-16) in the old one is then.
    public func saved(_ text: String, caret: Int = 0) -> (text: String, caret: Int) {
        guard lineEnding != nil || trimsTrailingSpace == true || endsWithNewline != nil else { return (text, caret) }
        let old = Array(text.utf16)
        var new: [UInt16] = [], moved: Int?
        new.reserveCapacity(old.count + 2)
        let ending = lineEnding.map { Array($0.utf16) }
        var i = 0, lastEnding: [UInt16]?
        while i < old.count || i == 0 {
            var end = i
            while end < old.count, old[end] != 10, old[end] != 13 { end += 1 }
            var kept = end
            if trimsTrailingSpace == true { while kept > i, old[kept - 1] == 32 || old[kept - 1] == 9 { kept -= 1 } }
            if moved == nil, caret <= end { moved = new.count + min(caret, kept) - i }
            new += old[i..<kept]
            guard end < old.count else { break }
            let next = old[end] == 13 && end + 1 < old.count && old[end + 1] == 10 ? end + 2 : end + 1
            lastEnding = ending ?? Array(old[end..<next])
            new += lastEnding!
            i = next
            if i == old.count { break }
        }
        if endsWithNewline == true, let last = new.last, last != 10, last != 13 { new += lastEnding ?? ending ?? [10] }
        if endsWithNewline == false { while let last = new.last, last == 10 || last == 13 { new.removeLast() } }
        return (String(decoding: new, as: UTF16.self), min(max(0, moved ?? new.count), new.count))
    }
}
