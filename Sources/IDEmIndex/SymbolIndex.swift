import Foundation
import CryptoKit
import IDEmCore

struct IndexStamp: Codable, Sendable { var mtime: Double; var size: Int; var hash: String }
struct IndexCacheEntry: Codable, Sendable { var used: Double; var symbols: PHPFileSymbols }
struct IndexCacheFile: Codable { var version: Int; var entries: [String: IndexCacheEntry]; var stamps: [String: IndexStamp] }

private struct FileEntry { var hash: String; var symbols: PHPFileSymbols }

private struct Ref {
    var file: Int32
    var sym: Int32
    var lname: [UInt8]
}

private struct ScanResult {
    var path: String
    var stamp: IndexStamp
    var symbols: PHPFileSymbols
    var parsed: Bool
}

private final class ScanCollector: @unchecked Sendable {
    let lock = NSLock()
    var results: [ScanResult] = []
    var done = 0
}

public actor SymbolIndex {
    public let root: String
    private let cacheURL: URL
    private let excluded: [String]
    private var files: [String: FileEntry] = [:]
    private var cacheEntries: [String: IndexCacheEntry] = [:]
    private var stamps: [String: IndexStamp] = [:]
    private var cacheLoaded = false
    private var loadedModDate: Date?
    private var usedHashes: Set<String> = []

    public private(set) var lastBuildStats: (parsed: Int, reused: Int) = (0, 0)

    // derived (lazy)
    private var dirty = true
    private var orderedFiles: [(path: String, syms: PHPFileSymbols)] = []
    private var refs: [Ref] = []
    private var typeMap: [String: [Ref]] = [:]
    private var funcMap: [String: [Ref]] = [:]
    private var memberMap: [String: [Ref]] = [:]

    public init(root: String, cacheDirectory: URL, excludedFolders: [String]) {
        self.root = (root as NSString).standardizingPath
        self.cacheURL = cacheDirectory.appendingPathComponent("symbols-cache.plist")
        self.excluded = excludedFolders
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    public var fileCount: Int { files.count }

    // MARK: Cache persistence

    private func loadCacheIfNeeded() {
        if cacheLoaded { return }
        cacheLoaded = true
        if let (f, d) = readCacheFile() {
            cacheEntries = f.entries; stamps = f.stamps; loadedModDate = d
        }
    }

    private func readCacheFile() -> (IndexCacheFile, Date?)? {
        guard let data = try? Data(contentsOf: cacheURL),
              let f = try? PropertyListDecoder().decode(IndexCacheFile.self, from: data), f.version == 1 else { return nil }
        let d = (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.modificationDate] as? Date
        return (f, d)
    }

    private func saveCache() {
        let now = Date().timeIntervalSince1970
        for h in usedHashes { cacheEntries[h]?.used = now }
        // merge entries written by other worktrees since we loaded
        let curMod = (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.modificationDate] as? Date
        if curMod != loadedModDate, let (other, _) = readCacheFile() {
            for (h, e) in other.entries where cacheEntries[h] == nil { cacheEntries[h] = e }
            for (p, s) in other.stamps where stamps[p] == nil { stamps[p] = s }
        }
        let cutoff = now - 30 * 86400
        cacheEntries = cacheEntries.filter { $0.value.used >= cutoff }
        stamps = stamps.filter { cacheEntries[$0.value.hash] != nil }
        let file = IndexCacheFile(version: 1, entries: cacheEntries, stamps: stamps)
        let enc = PropertyListEncoder()
        enc.outputFormat = .binary
        if let data = try? enc.encode(file) {
            try? data.write(to: cacheURL, options: .atomic)
            loadedModDate = (try? FileManager.default.attributesOfItem(atPath: cacheURL.path))?[.modificationDate] as? Date
        }
    }

    // MARK: Build

    private func isExcluded(rel: String, name: String) -> Bool {
        if name == ".git" { return true }
        for ex in excluded {
            let e = ex.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if e.isEmpty { continue }
            if e.contains("/") { if rel == e || rel.hasPrefix(e + "/") { return true } }
            else if name == e { return true }
        }
        return false
    }

    private func enumeratePHPFiles() -> [String] {
        var out: [String] = []
        let rootURL = URL(fileURLWithPath: root)
        guard let en = FileManager.default.enumerator(at: rootURL, includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [.skipsPackageDescendants]) else { return [] }
        var resolvedRoot = root
        if let rp = realpath(root, nil) { resolvedRoot = String(cString: rp); free(rp) }
        let prefixLen = resolvedRoot.count + 1
        for case let url as URL in en {
            let name = url.lastPathComponent
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let full = url.path
            let rel = full.count >= prefixLen ? String(full.dropFirst(prefixLen)) : name
            if isDir {
                if isExcluded(rel: rel, name: name) { en.skipDescendants() }
                continue
            }
            if name.hasSuffix(".php") && !name.hasSuffix(".blade.php") {
                if isExcluded(rel: rel, name: name) { continue }
                out.append(root + "/" + rel)
            }
        }
        return out
    }

    public func build(progress: (@Sendable (_ done: Int, _ total: Int) -> Void)?) async {
        loadCacheIfNeeded()
        let paths = enumeratePHPFiles()
        let total = paths.count
        let cacheSnap = cacheEntries
        let stampSnap = stamps
        let results = await Task.detached(priority: .utility) {
            SymbolIndex.scan(paths: paths, cache: cacheSnap, stamps: stampSnap, progress: progress)
        }.value
        var newFiles: [String: FileEntry] = [:]
        newFiles.reserveCapacity(results.count)
        var parsed = 0, reused = 0
        usedHashes = []
        for r in results {
            newFiles[r.path] = FileEntry(hash: r.stamp.hash, symbols: r.symbols)
            stamps[r.path] = r.stamp
            usedHashes.insert(r.stamp.hash)
            if r.parsed { parsed += 1; cacheEntries[r.stamp.hash] = IndexCacheEntry(used: Date().timeIntervalSince1970, symbols: r.symbols) }
            else { reused += 1 }
        }
        files = newFiles
        dirty = true
        lastBuildStats = (parsed, reused)
        progress?(total, total)
        saveCache()
    }

    private static func scan(paths: [String], cache: [String: IndexCacheEntry], stamps: [String: IndexStamp],
                             progress: (@Sendable (Int, Int) -> Void)?) -> [ScanResult] {
        let box = ScanCollector()
        let total = paths.count
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            var idx = w
            var local: [ScanResult] = []
            while idx < total {
                let path = paths[idx]
                idx += workers
                var st = stat()
                guard stat(path, &st) == 0, st.st_size < 5_000_000 else { continue }
                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
                let size = Int(st.st_size)
                if let s = stamps[path], s.mtime == mtime, s.size == size, let e = cache[s.hash] {
                    local.append(ScanResult(path: path, stamp: s, symbols: e.symbols, parsed: false))
                } else if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                    let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    let stamp = IndexStamp(mtime: mtime, size: size, hash: hash)
                    if let e = cache[hash] {
                        local.append(ScanResult(path: path, stamp: stamp, symbols: e.symbols, parsed: false))
                    } else {
                        let src = String(decoding: data, as: UTF8.self)
                        local.append(ScanResult(path: path, stamp: stamp, symbols: PHPSymbolExtractor.extract(source: src, path: path), parsed: true))
                    }
                }
                if local.count >= 64 || idx >= total {
                    box.lock.lock()
                    box.results.append(contentsOf: local)
                    box.done += local.count
                    let d = box.done
                    box.lock.unlock()
                    local.removeAll(keepingCapacity: true)
                    progress?(d, total)
                }
            }
            if !local.isEmpty {
                box.lock.lock(); box.results.append(contentsOf: local); box.lock.unlock()
            }
        }
        return box.results
    }

    // MARK: Incremental updates

    public func update(path: String, text: String) async {
        let data = Data(text.utf8)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let syms = PHPSymbolExtractor.extract(source: text, path: path)
        files[path] = FileEntry(hash: hash, symbols: syms)
        dirty = true
    }

    public func remove(path: String) async {
        if files.removeValue(forKey: path) != nil { dirty = true }
    }

    // MARK: Derived structures

    private func rebuildIfNeeded() {
        guard dirty else { return }
        dirty = false
        orderedFiles = files.map { ($0.key, $0.value.symbols) }.sorted { $0.0 < $1.0 }
        refs = []; typeMap = [:]; funcMap = [:]; memberMap = [:]
        for (fi, f) in orderedFiles.enumerated() {
            for (si, s) in f.syms.symbols.enumerated() {
                let r = Ref(file: Int32(fi), sym: Int32(si), lname: Array(s.name.lowercased().utf8))
                refs.append(r)
                if let c = s.container { memberMap[c.lowercased(), default: []].append(r) }
                else if s.kind.isPHPType { typeMap[s.qualifiedName.lowercased(), default: []].append(r) }
                else if s.kind == .function { funcMap[s.qualifiedName.lowercased(), default: []].append(r) }
            }
        }
    }

    private func record(_ r: Ref) -> PHPSymbolRecord { orderedFiles[Int(r.file)].syms.symbols[Int(r.sym)] }

    private func info(_ r: Ref) -> SymbolInfo {
        let f = orderedFiles[Int(r.file)]
        let s = f.syms.symbols[Int(r.sym)]
        return Self.makeInfo(s, path: f.path)
    }

    private static func makeInfo(_ s: PHPSymbolRecord, path: String) -> SymbolInfo {
        let range = TextRange(start: TextPosition(line: s.line, character: s.column),
                              end: TextPosition(line: s.line, character: s.column + s.name.utf16.count))
        return SymbolInfo(name: s.name, qualifiedName: s.qualifiedName, kind: s.kind,
                          location: SourceLocation(path: path, range: range))
    }

    // MARK: Lookups

    public func symbols(inFile path: String) async -> [SymbolInfo] {
        guard let f = files[path] else { return [] }
        return f.symbols.symbols.map { Self.makeInfo($0, path: path) }
    }

    public func lookupClass(_ fqn: String) async -> [SymbolInfo] {
        rebuildIfNeeded()
        return (typeMap[Self.norm(fqn)] ?? []).map(info)
    }

    public func lookupFunction(_ fqn: String) async -> [SymbolInfo] {
        rebuildIfNeeded()
        return (funcMap[Self.norm(fqn)] ?? []).map(info)
    }

    private static func norm(_ s: String) -> String {
        var x = s
        if x.hasPrefix("\\") { x.removeFirst() }
        return x.lowercased()
    }

    public func lookupMember(classFQN: String, member: String) async -> [SymbolInfo] {
        rebuildIfNeeded()
        return memberLookup(classFQN: classFQN, member: member)
    }

    private func memberLookup(classFQN: String, member: String) -> [SymbolInfo] {
        var m = member
        if m.hasPrefix("$") { m.removeFirst() }
        let target = m.lowercased()
        var queue = [Self.norm(classFQN)]
        var visited = Set<String>()
        var qi = 0
        while qi < queue.count, visited.count < 64 {
            let key = queue[qi]; qi += 1
            if !visited.insert(key).inserted { continue }
            let own = (memberMap[key] ?? []).filter { String(decoding: $0.lname, as: UTF8.self) == target }
            if !own.isEmpty { return own.map(info) }
            for t in typeMap[key] ?? [] {
                let rec = record(t)
                for x in rec.traits { queue.append(Self.norm(x)) }
                if let p = rec.parent { queue.append(Self.norm(p)) }
                for x in rec.interfaces { queue.append(Self.norm(x)) }
            }
        }
        return []
    }

    /// The class followed by its ancestors (`extends` chain). Ancestors that are not indexed are included with a nil path.
    public func classChain(_ fqn: String) async -> [(fqn: String, path: String?)] {
        rebuildIfNeeded()
        var out: [(fqn: String, path: String?)] = []
        var cur: String? = fqn.hasPrefix("\\") ? String(fqn.dropFirst()) : fqn
        var seen = Set<String>()
        while let c = cur, out.count < 24, seen.insert(c.lowercased()).inserted {
            if let r = typeMap[c.lowercased()]?.first {
                out.append((orderedFiles[Int(r.file)].syms.symbols[Int(r.sym)].qualifiedName, orderedFiles[Int(r.file)].path))
                cur = record(r).parent
            } else {
                out.append((c, nil)); cur = nil
            }
        }
        return out
    }

    // MARK: Search

    private static func humpStarts(_ name: [UInt8]) -> [Bool] {
        var out = [Bool](repeating: false, count: name.count)
        for i in 0..<name.count {
            let c = name[i]
            if i == 0 { out[i] = true; continue }
            let p = name[i - 1]
            let isUpper = c >= 65 && c <= 90
            let pUpper = p >= 65 && p <= 90
            let isDigit = c >= 48 && c <= 57
            let pDigit = p >= 48 && p <= 57
            if p == 95 || p == 92 || p == 36 { out[i] = true }
            else if isUpper && !pUpper { out[i] = true }
            else if isUpper && pUpper && i + 1 < name.count && name[i + 1] >= 97 && name[i + 1] <= 122 { out[i] = true }
            else if isDigit && !pDigit { out[i] = true }
        }
        return out
    }

    private static func humpMatch(_ q: [UInt8], _ lname: [UInt8], _ starts: [Bool], qi: Int, ni: Int, consecutive: Bool) -> Bool {
        if qi == q.count { return true }
        var i = ni
        while i < lname.count {
            if lname[i] == q[qi] && (starts[i] || (consecutive && i == ni)) {
                if humpMatch(q, lname, starts, qi: qi + 1, ni: i + 1, consecutive: true) { return true }
            }
            i += 1
        }
        return false
    }

    /// 5 exact, 4 prefix, 3 camel hump, 2 substring, 1 subsequence, 0 none.
    private static func tier(q: [UInt8], lname: [UInt8], original: () -> String) -> Int {
        if q.isEmpty { return 3 }
        if lname == q { return 5 }
        if lname.count >= q.count && lname.starts(with: q) { return 4 }
        // subsequence reject
        var qi = 0
        for c in lname where qi < q.count && c == q[qi] { qi += 1 }
        if qi < q.count { return 0 }
        if q.count >= 2 {
            let orig = Array(original().utf8)
            if orig.count == lname.count {
                let starts = humpStarts(orig)
                if humpMatch(q, lname, starts, qi: 0, ni: 0, consecutive: false) { return 3 }
            }
        }
        if lname.count >= q.count {
            let n = lname.count, m = q.count
            var i = 0
            while i + m <= n {
                if lname[i] == q[0] && Array(lname[i..<(i + m)]) == q { return 2 }
                i += 1
            }
        }
        return 1
    }

    public func search(_ query: String, kinds: Set<SymbolInfo.Kind>? = nil, limit: Int = 100) async -> [SymbolInfo] {
        rebuildIfNeeded()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return [] }
        var scored: [(score: Int, ref: Ref)] = []

        func rank(_ t: Int, _ rec: PHPSymbolRecord, _ len: Int) -> Int {
            t * 100_000 - min(len, 500) * 100 + (rec.kind.isPHPType ? 50 : (rec.container == nil ? 20 : 0))
        }

        if let r = trimmed.range(of: "::") {
            let cq = Array(trimmed[..<r.lowerBound].lowercased().utf8)
            let mq = Array(trimmed[r.upperBound...].lowercased().utf8)
            var classKeys = Set<String>()
            for (_, rs) in typeMap {
                for ref in rs {
                    let rec = record(ref)
                    if Self.tier(q: cq, lname: ref.lname, original: { rec.name }) > 0 { classKeys.insert(rec.qualifiedName.lowercased()) }
                }
            }
            for key in classKeys {
                for ref in memberMap[key] ?? [] {
                    let rec = record(ref)
                    if let kinds, !kinds.contains(rec.kind) { continue }
                    let t = Self.tier(q: mq, lname: ref.lname, original: { rec.name })
                    if t > 0 { scored.append((rank(t, rec, ref.lname.count), ref)) }
                }
            }
        } else if trimmed.contains("\\") {
            var fq = trimmed.lowercased()
            if fq.hasPrefix("\\") { fq.removeFirst() }
            let q = Array(fq.utf8)
            for ref in refs {
                let rec = record(ref)
                if rec.container != nil { continue }
                if let kinds, !kinds.contains(rec.kind) { continue }
                let l = Array(rec.qualifiedName.lowercased().utf8)
                if l.count < q.count { continue }
                var t = 0
                if l == q { t = 5 } else if l.starts(with: q) { t = 4 }
                else {
                    var qi = 0
                    for c in l where qi < q.count && c == q[qi] { qi += 1 }
                    if qi == q.count {
                        t = 1
                        if fq.count > 0, rec.qualifiedName.lowercased().contains(fq) { t = 2 }
                    }
                }
                if t > 0 { scored.append((rank(t, rec, rec.name.utf8.count), ref)) }
            }
        } else {
            let q = Array(trimmed.lowercased().utf8)
            for ref in refs {
                let rec = record(ref)
                if let kinds, !kinds.contains(rec.kind) { continue }
                let t = Self.tier(q: q, lname: ref.lname, original: { rec.name })
                if t > 0 { scored.append((rank(t, rec, ref.lname.count), ref)) }
            }
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            let a = record($0.ref), b = record($1.ref)
            if a.name != b.name { return a.name < b.name }
            return orderedFiles[Int($0.ref.file)].path < orderedFiles[Int($1.ref.file)].path
        }
        return scored.prefix(limit).map { info($0.ref) }
    }

    // MARK: Definition

    private static func isIdUnit(_ c: UInt16) -> Bool {
        (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c == 92 || c >= 128 || (c >= 48 && c <= 57)
    }

    public func definition(in text: String, path: String, offset: Int) async -> [SourceLocation] {
        rebuildIfNeeded()
        let u = Array(text.utf16)
        guard offset >= 0, offset <= u.count else { return [] }
        var s = offset, e = offset
        while s > 0, Self.isIdUnit(u[s - 1]) { s -= 1 }
        while e < u.count, Self.isIdUnit(u[e]) { e += 1 }
        if s == e { return [] }
        if s > 0, u[s - 1] == 36 { return [] } // variable
        var word = String(utf16CodeUnits: Array(u[s..<e]), count: e - s)
        if word.hasSuffix("\\") { word.removeLast() }
        if word.isEmpty { return [] }

        let local = PHPSymbolExtractor.extract(source: text, path: path)
        let curLine = text.position(ofUTF16Offset: offset).line
        let curClass = local.symbols.filter { $0.kind.isPHPType && $0.line <= curLine && curLine <= $0.endLine }
            .max { $0.line < $1.line }

        func skipWS(_ i: Int, back: Bool) -> Int {
            var j = i
            if back { while j > 0, u[j - 1] <= 32 { j -= 1 } } else { while j < u.count, u[j] <= 32 { j += 1 } }
            return j
        }
        func identBefore(_ end: Int) -> String {
            var b = end
            while b > 0, Self.isIdUnit(u[b - 1]) || u[b - 1] == 36 { b -= 1 }
            return String(utf16CodeUnits: Array(u[b..<end]), count: end - b)
        }
        func locs(_ infos: [SymbolInfo]) -> [SourceLocation] { infos.map { $0.location } }

        func memberOfClass(_ cls: String) -> [SourceLocation] {
            if word.lowercased() == "class" { return locs(typeMapInfos(cls)) }
            return locs(memberLookup(classFQN: cls, member: word))
        }
        func typeMapInfos(_ fqn: String) -> [SymbolInfo] { (typeMap[Self.norm(fqn)] ?? []).map(info) }

        func localMember(_ cls: PHPSymbolRecord) -> [SourceLocation] {
            var m = word
            if m.hasPrefix("$") { m.removeFirst() }
            let hits = local.symbols.filter { $0.container == cls.qualifiedName && $0.name.lowercased() == m.lowercased() }
            if !hits.isEmpty { return hits.map { Self.makeInfo($0, path: path).location } }
            var seen: [String] = cls.traits
            if let p = cls.parent { seen.append(p) }
            seen.append(contentsOf: cls.interfaces)
            for p in seen {
                let r = memberLookup(classFQN: p, member: m)
                if !r.isEmpty { return locs(r) }
            }
            return []
        }

        func classTarget(_ name: String) -> [SourceLocation]? {
            let low = name.lowercased()
            if low == "self" || low == "static" { return curClass.map { [$0] }.map { $0.map { c in Self.makeInfo(c, path: path).location } } }
            if low == "parent" {
                if let p = curClass?.parent { return locs(typeMapInfos(p)) }
                return []
            }
            return locs(typeMapInfos(local.resolveClassName(name)))
        }
        func classFQN(_ name: String) -> (String, PHPSymbolRecord?)? {
            let low = name.lowercased()
            if low == "self" || low == "static" { return curClass.map { ($0.qualifiedName, $0) } }
            if low == "parent" { return curClass?.parent.map { ($0, nil) } }
            return (local.resolveClassName(name), nil)
        }

        let p = skipWS(s, back: true)
        // Static access: Foo::member
        if p >= 2, u[p - 1] == 58, u[p - 2] == 58 {
            let q = skipWS(p - 2, back: true)
            let cn = identBefore(q)
            guard !cn.isEmpty, let (fqn, localRec) = classFQN(cn) else { return [] }
            if let lr = localRec, word.lowercased() != "class" {
                let r = localMember(lr)
                if !r.isEmpty { return r }
            }
            return memberOfClass(fqn)
        }
        // Instance access: $x->member
        if p >= 2, (u[p - 1] == 62 && u[p - 2] == 45) {
            var q = p - 2
            if q > 0, u[q - 1] == 63 { q -= 1 }
            let recv = identBefore(skipWS(q, back: true))
            if recv == "$this", let cc = curClass {
                let r = localMember(cc)
                if !r.isEmpty { return r }
                return locs(memberLookup(classFQN: cc.qualifiedName, member: word))
            }
            // best effort: unique-ish method / property by name anywhere
            let target = word.lowercased()
            var out: [SourceLocation] = []
            for ref in refs where String(decoding: ref.lname, as: UTF8.self) == target {
                let rec = record(ref)
                if rec.kind == .method || rec.kind == .property { out.append(info(ref).location) }
                if out.count >= 20 { break }
            }
            return out
        }
        // `new X`
        let prevWord = identBefore(p)
        if prevWord.lowercased() == "new" { return classTarget(word) ?? [] }
        // Skip declarations of functions
        if prevWord.lowercased() == "function" { return [] }
        let a = skipWS(e, back: false)
        if a + 1 < u.count, u[a] == 58, u[a + 1] == 58 { return classTarget(word) ?? [] }
        if a < u.count, u[a] == 40 { // function call
            for cand in local.resolveFunctionCandidates(word) {
                let r = funcMap[Self.norm(cand)] ?? []
                if !r.isEmpty { return r.map { info($0).location } }
            }
            return []
        }
        // `use Foo\Bar;` lines are absolute names
        var ls = s
        while ls > 0, u[ls - 1] != 10 { ls -= 1 }
        let lineStart = String(utf16CodeUnits: Array(u[ls..<min(s, u.count)]), count: min(s, u.count) - ls)
        let trimmedLine = lineStart.trimmingCharacters(in: .whitespaces)
        if trimmedLine == "use" || trimmedLine == "use function" || trimmedLine == "use const" {
            return locs(typeMapInfos(word))
        }
        if let f = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(f) || word.contains("\\") {
            return locs(typeMapInfos(local.resolveClassName(word)))
        }
        return []
    }
}
