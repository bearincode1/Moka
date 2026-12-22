import Foundation
import MokaCore

struct MigrationColumn { var name: String; var type: String; var table: String; var location: SourceLocation }

enum ModelMemberKind: Int {
    case relation = 0, scope, method, column, fillable, docProp, cast, appends, accessor
}

struct ModelMember {
    var name: String
    var kind: ModelMemberKind
    var detail: String
    var location: SourceLocation
    var many = false
    var related: String?
    var isStatic = false
}

struct ModelInfo {
    var fqn: String
    var path: String
    var table: String?
    var members: [ModelMember]
}

// MARK: - Small text helpers

private func isW(_ c: UInt16) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || (c >= 48 && c <= 57) || c >= 128 }
private func isWS(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }

private func rx(_ p: String, _ o: NSRegularExpression.Options = []) -> NSRegularExpression {
    try! NSRegularExpression(pattern: p, options: o)
}

/// Index of the bracket matching the opener at `idx` (skips string literals).
private func matchClose(_ u: [UInt16], _ idx: Int) -> Int? {
    guard idx < u.count else { return nil }
    var d = 0
    var j = idx
    while j < u.count {
        let c = u[j]
        if c == 39 || c == 34 { j += 1; while j < u.count, u[j] != c { if u[j] == 92 { j += 1 }; j += 1 } }
        else if c == 91 || c == 40 || c == 123 { d += 1 }
        else if c == 93 || c == 41 || c == 125 { d -= 1; if d == 0 { return j } }
        j += 1
    }
    return nil
}

/// String literals at depth 0 of the bracket pair (open, close). keysOnly: only those followed by `=>`.
private func stringItems(_ u: [UInt16], open: Int, close: Int, keysOnly: Bool) -> [(String, Int, Int)] {
    var out: [(String, Int, Int)] = []
    var i = open + 1
    var depth = 0
    while i < close {
        let c = u[i]
        if c == 39 || c == 34 {
            var j = i + 1
            while j < close, u[j] != c { if u[j] == 92 { j += 1 }; j += 1 }
            var k = j + 1
            while k < close, isWS(u[k]) { k += 1 }
            let arrow = k + 1 < u.count && u[k] == 61 && u[k + 1] == 62
            if depth == 0 && arrow == keysOnly && (keysOnly || k >= close || u[k] == 44) {
                out.append((String(utf16CodeUnits: Array(u[(i + 1)..<min(j, close)]), count: max(0, min(j, close) - i - 1)), i + 1, j - i - 1))
            }
            i = j + 1
            continue
        }
        if c == 91 || c == 40 || c == 123 { depth += 1 } else if c == 93 || c == 41 || c == 125 { depth -= 1 }
        i += 1
    }
    return out
}

func snakeCase(_ s: String) -> String {
    var out = ""
    var prev: Character = "_"
    for ch in s {
        if ch.isUppercase {
            if !out.isEmpty, prev != "_", !prev.isUppercase || false { out.append("_") }
            out.append(contentsOf: ch.lowercased())
        } else { out.append(ch) }
        prev = ch
    }
    return out
}

func pluralize(_ w: String) -> String {
    let irregular = ["person": "people", "child": "children", "man": "men", "woman": "women", "mouse": "mice", "foot": "feet", "tooth": "teeth"]
    let lower = w.lowercased()
    for (k, v) in irregular where lower.hasSuffix(k) { return String(w.dropLast(k.count)) + v }
    if lower.hasSuffix("y"), let b = lower.dropLast().last, !"aeiou".contains(b) { return String(w.dropLast()) + "ies" }
    if lower.hasSuffix("s") || lower.hasSuffix("x") || lower.hasSuffix("z") || lower.hasSuffix("ch") || lower.hasSuffix("sh") { return w + "es" }
    return w + "s"
}

func conventionalTable(_ shortName: String) -> String { pluralize(snakeCase(shortName)) }

private let eloquentRoots: Set<String> = [
    "illuminate\\database\\eloquent\\model", "illuminate\\foundation\\auth\\user",
    "illuminate\\database\\eloquent\\relations\\pivot", "illuminate\\database\\eloquent\\relations\\morphpivot",
]
private let scalarTypes: Set<String> = ["string", "int", "float", "bool", "array", "mixed", "callable", "iterable", "object", "null", "void", "false", "true", "never"]

private let builderMethods: [String] = [
    "where", "find", "findOrFail", "create", "query", "with", "first", "all", "paginate", "orderBy", "latest",
    "firstOrCreate", "updateOrCreate", "firstOrFail", "whereIn", "oldest", "count", "pluck", "select", "has", "whereHas",
    "firstWhere", "withCount", "make", "destroy", "get", "orWhere", "limit", "take", "exists", "update", "delete",
]
private let staticOnlyBuilder: Set<String> = ["find", "create", "query", "all", "firstOrCreate", "updateOrCreate", "make", "destroy", "findOrFail"]

// MARK: - FrameworkNavigator model intelligence

extension FrameworkNavigator {

    // MARK: Migrations

    func migrationColumns() -> [String: [MigrationColumn]] {
        lock.lock(); if let r = _migrations { lock.unlock(); return r }; let started = generation; lock.unlock()
        var tables: [String: [MigrationColumn]] = [:]
        let createRe = rx(#"Schema::(create|table)\s*\(\s*(['"])(\w+)\2\s*,\s*(?:static\s+)?(function|fn)\b"#)
        let dropRe = rx(#"Schema::dropIfExists\s*\(\s*['"](\w+)['"]"#)
        let colRe = rx(#"\$\w+->(\w+)\s*\(\s*(?:(['"])([^'"]*)\2)?"#)
        let simple: Set<String> = ["string", "char", "text", "tinyText", "mediumText", "longText", "integer", "tinyInteger", "smallInteger",
            "mediumInteger", "bigInteger", "unsignedInteger", "unsignedTinyInteger", "unsignedSmallInteger", "unsignedMediumInteger",
            "unsignedBigInteger", "float", "double", "decimal", "boolean", "date", "dateTime", "dateTimeTz", "time", "timeTz", "timestamp",
            "timestampTz", "year", "json", "jsonb", "binary", "uuid", "ulid", "enum", "set", "ipAddress", "macAddress", "foreignId",
            "foreignUuid", "foreignUlid", "increments", "bigIncrements", "integerIncrements", "tinyIncrements", "smallIncrements",
            "mediumIncrements", "id", "geometry", "point", "vector"]
        for f in listFiles("database/migrations", maxDepth: 2, { $0.hasSuffix(".php") }) {
            let p = path("database/migrations/" + f)
            guard let text = read(p), text.contains("Schema::") else { continue }
            let ns = text as NSString
            let u = Array(text.utf16)
            let li = LineIndex(u)
            func L(_ loc: Int, _ len: Int) -> SourceLocation {
                let (l, c) = li.pos(loc)
                return SourceLocation(path: p, range: TextRange(start: TextPosition(line: l, character: c), end: TextPosition(line: l, character: c + len)))
            }
            for m in dropRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                tables[ns.substring(with: m.range(at: 1))] = nil
            }
            for m in createRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let table = ns.substring(with: m.range(at: 3))
                let kw = ns.substring(with: m.range(at: 4))
                let after = m.range.location + m.range.length
                var bodyStart = after, bodyEnd = u.count
                if kw == "function" {
                    var j = after
                    while j < u.count, u[j] != 123 { j += 1 }
                    bodyStart = j
                    bodyEnd = matchClose(u, j) ?? u.count
                } else {
                    let r = ns.range(of: ");", range: NSRange(location: after, length: ns.length - after))
                    bodyEnd = r.location == NSNotFound ? u.count : r.location
                }
                var cols = tables[table] ?? []
                func addCol(_ name: String, _ type: String, _ loc: Int, _ len: Int) {
                    if !cols.contains(where: { $0.name == name }) {
                        cols.append(MigrationColumn(name: name, type: type, table: table, location: L(loc, len)))
                    }
                }
                let body = NSRange(location: bodyStart, length: max(0, bodyEnd - bodyStart))
                for c in colRe.matches(in: text, range: body) {
                    let method = ns.substring(with: c.range(at: 1))
                    let hasArg = c.range(at: 3).location != NSNotFound
                    let arg = hasArg ? ns.substring(with: c.range(at: 3)) : ""
                    let argLoc = hasArg ? c.range(at: 3).location : c.range(at: 1).location
                    let argLen = hasArg ? c.range(at: 3).length : c.range(at: 1).length
                    switch method {
                    case "timestamps", "timestampsTz", "nullableTimestamps":
                        addCol("created_at", "timestamp", argLoc, argLen); addCol("updated_at", "timestamp", argLoc, argLen)
                    case "softDeletes", "softDeletesTz": addCol(hasArg ? arg : "deleted_at", "timestamp", argLoc, argLen)
                    case "rememberToken": addCol("remember_token", "string", argLoc, argLen)
                    case "morphs", "nullableMorphs", "uuidMorphs", "ulidMorphs", "nullableUuidMorphs", "nullableUlidMorphs":
                        if hasArg { addCol(arg + "_id", "morph", argLoc, argLen); addCol(arg + "_type", "string", argLoc, argLen) }
                    case "foreignIdFor":
                        let rest = NSRange(location: c.range.location, length: min(120, ns.length - c.range.location))
                        if let mm = rx(#"foreignIdFor\(\s*\\?([\w\\]+)::class"#).firstMatch(in: text, range: rest) {
                            let cls = ns.substring(with: mm.range(at: 1)).split(separator: "\\").last.map(String.init) ?? ""
                            addCol(snakeCase(cls) + "_id", "foreignId", mm.range(at: 1).location, mm.range(at: 1).length)
                        }
                    case "dropColumn":
                        let rest = NSRange(location: c.range.location, length: min(200, ns.length - c.range.location))
                        if let mm = rx(#"dropColumn\(\s*(\[[^\]]*\]|['"][^'"]+['"])"#).firstMatch(in: text, range: rest) {
                            let names = ns.substring(with: mm.range(at: 1)).components(separatedBy: CharacterSet(charactersIn: "[]'\", ")).filter { !$0.isEmpty }
                            cols.removeAll { names.contains($0.name) }
                        }
                    case "renameColumn":
                        let rest = NSRange(location: c.range.location, length: min(200, ns.length - c.range.location))
                        if let mm = rx(#"renameColumn\(\s*['"](\w+)['"]\s*,\s*['"](\w+)['"]"#).firstMatch(in: text, range: rest),
                           let i = cols.firstIndex(where: { $0.name == ns.substring(with: mm.range(at: 1)) }) {
                            cols[i].name = ns.substring(with: mm.range(at: 2))
                            cols[i].location = L(mm.range(at: 2).location, mm.range(at: 2).length)
                        }
                    default:
                        if simple.contains(method) {
                            if hasArg { addCol(arg, method, argLoc, argLen) }
                            else if method == "id" { addCol("id", "id", argLoc, argLen) }
                        }
                    }
                }
                tables[table] = cols
            }
        }
        lock.lock(); if started == generation { _migrations = tables }; lock.unlock()
        return tables
    }

    // MARK: Model file parsing

    func parseModel(text: String, path p: String) -> ModelInfo {
        let local = PHPSymbolExtractor.extract(source: text, path: p)
        let cls = local.symbols.first { $0.kind.isPHPType }
        var info = ModelInfo(fqn: cls?.qualifiedName ?? "", path: p, table: nil, members: [])
        let ns = text as NSString
        let u = Array(text.utf16)
        let li = LineIndex(u)
        func L(_ loc: Int, _ len: Int) -> SourceLocation {
            let (l, c) = li.pos(loc)
            return SourceLocation(path: p, range: TextRange(start: TextPosition(line: l, character: c), end: TextPosition(line: l, character: c + len)))
        }
        let full = NSRange(location: 0, length: ns.length)
        if let m = rx(#"\$table\s*=\s*(['"])([^'"]+)\1"#).firstMatch(in: text, range: full) { info.table = ns.substring(with: m.range(at: 2)) }

        for (prop, kind) in [("fillable", ModelMemberKind.fillable), ("guarded", .fillable), ("appends", .appends)] {
            for m in rx(#"\$"# + prop + #"\s*=\s*(?:\[|array\s*\()"#).matches(in: text, range: full) {
                let open = m.range.location + m.range.length - 1
                guard let close = matchClose(u, open) else { continue }
                for (v, loc, len) in stringItems(u, open: open, close: close, keysOnly: false) where v != "*" {
                    info.members.append(ModelMember(name: v, kind: kind, detail: prop == "appends" ? "appended attribute" : "$" + prop, location: L(loc, len)))
                }
            }
        }
        for m in rx(#"\$casts\s*=\s*\["#).matches(in: text, range: full) {
            let open = m.range.location + m.range.length - 1
            guard let close = matchClose(u, open) else { continue }
            for (v, loc, len) in stringItems(u, open: open, close: close, keysOnly: true) {
                info.members.append(ModelMember(name: v, kind: .cast, detail: "cast", location: L(loc, len)))
            }
        }
        for m in rx(#"@property(?:-read|-write)?\s+(?:[^\s$]+\s+)?\$(\w+)"#).matches(in: text, range: full) {
            let r = m.range(at: 1)
            info.members.append(ModelMember(name: ns.substring(with: r), kind: .docProp, detail: "@property", location: L(r.location, r.length)))
        }

        let fnRe = rx(#"((?:(?:public|protected|private|static|final|abstract)\s+)*)function\s+&?(\w+)\s*\("#)
        var lastEnd = 0
        let many: Set<String> = ["hasMany", "belongsToMany", "hasManyThrough", "morphMany", "morphToMany", "morphedByMany"]
        let relRe = rx(#"\$this->(hasMany|hasOne|belongsTo|belongsToMany|hasManyThrough|hasOneThrough|morphTo|morphOne|morphMany|morphToMany|morphedByMany)\s*\(\s*(?:\\?([\w\\]+)::class)?"#)
        for m in fnRe.matches(in: text, range: full) {
            if m.range.location < lastEnd { continue }
            let mods = ns.substring(with: m.range(at: 1))
            let nameR = m.range(at: 2)
            let name = ns.substring(with: nameR)
            let parenOpen = m.range.location + m.range.length - 1
            guard let parenClose = matchClose(u, parenOpen) else { continue }
            var j = parenClose + 1
            while j < u.count, u[j] != 123, u[j] != 59 { j += 1 }
            let sig = ns.substring(with: NSRange(location: parenClose + 1, length: max(0, j - parenClose - 1)))
            var bodyRange = NSRange(location: j, length: 0)
            if j < u.count, u[j] == 123, let e = matchClose(u, j) { bodyRange = NSRange(location: j, length: e - j + 1); lastEnd = e }
            else { lastEnd = j }
            let body = ns.substring(with: bodyRange)
            let isStatic = mods.contains("static")
            let isPublic = !mods.contains("private") && !mods.contains("protected")
            let loc = L(nameR.location, nameR.length)
            if name == "casts" {
                if let r = body.range(of: "return"), let ob = body.range(of: "[", range: r.upperBound..<body.endIndex) {
                    let off = bodyRange.location + body.utf16.distance(from: body.startIndex, to: ob.lowerBound)
                    if let close = matchClose(u, off) {
                        for (v, l2, len) in stringItems(u, open: off, close: close, keysOnly: true) {
                            info.members.append(ModelMember(name: v, kind: .cast, detail: "cast", location: L(l2, len)))
                        }
                    }
                }
                continue
            }
            if name.hasPrefix("scope"), name.count > 5, name.dropFirst(5).first!.isUppercase {
                let s = String(name.dropFirst(5))
                info.members.append(ModelMember(name: s.prefix(1).lowercased() + s.dropFirst(), kind: .scope, detail: "scope", location: loc))
                continue
            }
            if let am = rx(#"^(?:get|set)(.+)Attribute$"#).firstMatch(in: name, range: NSRange(location: 0, length: (name as NSString).length)) {
                let raw = (name as NSString).substring(with: am.range(at: 1))
                info.members.append(ModelMember(name: snakeCase(raw), kind: .accessor, detail: "accessor", location: loc))
                continue
            }
            if let rm = relRe.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) {
                let kind = (body as NSString).substring(with: rm.range(at: 1))
                var related: String?
                if rm.range(at: 2).location != NSNotFound {
                    related = local.resolveClassName((body as NSString).substring(with: rm.range(at: 2)))
                }
                info.members.append(ModelMember(name: name, kind: .relation, detail: kind + (related.map { " " + ($0.split(separator: "\\").last.map(String.init) ?? $0) } ?? ""),
                                                location: loc, many: many.contains(kind), related: related))
                continue
            }
            if sig.contains("Attribute") || body.contains("Attribute::make") || body.contains("new Attribute") {
                info.members.append(ModelMember(name: snakeCase(name), kind: .accessor, detail: "accessor", location: loc))
                continue
            }
            if isPublic && !name.hasPrefix("__") {
                info.members.append(ModelMember(name: name, kind: .method, detail: "method", location: loc, isStatic: isStatic))
            }
        }
        return info
    }

    // MARK: Type resolution

    private func resolveTypeName(_ raw: String, local: PHPFileSymbols, cur: PHPSymbolRecord?) -> String? {
        for part in raw.split(separator: "|") {
            var t = String(part).trimmingCharacters(in: CharacterSet(charactersIn: "? "))
            if t.hasSuffix("[]") { continue }
            if t.isEmpty || scalarTypes.contains(t.lowercased()) { continue }
            let l = t.lowercased()
            if l == "self" || l == "static" { if let c = cur { return c.qualifiedName }; continue }
            if t.hasPrefix("\\") { t.removeFirst(); return t }
            return local.resolveClassName(t)
        }
        return nil
    }

    private func varType(_ name: String, isProp: Bool, text: String, before: Int, local: PHPFileSymbols, cur: PHPSymbolRecord?) -> String? {
        let ns = text as NSString
        let n = NSRegularExpression.escapedPattern(for: name)
        var best: (loc: Int, type: String)?
        func consider(_ pattern: String, group: Int, assignment: Bool) {
            for m in rx(pattern).matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let loc = m.range.location
                if assignment && loc > before { continue }
                let eff = assignment ? loc : (loc <= before ? loc : -1 - loc)
                if best == nil || eff > best!.loc {
                    best = (eff, ns.substring(with: m.range(at: group)))
                }
            }
        }
        let cn = #"\\?([\w\\]+)"#
        if isProp {
            consider(#"(?:(?:public|protected|private)\s+(?:readonly\s+)?|[(,]\s*)(?:(?:public|protected|private|readonly)\s+)*(\??[\w\\|]+)\s+\$"# + n + #"\b"#, group: 1, assignment: false)
            consider(#"@var\s+([\w\\|]+)\s*\*/\s*(?:public|protected|private)[^;$]*\$"# + n + #"\b"#, group: 1, assignment: false)
        } else {
            consider(#"\$"# + n + #"\s*=\s*new\s+"# + cn, group: 1, assignment: true)
            consider(#"\$"# + n + #"\s*=\s*\(?\s*"# + cn + #"::(?:find|findOrFail|first|firstOrFail|create|firstOrCreate|updateOrCreate|make|sole|findOrNew|forceCreate)\s*\("#, group: 1, assignment: true)
            consider(#"\$"# + n + #"\s*=\s*"# + cn + #"::[^;]*?->(?:first|firstOrFail|find|findOrFail|sole|firstOrCreate)\s*\("#, group: 1, assignment: true)
            consider(#"@var\s+([\w\\|]+)\s+\$"# + n + #"\b"#, group: 1, assignment: true)
            consider(#"[(,]\s*(?:(?:public|protected|private|readonly)\s+)*(\??[\w\\|]+)\s+\$"# + n + #"\b"#, group: 1, assignment: false)
        }
        guard let b = best else { return nil }
        return resolveTypeName(b.type, local: local, cur: cur)
    }

    private struct MemberContext {
        var isStatic: Bool
        var receiver: String      // expression, or class name for static, or "" for builder
        var builderClass: String?
        var wordStart: Int
        var prefix: String
    }

    private func memberContext(_ u: [UInt16], text: String, offset: Int) -> MemberContext? {
        guard offset <= u.count else { return nil }
        var s = offset
        while s > 0, isW(u[s - 1]) { s -= 1 }
        guard s >= 2 else { return nil }
        let prefix = String(utf16CodeUnits: Array(u[s..<offset]), count: offset - s)
        if u[s - 1] == 58 && u[s - 2] == 58 {
            var e = s - 2
            let end = e
            while e > 0, isW(u[e - 1]) || u[e - 1] == 92 { e -= 1 }
            guard e < end else { return nil }
            return MemberContext(isStatic: true, receiver: String(utf16CodeUnits: Array(u[e..<end]), count: end - e), builderClass: nil, wordStart: s, prefix: prefix)
        }
        if u[s - 1] == 62 && u[s - 2] == 45 {
            var op = s - 2
            if op > 0, u[op - 1] == 63 { op -= 1 }
            var e = op
            while e > 0, isWS(u[e - 1]) { e -= 1 }
            if e > 0, u[e - 1] == 41 {
                var st = e
                while st > 0, u[st - 1] != 59, u[st - 1] != 123, u[st - 1] != 125 { st -= 1 }
                let stmt = String(utf16CodeUnits: Array(u[st..<e]), count: e - st)
                if let m = rx(#"\\?([A-Za-z_][\w\\]*)::\w+\s*\("#).firstMatch(in: stmt, range: NSRange(location: 0, length: (stmt as NSString).length)) {
                    return MemberContext(isStatic: false, receiver: "", builderClass: (stmt as NSString).substring(with: m.range(at: 1)), wordStart: s, prefix: prefix)
                }
                return nil
            }
            var b = e
            while b > 0, isW(u[b - 1]) || u[b - 1] == 36 || u[b - 1] == 62 || u[b - 1] == 45 || u[b - 1] == 63 { b -= 1 }
            guard b < e else { return nil }
            return MemberContext(isStatic: false, receiver: String(utf16CodeUnits: Array(u[b..<e]), count: e - b), builderClass: nil, wordStart: s, prefix: prefix)
        }
        return nil
    }

    private struct Resolved { var fqn: String; var isStatic: Bool; var isBuilder: Bool }

    private func resolveReceiver(_ ctx: MemberContext, text: String, offset: Int, path p: String, local: PHPFileSymbols,
                                 cur: PHPSymbolRecord?, index: SymbolIndex) async -> Resolved? {
        if ctx.isStatic {
            let l = ctx.receiver.lowercased()
            if l == "self" || l == "static" { return cur.map { Resolved(fqn: $0.qualifiedName, isStatic: true, isBuilder: false) } }
            if l == "parent" { return cur?.parent.map { Resolved(fqn: $0, isStatic: true, isBuilder: false) } }
            return Resolved(fqn: local.resolveClassName(ctx.receiver), isStatic: true, isBuilder: false)
        }
        if let b = ctx.builderClass {
            let l = b.lowercased()
            let fqn = (l == "self" || l == "static") ? cur?.qualifiedName : local.resolveClassName(b)
            return fqn.map { Resolved(fqn: $0, isStatic: false, isBuilder: true) }
        }
        let parts = ctx.receiver.replacingOccurrences(of: "?->", with: "->").components(separatedBy: "->")
        guard var first = parts.first, first.hasPrefix("$") else { return nil }
        var rest = Array(parts.dropFirst())
        var type: String?
        if first == "$this" {
            if let r = rest.first, !r.isEmpty {
                // $this->prop
                type = varType("$" + r, isProp: true, text: text, before: offset, local: local, cur: cur)
                rest.removeFirst()
                if type == nil { return nil }
            } else { type = cur?.qualifiedName }
        } else {
            first.removeFirst()
            type = varType(first, isProp: false, text: text, before: offset, local: local, cur: cur)
        }
        guard var t = type else { return nil }
        // walk single-valued relations
        for seg in rest {
            let infos = await modelInfos(for: t, text: text, path: p, cur: cur, index: index)
            guard let rel = infos.flatMap({ $0.members }).first(where: { $0.kind == .relation && $0.name == seg && !$0.many }),
                  let r = rel.related else { return nil }
            t = r
        }
        return Resolved(fqn: t, isStatic: false, isBuilder: false)
    }

    // MARK: Model data for a class

    private func chainFor(_ fqn: String, text: String, path p: String, cur: PHPSymbolRecord?, index: SymbolIndex) async -> [(fqn: String, path: String?)] {
        var chain = await index.classChain(fqn)
        if let c = cur, c.qualifiedName.lowercased() == fqn.lowercased(), chain.first?.path != p {
            let rest = c.parent != nil ? await index.classChain(c.parent!) : []
            chain = [(c.qualifiedName, p)] + rest
        }
        return chain
    }

    /// ModelInfo for each user-level class of the chain (child first). Empty if not an Eloquent model.
    private func modelInfos(for fqn: String, text: String, path p: String, cur: PHPSymbolRecord?, index: SymbolIndex) async -> [ModelInfo] {
        let chain = await chainFor(fqn, text: text, path: p, cur: cur, index: index)
        guard chain.contains(where: { eloquentRoots.contains($0.fqn.lowercased()) }) else { return [] }
        var infos: [ModelInfo] = []
        for c in chain {
            guard let cp = c.path, !cp.contains("/vendor/") else { continue }
            let t = cp == p ? text : read(cp)
            guard let src = t else { continue }
            infos.append(parseModel(text: src, path: cp))
        }
        // table columns
        if let first = chain.first {
            let table = infos.compactMap { $0.table }.first ?? conventionalTable(first.fqn.split(separator: "\\").last.map(String.init) ?? first.fqn)
            let cols = migrationColumns()[table] ?? []
            var tableMembers: [ModelMember] = cols.map {
                ModelMember(name: $0.name, kind: .column, detail: "\($0.type) · \($0.table)", location: $0.location)
            }
            if infos.isEmpty { infos.append(ModelInfo(fqn: fqn, path: p, table: table, members: [])) }
            infos[0].members.append(contentsOf: tableMembers)
            tableMembers = []
        }
        return infos
    }

    // MARK: Public API

    public func modelCompletions(in text: String, path p: String, offset: Int, index: SymbolIndex) async -> [CompletionItem] {
        let u = Array(text.utf16)
        if let d = await doctrineCompletions(u: u, text: text, path: p, offset: offset, index: index) { return d }
        guard let ctx = memberContext(u, text: text, offset: offset) else { return [] }
        let local = PHPSymbolExtractor.extract(source: text, path: p)
        let curLine = text.position(ofUTF16Offset: offset).line
        let cur = local.symbols.filter { $0.kind.isPHPType && $0.line <= curLine && curLine <= $0.endLine }.max { $0.line < $1.line }
        guard let res = await resolveReceiver(ctx, text: text, offset: offset, path: p, local: local, cur: cur, index: index) else { return [] }
        let infos = await modelInfos(for: res.fqn, text: text, path: p, cur: cur, index: index)
        if infos.isEmpty { return [] }
        let start = text.position(ofUTF16Offset: ctx.wordStart)
        let range = TextRange(start: start, end: text.position(ofUTF16Offset: offset))
        var items: [CompletionItem] = []
        var seen = Set<String>()
        func add(_ label: String, _ insert: String, _ detail: String, _ kind: CompletionKind, _ tag: String) {
            guard seen.insert(tag + ":" + label).inserted else { return }
            items.append(CompletionItem(label: label, detail: detail, insertText: insert, kind: kind, replaceRange: range, sortText: label))
        }
        let members = infos.flatMap { $0.members }
        let staticLike = res.isStatic || res.isBuilder
        if staticLike {
            for m in members where m.kind == .scope { add(m.name, m.name + "(", "scope", .method, "m") }
            for m in members where m.kind == .method && (m.isStatic || res.isStatic) { add(m.name, m.name + "(", "Eloquent model", .method, "m") }
            for b in builderMethods where res.isStatic || !staticOnlyBuilder.contains(b) { add(b, b + "(", "Eloquent", .method, "m") }
        } else {
            for m in members {
                switch m.kind {
                case .relation:
                    add(m.name, m.name, m.detail, .property, "p")
                    add(m.name, m.name + "()", m.detail, .method, "m")
                case .column, .fillable, .cast, .appends, .docProp, .accessor:
                    add(m.name, m.name, m.detail, .property, "p")
                case .method: if !m.isStatic { add(m.name, m.name + "(", m.detail, .method, "m") }
                case .scope: break
                }
            }
        }
        let pre = ctx.prefix.lowercased()
        if !pre.isEmpty { items = items.filter { $0.label.lowercased().hasPrefix(pre) } }
        return items.sorted { $0.label != $1.label ? $0.label < $1.label : $0.kind.rawValue < $1.kind.rawValue }
    }

    public func modelDefinitions(in text: String, path p: String, offset: Int, index: SymbolIndex) async -> [SourceLocation] {
        let u = Array(text.utf16)
        guard offset >= 0, offset <= u.count else { return [] }
        var e = offset
        while e < u.count, isW(u[e]) { e += 1 }
        guard var ctx = memberContext(u, text: text, offset: e) else { return [] }
        let word = ctx.prefix
        if word.isEmpty { return [] }
        ctx.prefix = word
        let local = PHPSymbolExtractor.extract(source: text, path: p)
        let curLine = text.position(ofUTF16Offset: offset).line
        let cur = local.symbols.filter { $0.kind.isPHPType && $0.line <= curLine && curLine <= $0.endLine }.max { $0.line < $1.line }
        guard let res = await resolveReceiver(ctx, text: text, offset: ctx.wordStart, path: p, local: local, cur: cur, index: index) else { return [] }
        let infos = await modelInfos(for: res.fqn, text: text, path: p, cur: cur, index: index)
        let hits = infos.flatMap { $0.members }.filter { $0.name == word }
        guard let best = hits.min(by: { $0.kind.rawValue < $1.kind.rawValue }) else { return [] }
        return [best.location]
    }

    // MARK: Doctrine

    private func doctrineCompletions(u: [UInt16], text: String, path p: String, offset: Int, index: SymbolIndex) async -> [CompletionItem]? {
        guard offset <= u.count else { return nil }
        var open = offset - 1
        var q: UInt16 = 0
        while open >= 0, offset - open < 200 {
            if u[open] == 10 { return nil }
            if u[open] == 39 || u[open] == 34 { q = u[open]; break }
            open -= 1
        }
        guard q != 0, open >= 0 else { return nil }
        var j = open - 1
        while j >= 0, isWS(u[j]) { j -= 1 }
        guard j >= 0, u[j] == 91 || u[j] == 44 else { return nil }
        let from = max(0, open - 800)
        let slice = String(utf16CodeUnits: Array(u[from..<open]), count: open - from)
        let ns = slice as NSString
        let re = rx(#"->\s*(?:findBy|findOneBy|count|findOneBy)\s*\(\s*\["#)
        guard let m = re.matches(in: slice, range: NSRange(location: 0, length: ns.length)).last else { return nil }
        let after = ns.substring(from: m.range.location + m.range.length)
        var depth = 0
        for ch in after.utf16 { if ch == 91 { depth += 1 } else if ch == 93 { depth -= 1 } }
        guard depth == 0, !after.contains(";") else { return nil }
        let before = ns.substring(to: m.range.location)
        let local = PHPSymbolExtractor.extract(source: text, path: p)
        let curLine = text.position(ofUTF16Offset: offset).line
        let cur = local.symbols.filter { $0.kind.isPHPType && $0.line <= curLine && curLine <= $0.endLine }.max { $0.line < $1.line }
        guard let entity = await resolveRepositoryEntity(before: before, text: text, offset: offset, local: local, cur: cur, index: index) else { return nil }
        guard let infoPath = await index.lookupClass(entity).first?.location.path, let src = infoPath == p ? text : read(infoPath) else { return nil }
        let fields = doctrineFields(src)
        let range = TextRange(start: text.position(ofUTF16Offset: open + 1), end: text.position(ofUTF16Offset: offset))
        let prefix = String(utf16CodeUnits: Array(u[(open + 1)..<offset]), count: offset - open - 1).lowercased()
        return fields.filter { prefix.isEmpty || $0.0.lowercased().hasPrefix(prefix) }.map {
            CompletionItem(label: $0.0, detail: $0.1, insertText: $0.0, kind: .property, replaceRange: range, sortText: $0.0)
        }
    }

    private func resolveRepositoryEntity(before: String, text: String, offset: Int, local: PHPFileSymbols, cur: PHPSymbolRecord?, index: SymbolIndex) async -> String? {
        let ns = before as NSString
        let trimmed = before.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = rx(#"getRepository\(\s*\\?([\w\\]+)::class\s*\)$"#).firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) {
            return local.resolveClassName((trimmed as NSString).substring(with: m.range(at: 1)))
        }
        // receiver expression at the end
        guard let em = rx(#"(\$[\w]+(?:\s*->\s*\w+)*)$"#).firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) else { return nil }
        let expr = (trimmed as NSString).substring(with: em.range(at: 1)).replacingOccurrences(of: " ", with: "")
        _ = ns
        let parts = expr.components(separatedBy: "->")
        var typeName: String?
        if parts.count == 1 {
            let v = String(parts[0].dropFirst())
            let n = NSRegularExpression.escapedPattern(for: v)
            if let m = rx(#"\$"# + n + #"\s*=\s*[^;]*getRepository\(\s*\\?([\w\\]+)::class"#).matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).last(where: { $0.range.location <= offset }) {
                return local.resolveClassName((text as NSString).substring(with: m.range(at: 1)))
            }
            typeName = varType(v, isProp: false, text: text, before: offset, local: local, cur: cur)
        } else if parts[0] == "$this", parts.count == 2 {
            typeName = varType("$" + parts[1], isProp: true, text: text, before: offset, local: local, cur: cur)
        }
        guard let repo = typeName else { return nil }
        guard let rp = await index.lookupClass(repo).first?.location.path, let src = read(rp) else { return conventionEntity(repo) }
        let rl = PHPSymbolExtractor.extract(source: src, path: rp)
        let sn = src as NSString
        let full = NSRange(location: 0, length: sn.length)
        if let m = rx(#"parent::__construct\(\s*\$\w+\s*,\s*\\?([\w\\]+)::class"#).firstMatch(in: src, range: full) {
            return rl.resolveClassName(sn.substring(with: m.range(at: 1)))
        }
        if let m = rx(#"@extends\s+\\?[\w\\]*(?:ServiceEntityRepository|EntityRepository)<\\?([\w\\]+)>"#).firstMatch(in: src, range: full) {
            return rl.resolveClassName(sn.substring(with: m.range(at: 1)))
        }
        return conventionEntity(repo)
    }

    private func conventionEntity(_ repo: String) -> String? {
        guard repo.hasSuffix("Repository") else { return nil }
        return String(repo.dropLast(10)).replacingOccurrences(of: "\\Repository\\", with: "\\Entity\\")
    }

    func doctrineFields(_ src: String) -> [(String, String)] {
        let ns = src as NSString
        var out: [(String, String)] = []
        let re = rx(#"(?:public|protected|private)\s+(?:static\s+)?(?:readonly\s+)?(?:\??[\w\\|]+\s+)?\$(\w+)"#)
        for m in re.matches(in: src, range: NSRange(location: 0, length: ns.length)) {
            var st = m.range.location
            while st > 0 {
                let c = ns.character(at: st - 1)
                if c == 59 || c == 123 || c == 125 { break }
                st -= 1
            }
            let ctx = ns.substring(with: NSRange(location: st, length: m.range.location - st))
            let detail: String
            if ctx.contains("Column") || ctx.contains("ORM\\Id") || ctx.contains("#[Id") || ctx.contains("@Id") { detail = "Doctrine column" }
            else if ctx.contains("ManyToOne") || ctx.contains("OneToOne") { detail = "Doctrine association" }
            else { continue }
            out.append((ns.substring(with: m.range(at: 1)), detail))
        }
        return out
    }
}
