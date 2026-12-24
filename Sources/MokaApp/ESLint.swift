import AppKit
import MokaCore

/// The project's own ESLint: the one in its `node_modules`, with its configuration.
struct ESLint: Equatable {
    let executable: String
    /// Where it runs: the folder with the configuration nearest to the file, which in a monorepo is the package's.
    let folder: String

    static let extensions: Set<String> = ["js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "vue", "svelte"]
    private static let configurations = ["js", "mjs", "cjs", "ts", "mts", "cts"].map { "eslint.config." + $0 }
        + ["", ".js", ".cjs", ".json", ".yml", ".yaml"].map { ".eslintrc" + $0 }

    /// nil for a file it does not check, and in a project without it or without a configuration for it.
    static func find(for path: String, root: String) -> ESLint? {
        guard extensions.contains((path as NSString).pathExtension.lowercased()), path.hasPrefix(root + "/") else { return nil }
        let fm = FileManager.default
        var folder = (path as NSString).deletingLastPathComponent, executable: String?, configured: String?
        while true {
            if executable == nil, fm.isExecutableFile(atPath: folder + "/node_modules/.bin/eslint") { executable = folder + "/node_modules/.bin/eslint" }
            if configured == nil, configurations.contains(where: { fm.fileExists(atPath: folder + "/" + $0) }) || isInPackage(folder) { configured = folder }
            if let executable, let configured { return ESLint(executable: executable, folder: configured) }
            guard folder != root else { return nil }
            folder = (folder as NSString).deletingLastPathComponent
        }
    }

    private static func isInPackage(_ folder: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: folder + "/package.json"),
              let package = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return package["eslintConfig"] != nil
    }

    /// Parses `--format json`: `[{filePath, messages: [{ruleId, severity, message, line, column, endLine, endColumn, fatal}]}]`.
    static func parse(_ output: String) -> [Diagnostic] {
        // A plugin may print before it.
        guard let start = output.range(of: #"\[\s*\{\s*"filePath""#, options: .regularExpression)?.lowerBound,
              let files = try? JSONSerialization.jsonObject(with: Data(output[start...].utf8)) as? [[String: Any]] else { return [] }
        return files.flatMap { $0["messages"] as? [[String: Any]] ?? [] }.compactMap { m in
            let rule = m["ruleId"] as? String
            // Without a rule it is about the file ("File ignored…"), unless the file cannot be read as code.
            guard let message = m["message"] as? String, rule != nil || m["fatal"] as? Bool == true else { return nil }
            let line = max(1, m["line"] as? Int ?? 1) - 1, column = max(1, m["column"] as? Int ?? 1) - 1
            let start = TextPosition(line: line, character: column)
            var end = TextPosition(line: max(1, m["endLine"] as? Int ?? 0) - 1, character: max(1, m["endColumn"] as? Int ?? 0) - 1)
            if (end.line, end.character) <= (line, column) { end = TextPosition(line: line, character: column + 1) }
            return Diagnostic(range: TextRange(start: start, end: end), severity: m["severity"] as? Int == 2 ? .error : .warning,
                              message: message + (rule.map { " (\($0))" } ?? ""), source: "eslint")
        }
    }
}

extension ProjectWindowController {
    var staticAnalysisEnabled: Bool { settings.isEnabled(.staticAnalysis) && !projectSettings.disabledPlugins.contains(.staticAnalysis) }

    @objc func fixESLintProblems(_ sender: Any?) {
        guard let doc = current.activeDocument else { return }
        guard let eslint = ESLint.find(for: doc.path, root: current.path) else {
            statusBar.progress.stringValue = "ESLint is not set up for this file"
            NSSound.beep(); return
        }
        guard saveIfSettled(doc) else { return }
        statusBar.progress.stringValue = "Fixing…"
        Task {
            // It ends with 1 when problems are left: those show in the editor.
            let r = try? await Shell.run(eslint.executable, ["--fix", doc.path], cwd: eslint.folder)
            statusBar.progress.stringValue = r.map { $0.exitCode > 1 } ?? true ? "ESLint could not run: " + (r?.stderr.split(separator: "\n").first.map(String.init) ?? "") : ""
            if doc.reloadFromDiskIfClean() { documentReloaded(doc) }
            runStaticAnalysis(doc)
        }
    }
}
