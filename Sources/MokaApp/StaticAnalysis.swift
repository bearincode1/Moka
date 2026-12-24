import AppKit
import MokaCore

/// PHPStan / Psalm integration: runs the project's own analyser on save and maps findings to diagnostics. For JavaScript, see `ESLint`.
enum StaticAnalysis {
    enum Tool: String { case phpstan = "PHPStan", psalm = "Psalm" }

    static func detect(root: String) -> (Tool, String)? {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/vendor/bin/phpstan") { return (.phpstan, root + "/vendor/bin/phpstan") }
        if fm.fileExists(atPath: root + "/vendor/bin/psalm") { return (.psalm, root + "/vendor/bin/psalm") }
        return nil
    }

    static func arguments(_ tool: Tool, file: String, root: String = "") -> [String] {
        switch tool {
        case .phpstan:
            var args = ["analyse", "--error-format=json", "--no-progress", "--no-interaction", "--memory-limit=1G"]
            let fm = FileManager.default
            let hasConfig = ["phpstan.neon", "phpstan.neon.dist", "phpstan.dist.neon"].contains { fm.fileExists(atPath: root + "/" + $0) }
            if !hasConfig { args.append("--level=5") }
            return args + [file]
        case .psalm: return ["--output-format=json", "--no-progress", "--no-cache", file]
        }
    }

    /// `exact`: a run over several files, where one of the same name elsewhere is another.
    /// Parses PHPStan JSON. Classic: `{"files": {"/abs": {"messages": [...]}}}`; newer: `{"error_details": {"/abs": [...]}}`.
    static func parsePHPStan(_ json: String, file: String, text: String, exact: Bool = false) -> [Diagnostic] {
        guard let start = json.firstIndex(of: "{"),
              let obj = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [String: Any] else { return [] }
        var perFile: [String: [[String: Any]]] = [:]
        if let files = obj["files"] as? [String: Any] {
            for (p, v) in files { perFile[p] = ((v as? [String: Any])?["messages"] as? [[String: Any]]) ?? [] }
        }
        if let details = obj["error_details"] as? [String: Any] {
            for (p, v) in details { perFile[p] = (v as? [[String: Any]]) ?? [] }
        }
        let target = canonicalPath(file)
        var out: [Diagnostic] = []
        for (path, messages) in perFile where canonicalPath(path) == target || !exact && path.hasSuffix("/" + (file as NSString).lastPathComponent) {
            for m in messages {
                guard let msg = m["message"] as? String else { continue }
                let line = max(0, ((m["line"] as? Int) ?? 1) - 1)
                var message = msg
                if let tip = m["tip"] as? String { message += "\n💡 " + tip }
                if let id = m["identifier"] as? String { message += " (\(id))" }
                out.append(Diagnostic(range: lineRange(line, text), severity: .error, message: message, source: "phpstan"))
            }
        }
        return out
    }

    /// Parses Psalm JSON (`[{severity, line_from, column_from, line_to, column_to, message, file_path}]`).
    static func parsePsalm(_ json: String, text: String) -> [Diagnostic] {
        guard let start = json.firstIndex(of: "["),
              let arr = try? JSONSerialization.jsonObject(with: Data(json[start...].utf8)) as? [[String: Any]] else { return [] }
        return arr.compactMap { m in
            guard let msg = m["message"] as? String else { return nil }
            let l1 = max(0, ((m["line_from"] as? Int) ?? 1) - 1), l2 = max(0, ((m["line_to"] as? Int) ?? 1) - 1)
            let c1 = max(0, ((m["column_from"] as? Int) ?? 1) - 1), c2 = max(0, ((m["column_to"] as? Int) ?? 1) - 1)
            let sev: DiagnosticSeverity = (m["severity"] as? String) == "error" ? .error : .warning
            let type = (m["type"] as? String).map { " (\($0))" } ?? ""
            return Diagnostic(range: TextRange(start: TextPosition(line: l1, character: c1), end: TextPosition(line: l2, character: max(c2, c1 + 1))),
                              severity: sev, message: msg + type, source: "psalm")
        }
    }

    private static func lineRange(_ line: Int, _ text: String) -> TextRange {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let l = lines.indices.contains(line) ? lines[line] : ""
        let indent = l.prefix { $0 == " " || $0 == "\t" }.count
        return TextRange(start: TextPosition(line: line, character: indent),
                         end: TextPosition(line: line, character: max(indent + 1, (String(l) as NSString).length)))
    }
}

extension ProjectWindowController {
    func runStaticAnalysis(_ doc: Document) {
        guard staticAnalysisEnabled else { return }
        let root = current.path
        let path = doc.path
        let run: (exe: String, args: [String], cwd: String, parse: (String) -> [Diagnostic])
        if doc.language == .php, let (tool, exe) = StaticAnalysis.detect(root: root) {
            run = (exe, StaticAnalysis.arguments(tool, file: path, root: root), root, {
                tool == .phpstan ? StaticAnalysis.parsePHPStan($0, file: path, text: doc.text) : StaticAnalysis.parsePsalm($0, text: doc.text)
            })
        } else if let eslint = ESLint.find(for: path, root: root) {
            run = (eslint.executable, ["--format", "json", path], eslint.folder, ESLint.parse)
        } else { return }
        analysisTasks[path]?.cancel()
        analysisTasks[path] = Task { [weak self] in
            let r = try? await Shell.run(run.exe, run.args, cwd: run.cwd, stopsOnCancel: true)
            guard !Task.isCancelled, let r, let self else { return }
            doc.analysisDiagnostics = run.parse(r.stdout)
            doc.mergeDiagnostics()
            if doc === self.current.activeDocument { self.updateStatusBar() }
            if self.activeTool == .problems { self.refreshProblemsPanel() }
        }
    }
}
