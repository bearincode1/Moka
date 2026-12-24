import Foundation
import MokaCore
import MokaIndex

/// Moka's symbol search and checks for the agents of its sessions: the Moka executable itself, in its `--project-tools`
/// mode, as an MCP server over stdio.
enum ProjectTools {
    struct Configuration: Codable, Equatable, Sendable {
        /// The session's folder; nothing outside is read.
        var root: String
        /// Where the project's symbol index keeps what it read, shared by its worktrees.
        var cache: String
        var excluded: [String]
        var symbols: Bool
        var analysis: Bool
    }

    static let serverName = "moka", flag = "--project-tools"

    /// The `mcpServers` entry of a session; nil when the running program is not Moka (the tests' runner).
    static func entry(_ c: Configuration, executable: String? = Bundle.main.executablePath) -> [String: Any]? {
        guard let executable, (executable as NSString).lastPathComponent == "Moka", let data = try? JSONEncoder().encode(c) else { return nil }
        return ["name": serverName, "command": executable, "args": [flag, String(decoding: data, as: UTF8.self)], "env": [[String: String]]()]
    }

    static func configuration(in arguments: [String]) -> Configuration? {
        guard arguments.count == 3, arguments[1] == flag else { return nil }
        return try? JSONDecoder().decode(Configuration.self, from: Data(arguments[2].utf8))
    }

    /// Serves until the agent closes the connection; false when the program was started as the app.
    static func serveIfRequested(_ arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.count > 1, arguments[1] == flag else { return false }
        if let c = configuration(in: arguments) { ProjectToolServer(c).serve(input: .standardInput, output: .standardOutput) }
        return true
    }
}

final class ProjectToolServer: Sendable {
    private struct Result { var text: String, isError = false }
    private struct Failure: Error { let text: String }

    private let c: ProjectTools.Configuration, root: String
    private let index: SymbolIndex?
    static let mostFiles = 100, mostProblems = 200, mostSymbols = 50

    init(_ c: ProjectTools.Configuration) {
        self.c = c
        root = canonicalPath(c.root)
        // The index reads PHP only.
        let isPHP = FileManager.default.fileExists(atPath: root + "/composer.json")
            || (try? FileManager.default.contentsOfDirectory(atPath: root))?.contains { $0.hasSuffix(".php") } == true
        index = c.symbols && isPHP ? SymbolIndex(root: root, cacheDirectory: URL(fileURLWithPath: c.cache), excludedFolders: c.excluded) : nil
    }

    // MARK: JSON-RPC

    /// Each request on its own, so that a long analysis does not hold up the others.
    func serve(input: FileHandle, output: FileHandle) {
        let lock = NSLock(), group = DispatchGroup()
        var pending = Data(), running: [Task<Void, Never>] = []
        while true {
            let chunk = input.availableData
            if chunk.isEmpty { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending.removeSubrange(pending.startIndex...newline)
                group.enter()
                running.append(Task.detached { [self] in
                    defer { group.leave() }
                    guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let answer = await handle(message),
                          let data = try? JSONSerialization.data(withJSONObject: answer) else { return }
                    lock.withLock { try? output.write(contentsOf: data + Data([0x0A])) }
                })
            }
        }
        // Nobody reads any more: the analysers stop too.
        running.forEach { $0.cancel() }
        _ = group.wait(timeout: .now() + 3)
    }

    /// The reply to one message; nil for a notification.
    func handle(_ message: [String: Any]) async -> [String: Any]? {
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        func reply(_ result: [String: Any]) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": result] }
        func refuse(_ code: Int, _ text: String) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": text] as [String: Any]] }
        switch message["method"] as? String ?? "" {
        case "initialize":
            return reply(["protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18", "capabilities": ["tools": [String: Any]()],
                          "serverInfo": ["name": ProjectTools.serverName, "version": "1"],
                          "instructions": "The IDE's own knowledge of this project. After you change code, and before you say you are done, call check_files."
                              + (index == nil ? "" : " To find where a PHP class, function or method is declared, find_symbol is quicker and surer than a text search.")])
        case "ping": return reply([:])
        case "tools/list": return reply(["tools": tools])
        case "tools/call":
            let name = params["name"] as? String ?? "", a = params["arguments"] as? [String: Any] ?? [:]
            guard tools.contains(where: { $0["name"] as? String == name }) else { return refuse(-32602, "Unknown tool: \(name)") }
            let r: Result
            do { r = name == "find_symbol" ? try await findSymbol(a) : try await checkFiles(a) }
            catch { r = Result(text: (error as? Failure)?.text ?? error.localizedDescription, isError: true) }
            return reply(["content": [["type": "text", "text": r.text]], "isError": r.isError])
        case let method: return refuse(-32601, "Method not found: \(method)")
        }
    }

    private var tools: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any], _ required: [String] = []) -> [String: Any] {
            ["name": name, "description": description, "inputSchema": ["type": "object", "properties": properties, "required": required] as [String: Any]]
        }
        let find = tool("find_symbol", "Finds where PHP classes, interfaces, traits, enums, functions, methods, properties and constants are declared, "
            + "in the project and in vendor. Up to \(Self.mostSymbols), best matches first, as `kind name  path:line`.",
            ["query": ["type": "string", "description": "A name or part of it (`Cart`, `usrRepo`), a qualified name (`App\\Models\\User`) or a member (`Cart::total`)."]], ["query"])
        let check = tool("check_files", "Checks files for errors as the IDE does: PHP syntax and, where the project has them, its own PHPStan, Psalm and ESLint. "
            + "Call it after changing code.",
            ["paths": ["type": "array", "items": ["type": "string"], "description": "Files, relative to the project. Without it: every file with uncommitted changes."] as [String: Any]])
        return index == nil ? [check] : [find, check]
    }

    // MARK: Symbols

    private func findSymbol(_ a: [String: Any]) async throws -> Result {
        guard let index, let query = (a["query"] as? String)?.trimmingCharacters(in: .whitespaces), !query.isEmpty else { throw Failure(text: "find_symbol needs a query.") }
        await index.build(progress: nil)   // only what changed is read again
        let found = await index.search(query, limit: Self.mostSymbols)
        if found.isEmpty { return Result(text: "No symbol matches \(query).") }
        return Result(text: found.map { "\($0.kind.rawValue) \($0.qualifiedName)  \(relative($0.location.path)):\($0.location.range.start.line + 1)" }.joined(separator: "\n"))
    }

    // MARK: Checks

    private func relative(_ path: String) -> String { path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path }

    private func file(_ name: String) throws -> String {
        let path = canonicalPath(URL(fileURLWithPath: name.hasPrefix("/") ? name : root + "/" + name).standardizedFileURL.path)
        guard path.hasPrefix(root + "/") else { throw Failure(text: "\(name) is outside the project.") }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { throw Failure(text: "No such file: \(name)") }
        guard !isFolder.boolValue else { throw Failure(text: "\(name) is a folder: name its files.") }
        return path
    }

    private func changedFiles() async throws -> [String] {
        let names = try await Shell.output("git", ["ls-files", "-z", "--modified", "--others", "--exclude-standard"], cwd: root)
            + Shell.output("git", ["diff", "-z", "--cached", "--name-only", "--relative", "--diff-filter=d"], cwd: root)
        return Set(names.split(separator: "\0").map(String.init)).sorted().compactMap { try? file($0) }
    }

    private func checkFiles(_ a: [String: Any]) async throws -> Result {
        let named = a["paths"] as? [String]
        let all: [String]
        if let named, !named.isEmpty { all = try named.map(file) } else { all = try await changedFiles() }
        if all.isEmpty { return Result(text: "No changed files.") }
        let paths = Array(all.prefix(Self.mostFiles)), php = paths.filter { $0.hasSuffix(".php") && !$0.hasSuffix(".blade.php") }
        var found: [(path: String, Diagnostic)] = [], used: [String] = [], failed: [String] = [], checked = Set<String>()

        if !php.isEmpty, Shell.which("php") != nil {
            used.append("php -l"); checked.formUnion(php)
            for (path, r) in await each(php, { try await Shell.run("php", ["-l", "-d", "display_errors=stderr", "-d", "error_reporting=E_ALL"], stdin: Self.text($0), stopsOnCancel: true) }) {
                if let r { found += PHPLint.parse(r.stdout + "\n" + r.stderr, text: Self.text(path)).map { (path, $0) } } else { failed.append("php could not check \(relative(path)).") }
            }
        }
        if c.analysis, !php.isEmpty, let (tool, executable) = StaticAnalysis.detect(root: root) {
            used.append(tool.rawValue); checked.formUnion(php)
            func problem(_ r: ShellResult?) -> String? {
                guard let r else { return "\(tool.rawValue) could not run." }
                guard r.stdout.contains(where: { $0 == "{" || $0 == "[" }) else {
                    let why = (r.stderr + "\n" + r.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
                    return r.exitCode == 0 && why.isEmpty ? nil : "\(tool.rawValue) could not run: \(why.prefix(600))"
                }
                return nil
            }
            if tool == .phpstan {   // one run for all: it reads the project once
                let r = try? await Shell.run(executable, StaticAnalysis.arguments(tool, file: php[0], root: root) + php.dropFirst(), cwd: root, stopsOnCancel: true)
                if let why = problem(r) { failed.append(why) }
                for path in php { found += StaticAnalysis.parsePHPStan(r?.stdout ?? "", file: path, text: Self.text(path), exact: true).map { (path, $0) } }
            } else {
                for (path, r) in await each(php, { try await Shell.run(executable, StaticAnalysis.arguments(tool, file: $0, root: self.root), cwd: self.root, stopsOnCancel: true) }) {
                    if let why = problem(r) { if !failed.contains(why) { failed.append(why) } }
                    else { found += StaticAnalysis.parsePsalm(r?.stdout ?? "", text: Self.text(path)).map { (path, $0) } }
                }
            }
        }
        let scripts = c.analysis ? paths.filter { ESLint.find(for: $0, root: root) != nil } : []
        if !scripts.isEmpty {
            used.append("ESLint"); checked.formUnion(scripts)
            let runs = await each(scripts) { path -> ShellResult in
                let eslint = ESLint.find(for: path, root: self.root)!
                return try await Shell.run(eslint.executable, ["--format", "json", path], cwd: eslint.folder, stopsOnCancel: true)
            }
            for (path, r) in runs {
                if let r, r.exitCode < 2 { found += ESLint.parse(r.stdout).map { (path, $0) } }
                else {
                    let why = "ESLint could not run" + (r.map { ": " + $0.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600) } ?? ".")
                    if !failed.contains(why) { failed.append(why) }
                }
            }
        }

        if checked.isEmpty { return Result(text: "Nothing here checks \(paths.map(relative).joined(separator: ", ")).") }
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let scope = "\(count(checked.count, "file")) (checked with \(used.joined(separator: ", ")))"
        var lines = failed
        // One that did not run may have had something to say.
        if found.isEmpty { lines.append(failed.isEmpty ? "No problems in \(scope)." : "The other checks found nothing in \(scope).") }
        else {
            lines.append("\(count(found.count, "problem")) in \(scope):")
            lines += found.prefix(Self.mostProblems).map { path, d in
                let level = d.severity == .error ? "error" : "warning"
                return "\(relative(path)):\(d.range.start.line + 1):\(d.range.start.character + 1): \(level): \(d.message.replacingOccurrences(of: "\n", with: " "))" + (d.source.map { " (\($0))" } ?? "")
            }
            if found.count > Self.mostProblems { lines.append("… and \(found.count - Self.mostProblems) more.") }
        }
        if all.count > paths.count { lines.append("Only the first \(paths.count) of \(all.count) files were checked: name the others in paths.") }
        return Result(text: lines.joined(separator: "\n"), isError: !failed.isEmpty)
    }

    private static func text(_ path: String) -> String { FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    /// Four at a time; the results in the order of the files.
    private func each(_ paths: [String], _ run: @escaping @Sendable (String) async throws -> ShellResult) async -> [(String, ShellResult?)] {
        await withTaskGroup(of: (Int, ShellResult?).self) { group in
            var out = [ShellResult?](repeating: nil, count: paths.count), next = 0
            func add() { guard next < paths.count else { return }; let i = next; next += 1; group.addTask { (i, try? await run(paths[i])) } }
            for _ in 0..<4 { add() }
            for await (i, r) in group { out[i] = r; add() }
            return zip(paths, out).map { ($0, $1) }
        }
    }
}
