import Foundation

/// What a file's text becomes when classes get another name or another namespace. PHP is read token by token and its names
/// resolved as PHP does: a word that only looks like the class stays.
public enum PHPRename {
    /// Bytes of the UTF-8 text, and what takes their place.
    public struct Edit: Equatable, Sendable {
        public var range: Range<Int>, text: String
    }

    public static func apply(_ edits: [Edit], to source: String) -> String {
        var bytes = Array(source.utf8)
        for e in edits.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) { bytes.replaceSubrange(e.range, with: Array(e.text.utf8)) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// - Parameters:
    ///   - classes: full names, old to new.
    ///   - namespace: for a file that moves, its namespace as it was and as it will be.
    ///   - isKnown: whether there is a class of that full name. A file that leaves its namespace has to import those it
    ///     named without saying where they are.
    public static func edits(in source: String, classes: [String: String], namespace: (old: String, new: String)? = nil,
                             isKnown: @escaping (String) -> Bool = { _ in false }) -> [Edit] {
        let bytes = Array(source.utf8), toks = tokenizePHP(bytes, all: true), lower = lowered(classes)
        var out: [Edit] = [], starts: [Int] = []
        // `namespace X;`, and not the `namespace\X` of a name.
        for (i, t) in toks.enumerated() where t.kind == TK.ident && word(bytes, t) == "namespace" {
            if i + 1 < toks.count, toks[i + 1].kind == TK.ident || isPunct(bytes, toks[i + 1], "{") { starts.append(i) }
        }
        for (from, to) in zip([0] + starts, starts + [toks.count]) where from < to {
            var scope = Scope(b: bytes, toks: Array(toks[from..<to]), classes: lower, spelled: Set(classes.keys.map(short)), move: namespace, isKnown: isKnown)
            out += scope.run()
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// Full names in a file that is not PHP: a service in YAML, a template.
    public static func edits(inText source: String, classes: [String: String]) -> [Edit] {
        let bytes = Array(source.utf8), lower = lowered(classes)
        var out: [Edit] = [], i = 0
        while i < bytes.count {
            guard isIdentStart(bytes[i]) else { i += 1; continue }
            var j = i + 1
            while j < bytes.count, isIdentChar(bytes[j]) { j += 1 }
            let raw = String(decoding: bytes[i..<j], as: UTF8.self)
            if raw.contains("\\"), i == 0 || !isWordChar(bytes[i - 1]), let new = renamed(raw, lower) { out.append(Edit(range: i..<j, text: new)) }
            i = j
        }
        return out
    }

    private static func lowered(_ classes: [String: String]) -> [String: String] {
        Dictionary(classes.map { ($0.key.lowercased(), $0.value) }) { a, _ in a }
    }

    /// A full name as it is written in a text, with one `\` or two between its parts and maybe one before.
    static func renamed(_ raw: String, _ classes: [String: String]) -> String? {
        let doubled = raw.contains("\\\\")
        var name = doubled ? raw.replacingOccurrences(of: "\\\\", with: "\\") : raw
        let lead = name.hasPrefix("\\")
        if lead { name.removeFirst() }
        guard name.contains("\\"), let new = classes[name.lowercased()] else { return nil }
        let out = (lead ? "\\" : "") + new
        return doubled ? out.replacingOccurrences(of: "\\", with: "\\\\") : out
    }

    fileprivate static func word(_ b: [UInt8], _ t: PTok) -> String { t.e - t.s > 12 ? "" : String(decoding: b[Int(t.s)..<Int(t.e)], as: UTF8.self).lowercased() }
    fileprivate static func isPunct(_ b: [UInt8], _ t: PTok, _ c: Character) -> Bool { t.kind == TK.punct && b[Int(t.s)] == c.asciiValue }
    static func short(_ name: String) -> String { name.split(separator: "\\").last.map(String.init) ?? name }
    static func parent(_ name: String) -> String { name.lastIndex(of: "\\").map { String(name[..<$0]) } ?? "" }

    /// One namespace of a file, with the imports that count in it.
    private struct Scope {
        let b: [UInt8], toks: [PTok], classes: [String: String], move: (old: String, new: String)?, isKnown: (String) -> Bool
        /// The names of the classes without their namespaces, as they are written.
        let spelled: Set<String>, spelledLower: Set<String>

        struct Import {
            var name: String, alias: String, hasAlias: Bool, tok: PTok, end: Int, group: Int?
            /// The comma after it, in a group.
            var comma: PTok?
        }
        struct Group { var prefix: String, tok: PTok }

        var ns = "", newNS = ""
        var imports: [Import] = [], groups: [Group] = []
        /// By alias in lower case, as it was: the full name, the full name it will have, and the alias it will have.
        var aliases: [String: (old: String, new: String, alias: String)] = [:]
        /// The names that mean something in this file afterwards, and what.
        var taken: [String: String] = [:]
        var added: Set<String> = []
        var inImports: Set<Int> = []
        var importsEnd: Int?
        var out: [Edit] = []

        init(b: [UInt8], toks: [PTok], classes: [String: String], spelled: Set<String>, move: (old: String, new: String)?, isKnown: @escaping (String) -> Bool) {
            self.b = b; self.toks = toks; self.classes = classes; self.move = move; self.isKnown = isKnown
            self.spelled = spelled; spelledLower = Set(spelled.map { $0.lowercased() })
        }

        func text(_ t: PTok) -> String { String(decoding: b[Int(t.s)..<Int(t.e)], as: UTF8.self) }
        func word(_ i: Int) -> String { toks.indices.contains(i) && toks[i].kind == TK.ident ? PHPRename.word(b, toks[i]) : "" }
        func isPunct(_ i: Int, _ c: Character) -> Bool { toks.indices.contains(i) && PHPRename.isPunct(b, toks[i], c) }
        func isIdent(_ i: Int) -> Bool { toks.indices.contains(i) && toks[i].kind == TK.ident }
        mutating func replace(_ t: PTok, _ text: String) { if text != self.text(t) { out.append(Edit(range: Int(t.s)..<Int(t.e), text: text)) } }

        mutating func run() -> [Edit] {
            var body = 0, base = 0
            if word(0) == "namespace" {
                if isIdent(1) { ns = text(toks[1]); body = 2 } else { body = 1 }
                if isPunct(body, "{") { base = 1; body += 1 }
            }
            newNS = move.map { $0.old.lowercased() == ns.lowercased() ? $0.new : ns } ?? ns
            if newNS != ns, isIdent(1) { replace(toks[1], newNS) }
            readImports(from: body, base: base)
            decideAliases(from: body)
            writeImports()
            for i in body..<max(body, toks.count) where toks[i].kind == TK.ident && !inImports.contains(i) { name(at: i) }
            for t in toks where t.kind == TK.string { string(t) }
            for t in toks where t.kind == TK.comment && t.e - t.s > 4 { comment(t) }
            addImports(body: body, base: base)
            return out
        }

        // MARK: Imports

        private mutating func readImports(from start: Int, base: Int) {
            var depth = base, i = start
            while i < toks.count {
                if isPunct(i, "{") { depth += 1 } else if isPunct(i, "}") { depth -= 1 }
                guard depth == base, word(i) == "use", !isPunct(i + 1, "("), i == 0 || toks[i - 1].kind != TK.arrow && toks[i - 1].kind != TK.dcolon else { i += 1; continue }
                let from = i
                i += 1
                let isClass = !(["function", "const"].contains(word(i)) && isIdent(i + 1))
                if !isClass { i += 1 }
                var group: Int?, prefix = "", isLast = false
                while i < toks.count, !isLast {
                    if isPunct(i, ";") || toks[i].kind == TK.close { isLast = true; importsEnd = Int(isPunct(i, ";") ? toks[i].e : toks[i].s) }
                    else if isPunct(i, "{") { i += 1; continue }
                    else if isIdent(i), isPunct(i + 1, "{") {
                        prefix = trimmed(text(toks[i]))
                        groups.append(Group(prefix: prefix, tok: toks[i])); group = groups.count - 1
                    } else if isIdent(i) {
                        let t = toks[i]
                        var isThis = isClass
                        if group != nil, ["function", "const"].contains(word(i)), isIdent(i + 1), word(i + 1) != "as" { isThis = false; i += 1 }
                        let name = (group == nil ? "" : prefix + "\\") + trimmed(text(toks[i]))
                        var alias = PHPRename.short(name), hasAlias = false
                        if word(i + 1) == "as", isIdent(i + 2) { alias = text(toks[i + 2]); hasAlias = true; i += 2 }
                        if isThis { imports.append(Import(name: name, alias: alias, hasAlias: hasAlias, tok: t, end: Int(toks[i].e), group: group, comma: isPunct(i + 1, ",") ? toks[i + 1] : nil)) }
                        else if let group { groups[group].prefix = "" }   // functions in it too: it stays as it is
                    }
                    i += 1
                }
                inImports.formUnion(from..<i)
            }
        }
        private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "\\")) }

        /// An import takes the class's new name, unless that already means something else here: then it keeps the old one.
        private mutating func decideAliases(from start: Int) {
            for i in start..<max(start, toks.count) where isIdent(i) {
                if ["class", "interface", "trait", "enum"].contains(word(i)), isIdent(i + 1), word(i - 1) != "new", i == 0 || toks[i - 1].kind != TK.dcolon {
                    let full = join(ns, text(toks[i + 1])), new = classes[full.lowercased()] ?? join(newNS, text(toks[i + 1]))
                    taken[PHPRename.short(new).lowercased()] = new
                }
            }
            let own = Set(imports.map { $0.alias.lowercased() })
            for i in start..<max(start, toks.count) where !inImports.contains(i) && isIdent(i) && isReference(i) {
                let name = text(toks[i])
                guard !name.contains("\\"), !own.contains(name.lowercased()), classes[join(ns, name).lowercased()] == nil else { continue }
                if taken[name.lowercased()] == nil { taken[name.lowercased()] = join(ns, name) }
            }
            for m in imports where m.hasAlias || classes[m.name.lowercased()] == nil { taken[m.alias.lowercased()] = classes[m.name.lowercased()] ?? m.name }
            for m in imports {
                let new = classes[m.name.lowercased()] ?? m.name
                var alias = m.hasAlias ? m.alias : PHPRename.short(new)
                if let other = taken[alias.lowercased()], other.lowercased() != new.lowercased() { alias = m.alias }
                taken[alias.lowercased()] = new
                aliases[m.alias.lowercased()] = (m.name, new, alias)
            }
        }

        private mutating func writeImports() {
            func suffix(_ m: Import) -> String {
                let a = aliases[m.alias.lowercased()]!
                return !m.hasAlias && a.alias.lowercased() != PHPRename.short(a.new).lowercased() ? " as " + a.alias : ""
            }
            for m in imports where m.group == nil {
                if let new = classes[m.name.lowercased()] { replace(m.tok, (text(m.tok).hasPrefix("\\") ? "\\" : "") + new + suffix(m)) }
            }
            for (g, group) in groups.enumerated() {
                let members = imports.filter { $0.group == g }
                guard members.contains(where: { classes[$0.name.lowercased()] != nil }) else { continue }
                /// The part of a new name before what the group says of this one.
                func before(_ m: Import) -> String {
                    let parts = m.name.dropFirst(group.prefix.count + 1).split(separator: "\\").count
                    return (classes[m.name.lowercased()] ?? m.name).split(separator: "\\").dropLast(parts).joined(separator: "\\")
                }
                let prefixes = Set(members.map(before))
                // With none left where it was, the group goes where its first one does.
                let prefix = group.prefix.isEmpty || prefixes.contains(group.prefix) ? group.prefix : members.map(before).first { !$0.isEmpty } ?? group.prefix
                if prefix != group.prefix { replace(group.tok, (text(group.tok).hasPrefix("\\") ? "\\" : "") + prefix + "\\") }
                for m in members {
                    let new = classes[m.name.lowercased()] ?? m.name
                    let head = prefix.isEmpty ? PHPRename.parent(m.name) : prefix
                    if new.lowercased().hasPrefix(head.lowercased() + "\\") { replace(m.tok, String(new.dropFirst(head.count + 1)) + suffix(m)) }
                    else {   // it is no longer with the others
                        var from = Int(m.tok.s), end = m.end
                        if let comma = m.comma {
                            end = Int(comma.e)
                            while end < b.count, b[end] == 32 { end += 1 }
                        } else {   // the last one: the comma before it goes, unless it has gone with the one before
                            var k = from - 1
                            while k > 0, b[k] == 32 { k -= 1 }
                            if b[k] == 44, !out.contains(where: { $0.range.contains(k) }) { from = k }
                        }
                        out.append(Edit(range: from..<end, text: ""))
                        added.insert(new + (m.hasAlias ? " as " + m.alias : suffix(m)))
                    }
                }
            }
        }

        private mutating func addImports(body: Int, base: Int) {
            guard !added.isEmpty else { return }
            let lines = added.sorted().map { "use \($0);" }.joined(separator: "\n")
            if let importsEnd { out.append(Edit(range: importsEnd..<importsEnd, text: "\n" + lines)); return }
            var at = 0
            if body > 0 { at = Int(toks[base == 1 ? body - 1 : min(body, toks.count - 1)].e) }
            else {
                let open = Array("<?php".utf8)
                at = b.indices.first { b[$0...].starts(with: open) }.map { $0 + open.count } ?? 0
                if let d = toks.indices.first(where: { word($0) == "declare" }), let end = toks.indices.first(where: { $0 > d && isPunct($0, ";") }) { at = Int(toks[end].e) }
            }
            out.append(Edit(range: at..<at, text: "\n\n" + lines))
        }

        // MARK: Names

        private func join(_ ns: String, _ name: String) -> String { ns.isEmpty ? name : ns + "\\" + name }

        /// What the name of a class becomes here; nil when it stays as it is.
        private mutating func newText(_ name: String, mayImport: Bool) -> String? {
            let low = name.lowercased()
            if low == "self" || low == "static" || low == "parent" { return nil }
            if name.hasPrefix("\\") { return classes[String(low.dropFirst())].map { "\\" + $0 } }
            if low.hasPrefix("namespace\\") {
                let rest = String(name.dropFirst(10)), old = join(ns, rest)
                guard let new = classes[old.lowercased()] ?? (newNS != ns && isKnown(old) ? old : nil) else { return nil }
                return PHPRename.parent(new).lowercased() == newNS.lowercased() ? "namespace\\" + PHPRename.short(new) : "\\" + new
            }
            let first = name.split(separator: "\\", maxSplits: 1).first.map(String.init) ?? name, rest = String(name.dropFirst(first.count))
            if let a = aliases[first.lowercased()] {
                if rest.isEmpty { return a.old.lowercased() == a.new.lowercased() ? nil : a.alias }
                // `Name\Full` after `use A\Name` is inside the import, which may be of another name now and it not, or the other way round.
                let new = classes[(a.old + rest).lowercased()] ?? a.old + rest
                return new.lowercased().hasPrefix(a.new.lowercased() + "\\") ? a.alias + new.dropFirst(a.new.count) : "\\" + new
            }
            let old = join(ns, name)
            guard let new = classes[old.lowercased()] ?? (newNS != ns && isKnown(old) ? old : nil) else { return nil }
            let inside = newNS.isEmpty ? new : new.lowercased().hasPrefix(newNS.lowercased() + "\\") ? String(new.dropFirst(newNS.count + 1)) : nil
            if let inside, newNS.isEmpty ? !inside.contains("\\") : true {
                let head = inside.split(separator: "\\").first.map { $0.lowercased() } ?? ""
                if aliases.values.contains(where: { $0.alias.lowercased() == head && $0.new.lowercased() != join(newNS, head).lowercased() }) { return "\\" + new }
                return inside
            }
            let short = PHPRename.short(new)
            if added.contains(new) { return short }
            if let other = taken[short.lowercased()], other.lowercased() != new.lowercased(), other.lowercased() != old.lowercased() { return "\\" + new }
            guard mayImport, !name.contains("\\"), new.contains("\\") else { return "\\" + new }
            added.insert(new); taken[short.lowercased()] = new
            return short
        }

        /// Whether the word at `i` is the name of a class: not that of a function, a constant, a member or an argument.
        private func isReference(_ i: Int) -> Bool {
            var p = i - 1, n = i + 1
            while p >= 0, toks[p].kind == TK.comment { p -= 1 }
            while n < toks.count, toks[n].kind == TK.comment { n += 1 }
            let before = word(p), isStatic = n < toks.count && toks[n].kind == TK.dcolon
            if p >= 0, toks[p].kind == TK.arrow || toks[p].kind == TK.dcolon { return false }
            if isStatic || before == "new" || isInAttributeList(p) { return true }
            // PHP takes a class in any letters, but here `CART` is rather a constant.
            let short = PHPRename.short(text(toks[i]))
            if spelledLower.contains(short.lowercased()), !spelled.contains(short) { return false }
            if ["function", "goto", "as", "case", "class", "interface", "trait", "enum"].contains(before) { return false }
            if isPunct(p, "&"), word(p - 1) == "function" { return false }
            if isPunct(n, "(") || word(n) == "as" { return false }
            if before == "const", isPunct(n, "=") { return false }
            if isPunct(n, ":"), isPunct(p, "(") || isPunct(p, ",") || isPunct(p, "?") { return false }
            // A constant in an expression.
            if ["return", "echo", "print"].contains(before) || "=>.+-*/[".contains(where: { isPunct(p, $0) }) { return false }
            return true
        }

        /// Right after `#[`, or after a comma of that list.
        private func isInAttributeList(_ p: Int) -> Bool {
            guard p >= 0 else { return false }
            if toks[p].kind == TK.attribute { return true }
            guard isPunct(p, ",") else { return false }
            var k = p - 1, depth = 0
            while k >= 0 {
                if toks[k].kind == TK.attribute { return depth == 0 }
                if isPunct(k, ")") || isPunct(k, "]") { depth += 1 } else if isPunct(k, "(") || isPunct(k, "[") { depth -= 1; if depth < 0 { return false } }
                else if isPunct(k, ";") || isPunct(k, "{") || isPunct(k, "}") { return false }
                k -= 1
            }
            return false
        }

        private mutating func name(at i: Int) {
            let t = toks[i], name = text(t)
            if ["class", "interface", "trait", "enum"].contains(word(i - 1)), i < 2 || word(i - 2) != "new" && toks[i - 2].kind != TK.dcolon {
                if let new = classes[join(ns, name).lowercased()] { replace(t, PHPRename.short(new)) }
                return
            }
            guard isReference(i), let new = newText(name, mayImport: true) else { return }
            replace(t, new)
        }

        // MARK: Texts and comments

        /// 'App\Cart', and what names a method of it: 'App\Cart::total', 'App\Cart@total'.
        private mutating func string(_ t: PTok) {
            let s = Int(t.s) + 1, e = Int(t.e) - 1
            guard e > s, b[s - 1] == 39 || b[s - 1] == 34, isIdentStart(b[s]) else { return }
            var j = s
            while j < e, isIdentChar(b[j]) { j += 1 }
            guard j == e || b[j] == 64 || b[j] == 58 && j + 1 < e && b[j + 1] == 58 else { return }
            if let new = PHPRename.renamed(String(decoding: b[s..<j], as: UTF8.self), classes) { out.append(Edit(range: s..<j, text: new)) }
        }

        private static let tags: Set<String> = ["param", "return", "var", "throws", "see", "link", "property", "property-read", "property-write", "method", "mixin", "extends",
                                                "implements", "use", "uses", "covers", "coversDefaultClass", "template", "template-covariant", "template-extends", "template-implements"]

        /// The types of a doc comment's tags. What it says in words stays.
        private mutating func comment(_ t: PTok) {
            var i = Int(t.s)
            let end = Int(t.e)
            while i < end {
                guard b[i] == 64 else { i += 1; continue }   // @
                var j = i + 1
                while j < end, isWordChar(b[j]) || b[j] == 45 { j += 1 }
                var tag = String(decoding: b[(i + 1)..<j], as: UTF8.self)
                for tool in ["phpstan-", "psalm-"] where tag.hasPrefix(tool) { tag = String(tag.dropFirst(tool.count)) }
                i = j
                guard Self.tags.contains(tag), j < end, b[j] == 32 || b[j] == 9 else { continue }
                i = types(from: j, to: end, isMethod: tag == "method", isTemplate: tag.hasPrefix("template") && !tag.hasSuffix("s"))
            }
        }

        /// One type expression: up to a space outside its brackets, unless `|` or `&` goes on after it. Returns where it ends.
        private mutating func types(from start: Int, to end: Int, isMethod: Bool, isTemplate: Bool) -> Int {
            var i = start, depth = 0, last: UInt8 = 124   // as after a `|`: the first name is still to come
            func next(_ k: Int) -> UInt8 { var k = k; while k < end, b[k] == 32 { k += 1 }; return k < end ? b[k] : 0 }
            while i < end, b[i] != 10 || depth > 0 {
                let c = b[i]
                if c == 32 || c == 9 {
                    let goesOn = depth > 0 || last == 124 || last == 38 || next(i) == 124 || next(i) == 38 || isMethod || isTemplate
                    if !goesOn { return i }
                    i += 1; continue
                }
                if c == 42, i + 1 < end, b[i + 1] == 47 { return i }
                if c == 36 || c == 39 || c == 34 || c == 58 && i + 1 < end && b[i + 1] == 58 {   // a variable, a text, a member
                    i += c == 58 ? 2 : 1
                    while i < end, isWordChar(b[i]) { i += 1 }
                    last = c; continue
                }
                if isIdentStart(c) {
                    var j = i + 1
                    while j < end, isIdentChar(b[j]) || b[j] == 45 { j += 1 }
                    let after = next(j), isKey = (after == 58 || after == 63) && depth > 0 && !(j + 1 < end && b[j + 1] == 58)
                    let isName = !(isMethod && b.indices.contains(j) && b[j] == 40) && !isKey
                    if isName, let new = newText(String(decoding: b[i..<j], as: UTF8.self), mayImport: false) {
                        if new.utf8.elementsEqual(b[i..<j]) == false { out.append(Edit(range: i..<j, text: new)) }
                    }
                    last = 97; i = j; continue
                }
                if "<({[".utf8.contains(c) { depth += 1 } else if ">)}]".utf8.contains(c) {
                    depth -= 1
                    if depth < 0 || isMethod && depth == 0 { return i + 1 }
                }
                last = c; i += 1
            }
            return i
        }
    }
}
