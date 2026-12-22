import Foundation

/// What a review sends to its agent: the changed files in batches that fit the budget, each long file split into parts,
/// and the files it leaves out with the reason.
struct ReviewPlan: Sendable {
    struct Batch: Sendable { var text: String; var files: [String] }

    var batches: [Batch] = []
    var skipped: [ReviewCoverage.Skipped] = []
    /// The files whose changes are in a batch.
    var files: [ReviewDiffFile] = []
    /// Files read by the last review and not changed since.
    var unchanged: [ReviewDiffFile] = []

    /// The most batches one file may take.
    static let largestFile = 5

    /// `reading`: what to send when only part of the change is to be read again, by file; the rest of `diff` counts as
    /// read. `source`: the lines of a file's head version.
    init(_ diff: ReviewDiff, reading: ReviewDiff? = nil, budget: Int, source: (String) -> [String]? = { _ in nil }) {
        // Lock files and the like are left out, unless they are all there is.
        let written = diff.files.contains { !$0.isBinary && !$0.hunks.isEmpty && Self.notWritten($0.path) == nil }
        var current = "", length = 0, names: [String] = []
        func flush() {
            guard !current.isEmpty else { return }
            batches.append(Batch(text: current, files: names))
            current = ""; length = 0; names = []
        }
        for file in Self.ordered(diff.files) {
            func skip(_ reason: String) { skipped.append(.init(path: file.path, reason: reason)) }
            if file.isBinary { skip(ReviewCoverage.binary); continue }
            if file.hunks.isEmpty { skip(ReviewCoverage.noTextualChanges); continue }
            if written, let reason = Self.notWritten(file.path) { skip(reason); continue }
            var shown = file
            if let reading {
                guard let again = reading.file(path: file.path) else { unchanged.append(file); continue }
                shown = again
            }
            guard let parts = ReviewPatchText.parts(shown, source: source(file.path), limit: budget), parts.count <= Self.largestFile else {
                skip(ReviewCoverage.tooLarge); continue
            }
            files.append(file)
            for part in parts {
                let more = part.count + 1
                if !current.isEmpty, length + more > budget { flush() }
                current += (current.isEmpty ? "" : "\n") + part
                length += more
                names.append(file.path)
            }
        }
        flush()
    }

    /// The whole change as a list, so that the reviewer of a batch knows what else there is: `*` marks the files in this
    /// batch, and what is not shown says why.
    static func list(_ diff: ReviewDiff, batch: Batch, skipped: [ReviewCoverage.Skipped], unchanged: [ReviewDiffFile] = [], limit: Int = 300) -> String {
        let here = Set(batch.files), known = Set(unchanged.map(\.path))
        let reasons = Dictionary(skipped.map { ($0.path, $0.reason) }, uniquingKeysWith: { a, _ in a })
        // The batch's own files first, should the list be cut.
        let files = diff.files.filter { here.contains($0.path) } + diff.files.filter { !here.contains($0.path) }
        var lines = files.prefix(limit).map { file -> String in
            let note = reasons[file.path].map { " (\($0), not shown)" } ?? (known.contains(file.path) ? " (not changed since the last review)" : "")
            return (here.contains(file.path) ? "* " : "  ") + file.path + ": " + ReviewPatchText.summary(file) + note
        }
        if files.count > limit { lines.append("  and \(files.count - limit) more") }
        return "CHANGED FILES (\(diff.files.count) in all, * = in this batch)\n" + lines.joined(separator: "\n")
    }

    // MARK: Files

    private static let lockFiles: Set<String> = [
        "package-lock.json", "npm-shrinkwrap.json", "yarn.lock", "pnpm-lock.yaml", "bun.lock", "deno.lock", "composer.lock",
        "Gemfile.lock", "Cargo.lock", "poetry.lock", "Pipfile.lock", "uv.lock", "pdm.lock", "go.sum", "Package.resolved",
        "Podfile.lock", "Cartfile.resolved", "mix.lock", "pubspec.lock", "flake.lock", "gradle.lockfile", "packages.lock.json",
    ]
    private static let generatedEndings = [
        ".min.js", ".min.css", ".js.map", ".css.map", ".pb.go", ".pb.swift", ".pb.cc", ".pb.h", "_pb2.py", "_pb2_grpc.py",
        ".g.dart", ".freezed.dart", ".designer.cs", ".snap",
    ]
    private static let vendoredFolders: Set<String> = ["node_modules", "bower_components", "Pods", "Carthage", "__generated__"]
    /// Folders that hold other people's code only at the top of a repository.
    private static let vendoredRoots: Set<String> = ["vendor", "third_party"]

    /// Why nobody wrote this file by hand, told by its name alone: what a file says about itself could hide a change.
    static func notWritten(_ path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        if lockFiles.contains(name) { return ReviewCoverage.lockFile }
        if parts.dropLast().contains(where: vendoredFolders.contains) || (parts.count > 1 && vendoredRoots.contains(parts[0])) {
            return parts.contains("__generated__") ? ReviewCoverage.generated : ReviewCoverage.vendored
        }
        let lower = name.lowercased()
        if lower.contains(".generated.") || generatedEndings.contains(where: lower.hasSuffix) { return ReviewCoverage.generated }
        return nil
    }

    /// The files in their order, each test right after the code it tests, so that both are read together.
    static func ordered(_ files: [ReviewDiffFile]) -> [ReviewDiffFile] {
        var tests: [String: [ReviewDiffFile]] = [:]
        for file in files where ReviewScorecardBuilder.isTestFile(file.path) { tests[subject(file.path), default: []].append(file) }
        guard !tests.isEmpty else { return files }
        var out: [ReviewDiffFile] = [], placed = Set<String>()
        for file in files where !ReviewScorecardBuilder.isTestFile(file.path) {
            out.append(file)
            for test in tests.removeValue(forKey: subject(file.path)) ?? [] { out.append(test); placed.insert(test.path) }
        }
        return out + files.filter { ReviewScorecardBuilder.isTestFile($0.path) && !placed.contains($0.path) }
    }

    /// The name both a file and its test share: "invoice" for Invoice.php, InvoiceTest.php, invoice.test.ts, test_invoice.py.
    private static func subject(_ path: String) -> String {
        var name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        for ending in [".test", ".spec", "_test", "_spec", "tests", "test", "spec"] where name.count > ending.count && name.hasSuffix(ending) {
            name = String(name.dropLast(ending.count)); break
        }
        return name.hasPrefix("test_") ? String(name.dropFirst(5)) : name
    }
}
