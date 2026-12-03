import Foundation
import IDEmCore

/// One secret value taken from a copied credential file. Lives in memory only, for the duration of one gate check:
/// it is never stored, logged or put into an error message.
struct SecretValue: Sendable {
    let key: String
    let file: String
    let value: String
}

/// Where a secret value was found. Deliberately has no value field.
public struct SecretValueFinding: Hashable, Sendable {
    public let key: String
    public let file: String
    public let path: String
    public let commit: String?
}

/// The commit or publish contains the VALUE of a copied credential. Unlike an exact copy of the file, this can be a false
/// positive, so the Finish sheet may offer an explicit, one-attempt override.
public struct SecretValueError: LocalizedError {
    public let findings: [SecretValueFinding]
    let ending: String

    public var errorDescription: String? {
        let shown = findings.prefix(5).map { f -> String in
            var s = "\(f.key) from \(f.file) appears in \(f.path)"
            if let c = f.commit { s += " (commit \(c))" }
            return s
        }
        let more = findings.count > 5 ? "\n… and \(findings.count - 5) more" : ""
        return "A secret value from your credential files was found: " + shown.joined(separator: "; ") + more + ". " + ending
    }

    /// The sentence the confirmation alert shows (names the key, never the value).
    public var confirmationText: String {
        let f = findings[0]
        var s = "This commit contains the value of \(f.key) from your \(f.file) in \(f.path)."
        if findings.count > 1 { s += " (\(findings.count - 1) more found.)" }
        return s + " Publish anyway?"
    }
}

enum SecretExtractor {
    static let keyHints = ["KEY", "SECRET", "TOKEN", "PASS", "PWD", "AUTH", "CREDENTIAL", "PRIVATE", "DSN", "CERT", "SALT", "SIGNATURE"]
    static let keyFileExtensions: Set<String> = ["pem", "key", "crt", "cer", "p8", "p12", "pfx", "ppk", "der"]

    static func isTrivial(_ v: String) -> Bool {
        v.count < 8 || ["true", "false", "null", "localhost", "127.0.0.1"].contains(v.lowercased()) || v.allSatisfy(\.isNumber)
    }

    static func looksHighEntropy(_ v: String) -> Bool {
        guard v.count >= 16 else { return false }
        var lower = false, upper = false, digit = false, symbol = false
        for ch in v.unicodeScalars {
            switch ch {
            case "a"..."z": lower = true
            case "A"..."Z": upper = true
            case "0"..."9": digit = true
            case " ": break
            default: symbol = true
            }
        }
        return [lower, upper, digit, symbol].filter { $0 }.count >= 3
    }

    static func extract(_ text: String, file: String) -> [SecretValue] {
        let name = (file as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        var out: [SecretValue] = []
        func add(_ key: String, _ value: String) {
            if !isTrivial(value) { out.append(SecretValue(key: key, file: file, value: value)) }
        }
        if ext == "json", let data = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            walk(obj, key: file) { add($0, $1) }
            return out
        }
        if text.contains("-----BEGIN") || keyFileExtensions.contains(ext) {
            for line in text.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.count >= 16, !t.hasPrefix("-----") { add("key material", t) }
            }
            return out
        }
        for line in text.split(whereSeparator: \.isNewline) {
            var t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { continue }
            if t.hasPrefix("export ") { t = String(t.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard let eq = t.firstIndex(of: "=") else { continue }
            let key = t[..<eq].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.allSatisfy({ $0.isLetter || $0.isNumber || "_.-".contains($0) }) else { continue }
            var v = t[t.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if let q = v.first, q == "\"" || q == "'" {
                let rest = v.dropFirst()
                v = rest.lastIndex(of: q).map { String(rest[..<$0]) } ?? String(rest)
            } else if let r = v.range(of: " #") {
                v = String(v[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            let upper = key.uppercased()
            if keyHints.contains(where: { upper.contains($0) }) || looksHighEntropy(v) { add(key, v) }
        }
        return out
    }

    private static func walk(_ node: Any, key: String, _ add: (String, String) -> Void) {
        if let s = node as? String { add(key, s) }
        else if let d = node as? [String: Any] { for (k, v) in d { walk(v, key: k, add) } }
        else if let a = node as? [Any] { for v in a { walk(v, key: key, add) } }
    }
}

/// Reads blob contents with `git cat-file --batch` and looks for secret values in them.
enum BlobScanner {
    static let maxBlobBytes = 5 << 20

    /// `<sha> <type> <size>` for each object (objects that do not exist are left out).
    static func infos(_ shas: [String], root: String) async throws -> [String: (type: String, size: Int)] {
        guard !shas.isEmpty else { return [:] }
        let r = try await Shell.run("git", ["cat-file", "--batch-check"], cwd: root, stdin: shas.joined(separator: "\n") + "\n")
        guard r.succeeded else { throw ShellError.nonZeroExit(command: "git cat-file --batch-check", code: r.exitCode, stderr: r.stderr) }
        var out: [String: (String, Int)] = [:]
        for line in r.stdout.split(separator: "\n") {
            let f = line.split(separator: " ")
            if f.count == 3, let n = Int(f[2]) { out[String(f[0])] = (String(f[1]), n) }
        }
        return out
    }

    /// For each blob (sha), the indexes of `values` whose bytes occur in it. Binary (NUL in the first 8 KiB) and oversized blobs are skipped.
    static func scan(_ shas: [String], values: [SecretValue], root: String) async throws -> [String: [Int]] {
        guard !shas.isEmpty, !values.isEmpty else { return [:] }
        let needles = values.map { Array($0.value.utf8) }
        return try await Task.detached { try scanBlocking(shas, needles: needles, root: root) }.value
    }

    private static func scanBlocking(_ shas: [String], needles: [[UInt8]], root: String) throws -> [String: [Int]] {
        guard let git = Shell.which("git") else { throw ShellError.launchFailed("git not found on PATH") }
        let list = NSTemporaryDirectory() + "idem-scan-\(UUID().uuidString)"
        try (shas.joined(separator: "\n") + "\n").write(toFile: list, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: list) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: git)
        p.arguments = ["cat-file", "--batch"]
        p.environment = Shell.environment
        p.currentDirectoryURL = URL(fileURLWithPath: root)
        p.standardInput = FileHandle(forReadingAtPath: list)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let reader = ByteReader(out.fileHandleForReading)
        var hits: [String: [Int]] = [:]
        while let header = reader.line() {
            let f = header.split(separator: " ")
            guard f.count == 3, let n = Int(f[2]) else { continue }   // "<sha> missing"
            guard let body = reader.take(n + 1) else { break }          // content plus the trailing newline
            if body.prefix(8192).contains(0) { continue }
            var found: [Int] = []
            body.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                guard let base = buf.baseAddress else { return }
                for (i, needle) in needles.enumerated() where !needle.isEmpty && needle.count <= n {
                    if needle.withUnsafeBytes({ memmem(base, n, $0.baseAddress!, needle.count) }) != nil { found.append(i) }
                }
            }
            if !found.isEmpty { hits[String(f[0])] = found }
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ShellError.nonZeroExit(command: "git cat-file --batch", code: p.terminationStatus, stderr: "") }
        return hits
    }
}

private final class ByteReader {
    private let handle: FileHandle
    private var buf: [UInt8] = []
    private var pos = 0
    init(_ h: FileHandle) { handle = h }

    private func fill() -> Bool {
        guard let d = (try? handle.read(upToCount: 1 << 16)) ?? nil, !d.isEmpty else { return false }
        if pos > 0 { buf.removeFirst(pos); pos = 0 }
        buf.append(contentsOf: d)
        return true
    }

    func line() -> String? {
        while true {
            if let i = buf[pos...].firstIndex(of: 0x0A) {
                let s = String(decoding: buf[pos..<i], as: UTF8.self)
                pos = i + 1
                return s
            }
            guard fill() else { return nil }
        }
    }

    func take(_ n: Int) -> [UInt8]? {
        while buf.count - pos < n { guard fill() else { return nil } }
        let r = Array(buf[pos..<(pos + n)])
        pos += n
        return r
    }
}
