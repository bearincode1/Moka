import Foundation
import MokaCore

public enum PHPFramework: String, Sendable { case laravel, symfony, none }

/// Laravel / Symfony awareness: resolves framework string references (routes, config, views, templates, ...) to source locations.
public final class FrameworkNavigator: @unchecked Sendable {
    struct Entry { var path: String; var line: Int; var col: Int; var len: Int }

    private struct StrCtx {
        var value: String
        var prefix: String      // typed so far (up to cursor)
        var call: String
        var qualifier: String
        var openIdx: Int
        var contentEnd: Int
    }

    private enum Target { case laravelRoute, config, view, env, trans, asset, template, sfRoute, param }

    let root: String
    let lock = NSLock()

    private var _framework: PHPFramework?
    private var _laravelRoutes: [String: Entry]?
    private var _configKeys: [String: Entry]?
    private var _views: [String: String]?
    private var _env: [String: Entry]?
    private var _trans: [String: [Entry]]?
    private var _templates: [String: String]?
    private var _sfRoutes: [String: Entry]?
    private var _services: [String: Entry]?
    private var _params: [String: Entry]?
    var _migrations: [String: [MigrationColumn]]?

    public init(root: String) { self.root = (root as NSString).standardizingPath }

    /// Counts the times something was forgotten, so a scan that began before does not store what it read.
    var generation = 0

    /// Forgets what was read from the folders `paths` (absolute) are in, and nothing else: a change to a controller must
    /// not make the next completion scan routes, views and translations again.
    public func refresh(changed paths: [String]) {
        let rels = paths.map(relPath)
        func touched(_ folders: String...) -> Bool { rels.contains { r in folders.contains { r.hasPrefix($0 + "/") } } }
        if rels.contains(where: { ["composer.json", "artisan", "bin/console"].contains($0) }) { return refresh() }
        lock.lock(); defer { lock.unlock() }
        let config = touched("config"), source = rels.contains { $0.hasPrefix("src/") && $0.hasSuffix(".php") }
        if touched("routes") { _laravelRoutes = nil }
        if config { _configKeys = nil; _services = nil; _params = nil }
        if config || source { _sfRoutes = nil }
        if touched("resources/views") { _views = nil }
        if touched("lang", "resources/lang", "translations") { _trans = nil }
        if touched("templates") { _templates = nil }
        if touched("database") { _migrations = nil }
        if rels.contains(where: { ($0 as NSString).lastPathComponent.hasPrefix(".env") }) { _env = nil }
        generation += 1
    }

    public func refresh() {
        lock.lock(); defer { lock.unlock() }
        generation += 1
        _framework = nil; _laravelRoutes = nil; _configKeys = nil; _views = nil; _env = nil; _trans = nil
        _templates = nil; _sfRoutes = nil; _services = nil; _params = nil; _migrations = nil
    }

    public var framework: PHPFramework {
        lock.lock(); defer { lock.unlock() }
        if let f = _framework { return f }
        var result = PHPFramework.none
        if let s = try? String(contentsOfFile: path("composer.json"), encoding: .utf8) {
            if s.contains("laravel/framework") { result = .laravel }
            else if s.contains("symfony/framework-bundle") { result = .symfony }
        }
        if result == .none {
            let fm = FileManager.default
            if fm.fileExists(atPath: path("artisan")) { result = .laravel }
            else if fm.fileExists(atPath: path("bin/console")) { result = .symfony }
        }
        _framework = result
        return result
    }

    // MARK: Paths and helpers

    func path(_ rel: String) -> String { (root as NSString).appendingPathComponent(rel) }

    private func relPath(_ p: String) -> String {
        p.hasPrefix(root + "/") ? String(p.dropFirst(root.count + 1)) : p
    }

    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }

    func listFiles(_ rel: String, maxDepth: Int = 12, _ include: (String) -> Bool) -> [String] {
        let base = path(rel)
        guard let en = FileManager.default.enumerator(atPath: base) else { return [] }
        var out: [String] = []
        for case let f as String in en {
            if f.split(separator: "/").count > maxDepth { en.skipDescendants(); continue }
            if include(f) { out.append(f) }
        }
        return out.sorted()
    }

    struct LineIndex {
        var starts: [Int] = [0]
        init(_ u: [UInt16]) { for (i, c) in u.enumerated() where c == 10 { starts.append(i + 1) } }
        func pos(_ off: Int) -> (Int, Int) {
            var lo = 0, hi = starts.count - 1
            while lo < hi { let m = (lo + hi + 1) / 2; if starts[m] <= off { lo = m } else { hi = m - 1 } }
            return (lo, off - starts[lo])
        }
    }

    private func location(_ e: Entry) -> SourceLocation {
        SourceLocation(path: e.path, range: TextRange(start: TextPosition(line: e.line, character: e.col),
                                                     end: TextPosition(line: e.line, character: e.col + e.len)))
    }
    private func fileLocation(_ p: String) -> SourceLocation {
        SourceLocation(path: p, range: TextRange(start: TextPosition(line: 0, character: 0), end: TextPosition(line: 0, character: 0)))
    }

    // MARK: Scanners

    /// Finds `'key' =>` entries in a PHP array file, producing dotted paths.
    private func scanPHPArrayKeys(_ text: String, file: String, prefix: String? = nil) -> [String: Entry] {
        let u = Array(text.utf16)
        let li = LineIndex(u)
        let n = u.count
        var out: [String: Entry] = [:]
        var stack: [String?] = []
        var pending: String?
        var i = 0
        func isWS(_ c: UInt16) -> Bool { c <= 32 }
        while i < n {
            let c = u[i]
            if isWS(c) { i += 1; continue }
            if c == 47 && i + 1 < n && u[i + 1] == 47 || c == 35 { while i < n, u[i] != 10 { i += 1 }; continue }
            if c == 47 && i + 1 < n && u[i + 1] == 42 {
                i += 2
                while i + 1 < n, !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                i += 2; continue
            }
            if c == 39 || c == 34 {
                var j = i + 1
                while j < n, u[j] != c { if u[j] == 92 { j += 1 }; j += 1 }
                let end = min(j, n)
                let content = String(utf16CodeUnits: Array(u[(i + 1)..<min(end, n)]), count: max(0, min(end, n) - i - 1))
                var k = min(j + 1, n)
                while k < n, isWS(u[k]) { k += 1 }
                if k + 1 < n, u[k] == 61, u[k + 1] == 62 {
                    var parts = stack.compactMap { $0 }
                    if let prefix { parts.insert(prefix, at: 0) }
                    parts.append(content)
                    let key = parts.joined(separator: ".")
                    let (l, col) = li.pos(i + 1)
                    if out[key] == nil { out[key] = Entry(path: file, line: l, col: col, len: content.utf16.count) }
                    pending = content
                }
                i = j + 1
                continue
            }
            switch c {
            case 91, 40: stack.append(pending); pending = nil
            case 93, 41: _ = stack.popLast(); pending = nil
            case 44: pending = nil
            default: break
            }
            i += 1
        }
        return out
    }

    private func scanLaravelRoutesFile(_ file: String, _ text: String, into out: inout [String: Entry]) {
        let ns = text as NSString
        let u = Array(text.utf16)
        let li = LineIndex(u)
        struct Group { var prefix: String; var range: NSRange }
        var groups: [Group] = []
        func braceEnd(from: Int) -> Int? {
            var j = from
            var d = 0
            while j < u.count {
                if u[j] == 39 || u[j] == 34 { let q = u[j]; j += 1; while j < u.count, u[j] != q { if u[j] == 92 { j += 1 }; j += 1 } }
                else if u[j] == 123 { d += 1 }
                else if u[j] == 125 { d -= 1; if d == 0 { return j } }
                j += 1
            }
            return nil
        }
        func findOpenBrace(from: Int, limit: Int) -> Int? {
            var j = from
            while j < min(u.count, from + limit) { if u[j] == 123 { return j }; if u[j] == 59 { return nil }; j += 1 }
            return nil
        }
        let nameRe = try! NSRegularExpression(pattern: #"(?:->|::)\s*name\s*\(\s*(['"])([^'"]*)\1\s*\)"#)
        var plain: [(name: String, range: NSRange)] = []
        for m in nameRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let nameRange = m.range(at: 2)
            let name = ns.substring(with: nameRange)
            let end = m.range.location + m.range.length
            let tail = ns.substring(with: NSRange(location: end, length: min(500, ns.length - end)))
            var seg = tail
            if let r = seg.firstIndex(where: { $0 == ";" || $0 == "{" }) { seg = String(seg[..<r]) }
            if seg.range(of: #"group\s*\("#, options: .regularExpression) != nil, let gr = tail.range(of: "group") {
                let gpos = end + tail.distance(from: tail.startIndex, to: gr.lowerBound)
                if let ob = findOpenBrace(from: gpos, limit: 300), let ce = braceEnd(from: ob) {
                    groups.append(Group(prefix: name, range: NSRange(location: ob, length: ce - ob)))
                    continue
                }
            }
            plain.append((name, nameRange))
        }
        let asRe = try! NSRegularExpression(pattern: #"group\s*\(\s*\[([^\]]*)\]\s*,\s*(?:static\s+)?(?:function|fn)"#)
        for m in asRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let args = ns.substring(with: m.range(at: 1))
            if let r = args.range(of: #"['"]as['"]\s*=>\s*['"]([^'"]*)['"]"#, options: .regularExpression) {
                let piece = String(args[r])
                let pre = piece.components(separatedBy: CharacterSet(charactersIn: "'\"")).filter { !$0.isEmpty && !$0.contains("=") }
                let value = pre.count >= 2 ? pre[1] : ""
                let start = m.range.location + m.range.length
                if let ob = findOpenBrace(from: start - 1, limit: 100) ?? findOpenBrace(from: start, limit: 200), let ce = braceEnd(from: ob) {
                    groups.append(Group(prefix: value, range: NSRange(location: ob, length: ce - ob)))
                }
            }
        }
        func prefixAt(_ loc: Int) -> String {
            groups.filter { loc > $0.range.location && loc < $0.range.location + $0.range.length }
                .sorted { $0.range.location < $1.range.location }.map { $0.prefix }.joined()
        }
        for p in plain {
            let full = prefixAt(p.range.location) + p.name
            let (l, c) = li.pos(p.range.location)
            if out[full] == nil { out[full] = Entry(path: file, line: l, col: c, len: p.range.length) }
        }
        let resRe = try! NSRegularExpression(pattern: #"(apiResource|resource)\s*\(\s*(['"])([^'"]+)\2"#)
        for m in resRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let kind = ns.substring(with: m.range(at: 1))
            let base = ns.substring(with: m.range(at: 3))
            let actions = kind == "apiResource" ? ["index", "store", "show", "update", "destroy"]
                : ["index", "create", "store", "show", "edit", "update", "destroy"]
            let (l, c) = li.pos(m.range(at: 3).location)
            for a in actions {
                let key = prefixAt(m.range.location) + base + "." + a
                if out[key] == nil { out[key] = Entry(path: file, line: l, col: c, len: m.range(at: 3).length) }
            }
        }
    }

    private func laravelRoutes() -> [String: Entry] {
        lock.lock(); if let r = _laravelRoutes { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        for f in listFiles("routes", { $0.hasSuffix(".php") }) {
            let p = path("routes/" + f)
            if let t = read(p) { scanLaravelRoutesFile(p, t, into: &out) }
        }
        lock.lock(); if started == generation { _laravelRoutes = out }; lock.unlock()
        return out
    }

    private func configKeys() -> [String: Entry] {
        lock.lock(); if let r = _configKeys { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        for f in listFiles("config", { $0.hasSuffix(".php") }) {
            let p = path("config/" + f)
            let name = String(f.dropLast(4)).replacingOccurrences(of: "/", with: ".")
            if out[name] == nil { out[name] = Entry(path: p, line: 0, col: 0, len: 0) }
            if let t = read(p) { out.merge(scanPHPArrayKeys(t, file: p, prefix: name)) { a, _ in a } }
        }
        lock.lock(); if started == generation { _configKeys = out }; lock.unlock()
        return out
    }

    private func views() -> [String: String] {
        lock.lock(); if let r = _views { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: String] = [:]
        for f in listFiles("resources/views", { $0.hasSuffix(".php") }) {
            var n = f
            if n.hasSuffix(".blade.php") { n = String(n.dropLast(10)) } else { n = String(n.dropLast(4)) }
            out[n.replacingOccurrences(of: "/", with: ".")] = path("resources/views/" + f)
        }
        lock.lock(); if started == generation { _views = out }; lock.unlock()
        return out
    }

    private func envKeys() -> [String: Entry] {
        lock.lock(); if let r = _env { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        for name in [".env", ".env.local", ".env.example", ".env.dist"] {
            let p = path(name)
            guard let t = read(p) else { continue }
            for (ln, line) in t.components(separatedBy: "\n").enumerated() {
                var s = Substring(line)
                var lead = 0
                while s.first == " " || s.first == "\t" { s = s.dropFirst(); lead += 1 }
                if s.hasPrefix("export ") { s = s.dropFirst(7); lead += 7 }
                if s.hasPrefix("#") { continue }
                guard let eq = s.firstIndex(of: "=") else { continue }
                let key = String(s[..<eq]).trimmingCharacters(in: .whitespaces)
                if key.isEmpty || out[key] != nil { continue }
                out[key] = Entry(path: p, line: ln, col: lead, len: key.utf16.count)
            }
        }
        lock.lock(); if started == generation { _env = out }; lock.unlock()
        return out
    }

    private func translations() -> [String: [Entry]] {
        lock.lock(); if let r = _trans { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: [Entry]] = [:]
        for base in ["lang", "resources/lang"] {
            for f in listFiles(base, maxDepth: 4, { $0.hasSuffix(".php") || $0.hasSuffix(".json") }) {
                let p = path(base + "/" + f)
                guard let t = read(p) else { continue }
                if f.hasSuffix(".json") {
                    let u = Array(t.utf16); let li = LineIndex(u)
                    let re = try! NSRegularExpression(pattern: #""((?:[^"\\]|\\.)+)"\s*:"#)
                    for m in re.matches(in: t, range: NSRange(location: 0, length: u.count)) {
                        let r = m.range(at: 1)
                        let key = (t as NSString).substring(with: r)
                        let (l, c) = li.pos(r.location)
                        out[key, default: []].append(Entry(path: p, line: l, col: c, len: r.length))
                    }
                } else {
                    let comps = f.split(separator: "/")
                    guard comps.count >= 2 else { continue }   // locale/file.php
                    let file = String(comps.last!.dropLast(4))
                    let sub = comps.dropFirst().dropLast().map(String.init)
                    let pfx = (sub + [file]).joined(separator: ".")
                    for (k, e) in scanPHPArrayKeys(t, file: p, prefix: pfx) { out[k, default: []].append(e) }
                }
            }
        }
        lock.lock(); if started == generation { _trans = out }; lock.unlock()
        return out
    }

    private func templates() -> [String: String] {
        lock.lock(); if let r = _templates { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: String] = [:]
        for f in listFiles("templates", { $0.hasSuffix(".twig") }) { out[f] = path("templates/" + f) }
        lock.lock(); if started == generation { _templates = out }; lock.unlock()
        return out
    }

    private func yamlKey(_ line: String) -> (key: String, col: Int, indent: Int)? {
        let chars = Array(line.utf16)
        var i = 0
        while i < chars.count, chars[i] == 32 { i += 1 }
        let indent = i
        guard i < chars.count, chars[i] != 35, chars[i] != 45 else { return nil }
        if chars[i] == 39 || chars[i] == 34 {
            let q = chars[i]
            var j = i + 1
            while j < chars.count, chars[j] != q { j += 1 }
            guard j < chars.count, j + 1 < chars.count, chars[j + 1] == 58 else { return nil }
            return (String(utf16CodeUnits: Array(chars[(i + 1)..<j]), count: j - i - 1), i + 1, indent)
        }
        var j = i
        while j < chars.count {
            if chars[j] == 58, j + 1 == chars.count || chars[j + 1] == 32 { break }
            j += 1
        }
        guard j < chars.count, j > i else { return nil }
        return (String(utf16CodeUnits: Array(chars[i..<j]), count: j - i), i, indent)
    }

    private func scanYamlSection(_ text: String, file: String, section: String, into out: inout [String: Entry]) {
        var inSection = false
        var childIndent: Int?
        for (ln, raw) in text.components(separatedBy: "\n").enumerated() {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            let indent = line.prefix(while: { $0 == " " }).count
            if indent == 0 { inSection = t == section + ":" || t.hasPrefix(section + ": "); childIndent = nil; continue }
            guard inSection else { continue }
            if childIndent == nil { childIndent = indent }
            if indent == childIndent, let k = yamlKey(line), !k.key.hasPrefix("_"), out[k.key] == nil {
                out[k.key] = Entry(path: file, line: ln, col: k.col, len: k.key.utf16.count)
            }
        }
    }

    private func services() -> [String: Entry] {
        lock.lock(); if let r = _services { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        for f in listFiles("config", { ($0.hasSuffix(".yaml") || $0.hasSuffix(".yml")) && $0.contains("services") }) {
            let p = path("config/" + f)
            if let t = read(p) { scanYamlSection(t, file: p, section: "services", into: &out) }
        }
        lock.lock(); if started == generation { _services = out }; lock.unlock()
        return out
    }

    private func parameters() -> [String: Entry] {
        lock.lock(); if let r = _params { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        for f in listFiles("config", { $0.hasSuffix(".yaml") || $0.hasSuffix(".yml") }) {
            let p = path("config/" + f)
            if let t = read(p) { scanYamlSection(t, file: p, section: "parameters", into: &out) }
        }
        lock.lock(); if started == generation { _params = out }; lock.unlock()
        return out
    }

    private func symfonyRoutes() -> [String: Entry] {
        lock.lock(); if let r = _sfRoutes { lock.unlock(); return r }; let started = generation; lock.unlock()
        var out: [String: Entry] = [:]
        // Attributes / annotations
        let routeRe = try! NSRegularExpression(pattern: #"(?:#\[\s*(?:[\w\\]*\\)?Route|@Route)\s*\(([^)]*)\)"#)
        let nameRe = try! NSRegularExpression(pattern: #"name\s*[:=]\s*(['"])([^'"]*)\1"#)
        let declRe = try! NSRegularExpression(pattern: #"\b(class|function)\s+[A-Za-z_]"#)
        for f in listFiles("src", { $0.hasSuffix(".php") }) {
            let p = path("src/" + f)
            guard let t = read(p), t.contains("Route") else { continue }
            let ns = t as NSString
            let li = LineIndex(Array(t.utf16))
            var classPrefix = ""
            for m in routeRe.matches(in: t, range: NSRange(location: 0, length: ns.length)) {
                let argsR = m.range(at: 1)
                let args = ns.substring(with: argsR)
                let end = m.range.location + m.range.length
                var isClass = false
                if let d = declRe.firstMatch(in: t, range: NSRange(location: end, length: ns.length - end)) {
                    isClass = ns.substring(with: d.range(at: 1)) == "class"
                }
                guard let nm = nameRe.firstMatch(in: args, range: NSRange(location: 0, length: (args as NSString).length)) else { continue }
                let nameVal = (args as NSString).substring(with: nm.range(at: 2))
                let abs = argsR.location + nm.range(at: 2).location
                if isClass { classPrefix = nameVal; continue }
                let (l, c) = li.pos(abs)
                let key = classPrefix + nameVal
                if out[key] == nil { out[key] = Entry(path: p, line: l, col: c, len: nm.range(at: 2).length) }
            }
        }
        // YAML routes
        for f in listFiles("config", { ($0.hasSuffix(".yaml") || $0.hasSuffix(".yml")) && ($0.hasPrefix("routes")) }) {
            let p = path("config/" + f)
            guard let t = read(p) else { continue }
            let lines = t.components(separatedBy: "\n")
            var i = 0
            while i < lines.count {
                let line = lines[i]
                if !line.isEmpty, line.first != " ", line.first != "#", line.first != "-", let k = yamlKey(line), k.indent == 0 {
                    var hasPath = false
                    var j = i + 1
                    while j < lines.count, lines[j].isEmpty || lines[j].first == " " || lines[j].first == "#" {
                        let tr = lines[j].trimmingCharacters(in: .whitespaces)
                        if tr.hasPrefix("path:") { hasPath = true }
                        j += 1
                    }
                    if hasPath && out[k.key] == nil { out[k.key] = Entry(path: p, line: i, col: k.col, len: k.key.utf16.count) }
                    i = j
                } else { i += 1 }
            }
        }
        lock.lock(); if started == generation { _sfRoutes = out }; lock.unlock()
        return out
    }

    // MARK: Context detection

    private static let twigTags: Set<String> = ["extends", "include", "embed", "import", "from", "use", "form_theme"]

    private func stringContext(_ u: [UInt16], offset: Int, language: Language) -> StrCtx? {
        guard offset >= 0, offset <= u.count else { return nil }
        var open = offset - 1
        var q: UInt16 = 0
        while open >= 0, offset - open < 300 {
            let c = u[open]
            if c == 10 { return nil }
            if c == 39 || c == 34 { if open > 0, u[open - 1] == 92 { open -= 1; continue }; q = c; break }
            open -= 1
        }
        guard q != 0, open >= 0 else { return nil }
        var close = offset
        while close < u.count, u[close] != q, u[close] != 10 { close += 1 }
        func isWS(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }
        func isW(_ c: UInt16) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || (c >= 48 && c <= 57) }
        var j = open - 1
        var steps = 0
        while j >= 0, isWS(u[j]), steps < 200 { j -= 1; steps += 1 }
        guard j >= 0 else { return nil }
        var call = ""
        var qualifier = ""
        func readWordBack(_ end: Int) -> (String, Int) {
            var b = end
            while b >= 0, isW(u[b]) { b -= 1 }
            let slice = Array(u[(b + 1)...end])
            return (String(utf16CodeUnits: slice, count: slice.count), b)
        }
        if u[j] == 40 {
            j -= 1
            while j >= 0, isWS(u[j]) { j -= 1 }
            guard j >= 0, isW(u[j]) else { return nil }
            let (w, b) = readWordBack(j)
            call = w
            var k = b
            if k >= 0, u[k] == 64 { call = "@" + w; k -= 1 }
            else {
                while k >= 0, isWS(u[k]) { k -= 1 }
                if k >= 1, u[k] == 62, u[k - 1] == 45 { qualifier = "->" }
                else if k >= 1, u[k] == 58, u[k - 1] == 58 {
                    var m = k - 2
                    while m >= 0, isWS(u[m]) { m -= 1 }
                    if m >= 0, isW(u[m]) { qualifier = readWordBack(m).0 }
                }
            }
        } else if language == .twig, isW(u[j]) {
            let (w, b) = readWordBack(j)
            var k = b
            while k >= 0, isWS(u[k]) { k -= 1 }
            guard Self.twigTags.contains(w), k >= 1, u[k] == 37 || u[k] == 45 else { return nil }
            call = w
        } else { return nil }
        let value = String(utf16CodeUnits: Array(u[(open + 1)..<close]), count: close - open - 1)
        let prefix = String(utf16CodeUnits: Array(u[(open + 1)..<offset]), count: offset - open - 1)
        return StrCtx(value: value, prefix: prefix, call: call, qualifier: qualifier, openIdx: open, contentEnd: close)
    }

    private func classify(_ c: StrCtx) -> Target? {
        let fw = framework
        let lara = fw != .symfony, sf = fw != .laravel
        let n = c.call, qual = c.qualifier
        if lara {
            switch n {
            case "route", "to_route": return .laravelRoute
            case "config": return .config
            case "view", "@include", "@includeIf", "@extends", "@component", "@each", "@includeUnless": return .view
            case "make", "first", "exists": if qual == "View" { return .view }
            case "env": return .env
            case "__", "trans", "trans_choice", "@lang", "@choice": return .trans
            case "asset": return .asset
            case "get", "has", "string", "integer", "boolean", "array":
                if qual == "Config" { return .config }
                if qual == "Lang" { return .trans }
                if qual == "Env" { return .env }
            default: break
            }
        }
        if sf {
            switch n {
            case "render", "renderView", "renderBlock", "renderForm", "stream", "include", "embed", "source", "Template",
                 "extends", "import", "from", "use", "form_theme": return .template
            case "path", "url", "generateUrl", "redirectToRoute": return .sfRoute
            case "getParameter", "hasParameter": return .param
            default: break
            }
        }
        return nil
    }

    // MARK: Definitions

    public func definitions(in text: String, path filePath: String, language: Language, offset: Int) -> [SourceLocation] {
        let u = Array(text.utf16)
        if language == .yaml { return yamlDefinitions(u, offset: offset) }
        if language == .blade || language == .html, let comp = bladeComponent(u, offset: offset) {
            return componentLocations(comp)
        }
        guard let ctx = stringContext(u, offset: offset, language: language), let target = classify(ctx) else { return [] }
        return resolve(target, ctx.value)
    }

    private func resolve(_ target: Target, _ value: String) -> [SourceLocation] {
        let fm = FileManager.default
        switch target {
        case .laravelRoute:
            return laravelRoutes()[value].map { [location($0)] } ?? []
        case .config:
            let keys = configKeys()
            if let e = keys[value] { return [location(e)] }
            var parts = value.split(separator: ".").map(String.init)
            while parts.count > 1 {
                parts.removeLast()
                if let e = keys[parts.joined(separator: ".")] { return [location(e)] }
            }
            return []
        case .view:
            if let p = views()[value] { return [fileLocation(p)] }
            return []
        case .env:
            return envKeys()[value].map { [location($0)] } ?? []
        case .trans:
            let t = translations()
            if let es = t[value] { return es.map(location) }
            var parts = value.split(separator: ".").map(String.init)
            while parts.count > 1 {
                parts.removeLast()
                if let es = t[parts.joined(separator: ".")] { return es.map(location) }
            }
            return []
        case .asset:
            let p = path("public/" + value)
            return fm.fileExists(atPath: p) ? [fileLocation(p)] : []
        case .template:
            if let p = templates()[value] { return [fileLocation(p)] }
            return []
        case .sfRoute:
            return symfonyRoutes()[value].map { [location($0)] } ?? []
        case .param:
            return parameters()[value].map { [location($0)] } ?? []
        }
    }

    private func bladeComponent(_ u: [UInt16], offset: Int) -> String? {
        guard offset >= 0, offset <= u.count else { return nil }
        var s = offset
        func ok(_ c: UInt16) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c == 95 || c == 46 || c == 45 || c == 58 }
        while s > 0, ok(u[s - 1]) { s -= 1 }
        guard s >= 1, s + 1 < u.count, u[s] == 120, u[s + 1] == 45, u[s - 1] == 60 || (s >= 3 && u[s - 1] == 47 && u[s - 2] == 60) else { return nil }
        s += 2
        var e = offset
        while e < u.count, ok(u[e]) { e += 1 }
        return String(utf16CodeUnits: Array(u[s..<e]), count: e - s)
    }

    private func componentLocations(_ name: String) -> [SourceLocation] {
        var out: [SourceLocation] = []
        let fm = FileManager.default
        let dotted = name.replacingOccurrences(of: ".", with: "/")
        for ext in [".blade.php"] {
            let p = path("resources/views/components/" + dotted + ext)
            if fm.fileExists(atPath: p) { out.append(fileLocation(p)) }
            let idx = path("resources/views/components/" + dotted + "/index" + ext)
            if fm.fileExists(atPath: idx) { out.append(fileLocation(idx)) }
        }
        let studly = name.split(separator: ".").map { seg in
            seg.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
        }.joined(separator: "/")
        let cp = path("app/View/Components/" + studly + ".php")
        if fm.fileExists(atPath: cp), let t = read(cp) {
            let cls = (studly as NSString).lastPathComponent
            let nsT = t as NSString
            let r = nsT.range(of: "class " + cls)
            if r.location != NSNotFound {
                let pos = t.position(ofUTF16Offset: r.location + 6)
                out.append(SourceLocation(path: cp, range: TextRange(start: pos, end: TextPosition(line: pos.line, character: pos.character + cls.utf16.count))))
            } else { out.append(fileLocation(cp)) }
        }
        return out
    }

    private func yamlDefinitions(_ u: [UInt16], offset: Int) -> [SourceLocation] {
        guard offset >= 0, offset <= u.count else { return [] }
        var ls = offset
        while ls > 0, u[ls - 1] != 10 { ls -= 1 }
        var le = offset
        while le < u.count, u[le] != 10 { le += 1 }
        let line = String(utf16CodeUnits: Array(u[ls..<le]), count: le - ls)
        let col = offset - ls
        let ns = line as NSString
        let full = NSRange(location: 0, length: ns.length)
        let svc = try! NSRegularExpression(pattern: #"@\??([A-Za-z0-9_.\\\-]+)"#)
        for m in svc.matches(in: line, range: full) where col >= m.range.location && col <= m.range.location + m.range.length {
            return services()[ns.substring(with: m.range(at: 1))].map { [location($0)] } ?? []
        }
        let prm = try! NSRegularExpression(pattern: #"%([^%\s]+)%"#)
        for m in prm.matches(in: line, range: full) where col >= m.range.location && col <= m.range.location + m.range.length {
            let v = ns.substring(with: m.range(at: 1))
            if v.hasPrefix("env("), v.hasSuffix(")") {
                var key = String(v.dropFirst(4).dropLast())
                if let c = key.lastIndex(of: ":") { key = String(key[key.index(after: c)...]) }
                return envKeys()[key].map { [location($0)] } ?? []
            }
            return parameters()[v].map { [location($0)] } ?? []
        }
        return []
    }

    // MARK: Completions

    public func completions(in text: String, path filePath: String, language: Language, offset: Int) -> [CompletionItem] {
        let u = Array(text.utf16)
        guard let ctx = stringContext(u, offset: offset, language: language), let target = classify(ctx) else { return [] }
        let start = text.position(ofUTF16Offset: ctx.openIdx + 1)
        let end = text.position(ofUTF16Offset: offset)
        let range = TextRange(start: start, end: end)
        var items: [CompletionItem] = []
        func add(_ label: String, _ file: String, _ kind: CompletionKind) {
            items.append(CompletionItem(label: label, detail: relPath(file), insertText: label, kind: kind, replaceRange: range, sortText: label))
        }
        switch target {
        case .laravelRoute: for (k, e) in laravelRoutes() { add(k, e.path, .constant) }
        case .config: for (k, e) in configKeys() { add(k, e.path, .constant) }
        case .view: for (k, p) in views() { add(k, p, .file) }
        case .env: for (k, e) in envKeys() { add(k, e.path, .constant) }
        case .trans: for (k, es) in translations() { if let e = es.first { add(k, e.path, .constant) } }
        case .asset:
            for f in listFiles("public", maxDepth: 5, { !$0.hasSuffix(".php") && !$0.contains(".DS_Store") && $0.contains(".") }) { add(f, path("public/" + f), .file) }
        case .template: for (k, p) in templates() { add(k, p, .file) }
        case .sfRoute: for (k, e) in symfonyRoutes() { add(k, e.path, .constant) }
        case .param: for (k, e) in parameters() { add(k, e.path, .constant) }
        }
        let pre = ctx.prefix.lowercased()
        if !pre.isEmpty { items = items.filter { $0.label.lowercased().hasPrefix(pre) } }
        return items.sorted { $0.label < $1.label }
    }
}
