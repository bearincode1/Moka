import Foundation
import MokaCore

public enum LanguageServerStatus: Equatable, Sendable {
    case stopped, starting, running, notInstalled(hint: String), failed(String)
}

public enum LSPError: Error, LocalizedError {
    case notRunning
    case notInstalled(String)
    case timeout(String)
    case server(code: Int, message: String)
    case failed(String)
    public var errorDescription: String? {
        switch self {
        case .notRunning: return "Language server is not running"
        case .notInstalled(let h): return "Language server not installed. \(h)"
        case .timeout(let m): return "Language server request timed out: \(m)"
        case .server(let c, let m): return "Language server error \(c): \(m)"
        case .failed(let m): return m
        }
    }
}

/// A file written, or removed, outside the editor.
public struct FileChange: Hashable, Sendable {
    public enum Kind: Int, Sendable { case created = 1, changed = 2, deleted = 3 }
    public var path: String
    public var kind: Kind
    public init(path: String, kind: Kind) { self.path = path; self.kind = kind }
}

/// Keeps the last N lines of stderr (thread-safe).
final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var partial = ""
    func append(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        lock.lock(); defer { lock.unlock() }
        var parts = (partial + text).components(separatedBy: "\n")
        partial = parts.removeLast()
        lines.append(contentsOf: parts)
        if lines.count > 50 { lines.removeFirst(lines.count - 50) }
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return (lines + (partial.isEmpty ? [] : [partial])).joined(separator: "\n")
    }
}

public actor LSPClient {
    public let rootPath: String
    public private(set) var status: LanguageServerStatus = .stopped

    private let command: LanguageServerCommand
    private let languages: Set<Language>
    private let initializationOptions: JSONValue?
    private let workspaceSettings: JSONValue?

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var readerTask: Task<Void, Never>?
    private var parser = LSPFrameParser()
    private let stderrTail = StderrTail()
    private var stopping = false
    private var connected = false

    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var timers: [Int: Task<Void, Never>] = [:]

    private var versions: [String: Int] = [:]
    /// What the server last got for each open file.
    private var sentTexts: [String: String] = [:]
    /// Files that changed while the server was starting.
    private var waitingChanges: [FileChange] = []
    /// The server completes a chosen suggestion on request (`completionItem/resolve`).
    private var resolvesCompletions = false
    /// The suggestions of the last list, as the server sent them, for the ones it has to complete.
    private var offered: [Int: JSONValue] = [:]
    private var nextOffer = 0

    private var diagnosticsHandler: (@Sendable (String, [Diagnostic]) -> Void)?

    private var applyEditHandler: (@Sendable ([String: [(MokaCore.TextRange, String)]]) -> Void)?
    private var statusHandler: (@Sendable (LanguageServerStatus) -> Void)?

    /// Test hook: overrides all request timeouts (seconds).
    var timeoutOverride: TimeInterval?
    func setTimeoutOverride(_ t: TimeInterval?) { timeoutOverride = t }

    /// - Parameter workspaceSettings: object sent via `workspace/didChangeConfiguration` after `initialized`
    ///   and used to answer `workspace/configuration` (looked up by dotted section name). Additive parameter.
    public init(command: LanguageServerCommand, rootPath: String, languages: Set<Language>,
                initializationOptions: JSONValue? = nil, workspaceSettings: JSONValue? = nil) {
        self.command = command
        self.rootPath = rootPath
        self.languages = languages
        self.initializationOptions = initializationOptions
        self.workspaceSettings = workspaceSettings
    }

    public func setDiagnosticsHandler(_ h: @escaping @Sendable (String, [Diagnostic]) -> Void) { diagnosticsHandler = h }
    public func setStatusHandler(_ h: @escaping @Sendable (LanguageServerStatus) -> Void) { statusHandler = h }

    private func setStatus(_ s: LanguageServerStatus) {
        guard s != status else { return }
        status = s
        statusHandler?(s)
    }

    /// The command that installs a server, nil for one Moka does not know.
    public static func installCommand(for executable: String) -> String? {
        switch (executable as NSString).lastPathComponent {
        case "intelephense": return "npm i -g intelephense"
        case "phpactor": return "composer global require phpactor/phpactor"
        case "pyright-langserver": return "npm i -g pyright"
        case "pylsp": return "pip install python-lsp-server"
        // It drives `tsserver`, which TypeScript 7 no longer has.
        case "typescript-language-server": return "npm i -g typescript-language-server typescript@6"
        case "sourcekit-lsp": return "xcode-select --install"   // it comes with the Swift toolchain
        default: return nil
        }
    }

    public static func installHint(for executable: String) -> String {
        installCommand(for: executable) ?? "Install '\(executable)' and make sure it is on your PATH"
    }

    // MARK: Lifecycle

    public func start() async throws {
        switch status {
        case .starting, .running: return
        default: break
        }
        signal(SIGPIPE, SIG_IGN)
        setStatus(.starting)
        guard let exe = Shell.resolveServer(command.executable) else {
            let hint = Self.installHint(for: command.executable)
            setStatus(.notInstalled(hint: hint))
            throw LSPError.notInstalled(hint)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = command.arguments
        p.environment = Shell.environment
        if FileManager.default.fileExists(atPath: rootPath) { p.currentDirectoryURL = URL(fileURLWithPath: rootPath) }
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        let (stream, cont) = AsyncStream<Data>.makeStream()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; cont.finish() } else { cont.yield(d) }
        }
        let tail = stderrTail
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil } else { tail.append(d) }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { await self?.processExited(code: code) }
        }
        stopping = false
        parser = LSPFrameParser()
        do { try p.run() } catch {
            let msg = "Failed to launch \(exe): \(error.localizedDescription)"
            setStatus(.failed(msg))
            throw LSPError.failed(msg)
        }
        process = p
        stdinHandle = inPipe.fileHandleForWriting
        connected = true
        readerTask = Task { [weak self] in
            for await d in stream { await self?.receive(d) }
        }

        do {
            let answer = try await request("initialize", initializeParams(), timeout: timeoutOverride ?? 60)
            resolvesCompletions = answer["capabilities"]?["completionProvider"]?["resolveProvider"]?.boolValue ?? false
            notify("initialized", .object([:]))
            if let s = workspaceSettings { notify("workspace/didChangeConfiguration", ["settings": s]) }
            if status == .starting { setStatus(.running) }
            let waiting = waitingChanges
            waitingChanges = []
            didChangeWatchedFiles(waiting)
        } catch {
            let msg = failureMessage(prefix: "Initialization failed: \(error.localizedDescription)")
            stopping = true
            terminateProcess()
            failAll(LSPError.failed(msg))
            setStatus(.failed(msg))
            throw LSPError.failed(msg)
        }
    }

    private func failureMessage(prefix: String) -> String {
        let t = stderrTail.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? prefix : "\(prefix)\n\(t)"
    }

    public func shutdown() async {
        guard let p = process else { setStatus(.stopped); return }
        stopping = true
        if connected, p.isRunning, status == .running {
            _ = try? await request("shutdown", .null, timeout: 1)
            notify("exit", .null)
        }
        for _ in 0..<10 where p.isRunning { try? await Task.sleep(nanoseconds: 100_000_000) }
        terminateProcess()
        failAll(LSPError.notRunning)
        versions.removeAll(); sentTexts.removeAll()
        setStatus(.stopped)
    }

    private func terminateProcess() {
        connected = false
        if let p = process, p.isRunning { p.terminate() }
        try? stdinHandle?.close()
        stdinHandle = nil
        readerTask?.cancel()
        readerTask = nil
        process = nil
    }

    private func processExited(code: Int32) {
        guard !stopping, connected else { return }
        connected = false
        let msg = failureMessage(prefix: "Language server exited with code \(code)")
        failAll(LSPError.failed(msg))
        versions.removeAll(); sentTexts.removeAll()
        process = nil
        try? stdinHandle?.close()
        stdinHandle = nil
        setStatus(.failed(msg))
    }

    private func failAll(_ error: Error) {
        let all = pending
        pending.removeAll()
        for t in timers.values { t.cancel() }
        timers.removeAll()
        for (_, c) in all { c.resume(throwing: error) }
    }

    // MARK: Transport

    private func send(_ message: JSONValue) {
        guard connected, let h = stdinHandle, let body = try? message.jsonData() else { return }
        do { try h.write(contentsOf: LSPFrameParser.frame(body)) } catch {
            // Broken pipe: the termination handler reports the failure.
        }
    }

    private func notify(_ method: String, _ params: JSONValue) {
        send(["jsonrpc": "2.0", "method": .string(method), "params": params])
    }

    private func request(_ method: String, _ params: JSONValue, timeout: TimeInterval) async throws -> JSONValue {
        guard connected else { throw LSPError.notRunning }
        let id = nextID
        nextID += 1
        let t = timeoutOverride ?? timeout
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<JSONValue, Error>) in
            pending[id] = cont
            timers[id] = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(t * 1_000_000_000))
                if Task.isCancelled { return }
                await self?.expire(id: id, method: method)
            }
            send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": params])
        }
    }

    private func expire(id: Int, method: String) {
        guard let c = pending.removeValue(forKey: id) else { return }
        timers.removeValue(forKey: id)
        notify("$/cancelRequest", ["id": .number(Double(id))])
        c.resume(throwing: LSPError.timeout(method))
    }

    private func receive(_ data: Data) {
        for body in parser.feed(data) {
            guard let msg = try? JSONValue(jsonData: body) else { continue }
            handle(msg)
        }
    }

    private func handle(_ msg: JSONValue) {
        let method = msg["method"]?.stringValue
        let idValue = msg["id"]
        if let method {
            if let idValue, !idValue.isNull {
                send(["jsonrpc": "2.0", "id": idValue, "result": serverRequestResult(method, msg["params"])])
            } else {
                handleNotification(method, msg["params"])
            }
            return
        }
        guard let id = idValue?.intValue, let c = pending.removeValue(forKey: id) else { return }
        timers.removeValue(forKey: id)?.cancel()
        if let err = msg["error"], !err.isNull {
            c.resume(throwing: LSPError.server(code: err["code"]?.intValue ?? 0, message: err["message"]?.stringValue ?? "unknown error"))
        } else {
            c.resume(returning: msg["result"] ?? .null)
        }
    }

    private func handleNotification(_ method: String, _ params: JSONValue?) {
        if method == "textDocument/publishDiagnostics",
           let uri = params?["uri"]?.stringValue, let path = LSPMapping.path(forURI: uri) {
            diagnosticsHandler?(path, LSPMapping.diagnostics(params?["diagnostics"]))
        }
    }

    /// Replies to server->client requests. Unknown requests get `null`.
    private func serverRequestResult(_ method: String, _ params: JSONValue?) -> JSONValue {
        switch method {
        case "workspace/configuration":
            let items = params?["items"]?.arrayValue ?? []
            return .array(items.map { item in
                guard let section = item["section"]?.stringValue, let settings = workspaceSettings else { return .null }
                var cur: JSONValue? = settings
                for part in section.split(separator: ".") { cur = cur?[String(part)] }
                return cur ?? .null
            })
        case "workspace/workspaceFolders":
            return workspaceFolders
        case "workspace/applyEdit":
            let edits = LSPMapping.workspaceEdit(params?["edit"])
            if let h = applyEditHandler, !edits.isEmpty { h(edits); return ["applied": true] }
            return ["applied": false]
        default:
            return .null
        }
    }

    private var workspaceFolders: JSONValue {
        [["uri": .string(LSPMapping.uri(forPath: rootPath)), "name": .string((rootPath as NSString).lastPathComponent)]]
    }

    private func initializeParams() -> JSONValue {
        let rootURI = LSPMapping.uri(forPath: rootPath)
        let markup: JSONValue = ["markdown", "plaintext"]
        var p: [String: JSONValue] = [
            "processId": .number(Double(ProcessInfo.processInfo.processIdentifier)),
            "clientInfo": ["name": "Moka", "version": "1.0"],
            "rootUri": .string(rootURI),
            "rootPath": .string(rootPath),
            "workspaceFolders": workspaceFolders,
            "capabilities": [
                "workspace": [
                    "applyEdit": true,
                    "executeCommand": ["dynamicRegistration": false],
                    "workspaceEdit": ["documentChanges": true],
                    "workspaceFolders": true,
                    "configuration": true,
                    "symbol": ["dynamicRegistration": false],
                    "didChangeConfiguration": ["dynamicRegistration": false],
                    // Some servers only listen once they may ask for it; every one is told, whatever it asks.
                    "didChangeWatchedFiles": ["dynamicRegistration": true],
                    "workspaceEdit": ["documentChanges": true],
                ],
                "textDocument": [
                    "synchronization": ["dynamicRegistration": false, "didSave": true, "willSave": false, "willSaveWaitUntil": false],
                    "completion": [
                        "dynamicRegistration": false,
                        "completionItem": ["snippetSupport": false, "documentationFormat": ["plaintext"],
                                           "resolveSupport": ["properties": ["additionalTextEdits"]]],
                    ],
                    "signatureHelp": [
                        "dynamicRegistration": false,
                        "signatureInformation": ["documentationFormat": ["plaintext"], "activeParameterSupport": true,
                                                 "parameterInformation": ["labelOffsetSupport": true]],
                    ],
                    "hover": ["dynamicRegistration": false, "contentFormat": markup],
                    "definition": ["dynamicRegistration": false, "linkSupport": true],
                    "references": ["dynamicRegistration": false],
                    "implementation": ["dynamicRegistration": false, "linkSupport": true],
                    "documentSymbol": ["dynamicRegistration": false, "hierarchicalDocumentSymbolSupport": true],
                    "publishDiagnostics": ["relatedInformation": false],
                    "rename": ["dynamicRegistration": false, "prepareSupport": false],
                    "codeAction": [
                        "dynamicRegistration": false,
                        "isPreferredSupport": true,
                        "resolveSupport": ["properties": ["edit"]],
                        "dataSupport": true,
                        "codeActionLiteralSupport": ["codeActionKind": ["valueSet": ["", "quickfix", "refactor", "refactor.extract", "refactor.inline", "refactor.rewrite", "source", "source.organizeImports", "source.fixAll"]]],
                    ],
                ],
                "window": ["workDoneProgress": true],
            ],
        ]
        if let o = initializationOptions { p["initializationOptions"] = o }
        return .object(p)
    }

    // MARK: Documents

    private func textDocument(_ path: String) -> JSONValue { ["uri": .string(LSPMapping.uri(forPath: path))] }

    public func didOpen(path: String, language: Language, text: String) async {
        guard connected else { return }
        if versions[path] != nil { await didChange(path: path, text: text); return }
        versions[path] = 1
        sentTexts[path] = text
        notify("textDocument/didOpen", ["textDocument": [
            "uri": .string(LSPMapping.uri(forPath: path)), "languageId": .string(language.lspIdentifier(forPath: path)),
            "version": 1, "text": .string(text)]])
    }

    public func didChange(path: String, text: String) async {
        guard connected, let v = versions[path], sentTexts[path] != text else { return }   // completion and the typing pause both send it
        versions[path] = v + 1
        sentTexts[path] = text
        notify("textDocument/didChange", [
            "textDocument": ["uri": .string(LSPMapping.uri(forPath: path)), "version": .number(Double(v + 1))],
            "contentChanges": [["text": .string(text)]]])
    }

    public func didSave(path: String, text: String) async {
        guard connected, versions[path] != nil else { return }
        notify("textDocument/didSave", ["textDocument": textDocument(path), "text": .string(text)])
    }

    public func didClose(path: String) async {
        guard connected, versions.removeValue(forKey: path) != nil else { return }
        sentTexts[path] = nil
        notify("textDocument/didClose", ["textDocument": textDocument(path)])
    }

    /// Files written, moved or removed by an agent, git or another program: without this the server answers from what it
    /// read when it started.
    public func didChangeWatchedFiles(_ changes: [FileChange]) {
        guard !changes.isEmpty else { return }
        if status == .starting { waitingChanges += changes; return }
        notify("workspace/didChangeWatchedFiles", ["changes": .array(changes.map {
            ["uri": .string(LSPMapping.uri(forPath: $0.path)), "type": .number(Double($0.kind.rawValue))]
        })])
    }

    // MARK: Requests

    private func positionParams(_ path: String, _ pos: TextPosition) -> JSONValue {
        ["textDocument": textDocument(path), "position": LSPMapping.json(pos)]
    }

    public func completion(path: String, position: TextPosition) async throws -> [CompletionItem] {
        let answer = try await request("textDocument/completion", positionParams(path, position), timeout: 5)
        offered = [:]
        return (answer.arrayValue ?? answer["items"]?.arrayValue ?? []).compactMap { raw in
            guard var item = LSPMapping.completionItem(raw) else { return nil }
            if resolvesCompletions, item.additionalEdits.isEmpty, raw["data"] != nil {
                nextOffer += 1
                offered[nextOffer] = raw
                item.resolveID = nextOffer
            }
            return item
        }
    }

    /// The suggestion with what the server left out of the list (the import of a class). Returns it as it is when there
    /// is nothing to ask, or when a newer list has replaced its own.
    public func resolveCompletion(_ item: CompletionItem) async throws -> CompletionItem {
        guard let id = item.resolveID, let raw = offered[id] else { return item }
        var whole = item
        whole.additionalEdits = LSPMapping.textEdits(try await request("completionItem/resolve", raw, timeout: 5)["additionalTextEdits"])
        return whole
    }

    /// The parameters of the call at `position`, or nil outside one.
    public func signatureHelp(path: String, position: TextPosition) async throws -> SignatureHelp? {
        LSPMapping.signatureHelp(try await request("textDocument/signatureHelp", positionParams(path, position), timeout: 5))
    }

    public func definition(path: String, position: TextPosition) async throws -> [SourceLocation] {
        LSPMapping.locations(try await request("textDocument/definition", positionParams(path, position), timeout: 10))
    }

    public func references(path: String, position: TextPosition) async throws -> [SourceLocation] {
        var p = positionParams(path, position)
        if case .object(var o) = p { o["context"] = ["includeDeclaration": false]; p = .object(o) }
        return LSPMapping.locations(try await request("textDocument/references", p, timeout: 10))
    }

    public func implementation(path: String, position: TextPosition) async throws -> [SourceLocation] {
        LSPMapping.locations(try await request("textDocument/implementation", positionParams(path, position), timeout: 10))
    }

    public func hover(path: String, position: TextPosition) async throws -> String? {
        LSPMapping.hover(try await request("textDocument/hover", positionParams(path, position), timeout: 10))
    }

    public func documentSymbols(path: String) async throws -> [SymbolInfo] {
        LSPMapping.documentSymbols(try await request("textDocument/documentSymbol", ["textDocument": textDocument(path)], timeout: 10), path: path)
    }

    public func workspaceSymbols(query: String) async throws -> [SymbolInfo] {
        LSPMapping.workspaceSymbols(try await request("workspace/symbol", ["query": .string(query)], timeout: 10))
    }

    // MARK: Code actions (quick-fixes, refactorings, imports)

    /// Called when the server asks the client to apply an edit (e.g. after executeCommand).
    public func setApplyEditHandler(_ h: @escaping @Sendable ([String: [(MokaCore.TextRange, String)]]) -> Void) {
        applyEditHandler = h
    }

    /// Code actions available for a range. `diagnostics` are the editor's diagnostics overlapping the range.
    public func codeActions(path: String, range: MokaCore.TextRange, diagnostics: [Diagnostic]) async throws -> [CodeAction] {
        func pos(_ p: TextPosition) -> JSONValue { ["line": .number(Double(p.line)), "character": .number(Double(p.character))] }
        func rng(_ r: MokaCore.TextRange) -> JSONValue { ["start": pos(r.start), "end": pos(r.end)] }
        let diags: [JSONValue] = diagnostics.map { d in
            var o: [String: JSONValue] = ["range": rng(d.range), "message": .string(d.message), "severity": .number(Double(d.severity.rawValue))]
            if let s = d.source { o["source"] = .string(s) }
            return .object(o)
        }
        let params: JSONValue = ["textDocument": textDocument(path), "range": rng(range), "context": ["diagnostics": .array(diags)]]
        let result = try await request("textDocument/codeAction", params, timeout: 10)
        return (result.arrayValue ?? []).compactMap(CodeAction.init(json:))
    }

    /// Fills in `edit` for actions returned without one (servers that support codeAction/resolve).
    public func resolve(_ action: CodeAction) async throws -> CodeAction {
        guard action.edit.isEmpty, action.command == nil, let raw = action.raw else { return action }
        let r = try await request("codeAction/resolve", raw, timeout: 10)
        return CodeAction(json: r) ?? action
    }

    /// Runs a server command; resulting edits arrive through the applyEdit handler.
    public func executeCommand(_ command: String, arguments: JSONValue?) async throws {
        var p: [String: JSONValue] = ["command": .string(command)]
        if let arguments { p["arguments"] = arguments }
        _ = try await request("workspace/executeCommand", .object(p), timeout: 20)
    }

    /// Returns text edits keyed by absolute file path (from `changes` or `documentChanges`).
    public func rename(path: String, position: TextPosition, newName: String) async throws -> [String: [(MokaCore.TextRange, String)]] {
        var p = positionParams(path, position)
        if case .object(var o) = p { o["newName"] = .string(newName); p = .object(o) }
        return LSPMapping.workspaceEdit(try await request("textDocument/rename", p, timeout: 10))
    }
}

// Test-support helpers.
extension LSPClient {
    /// Sends an arbitrary request (10s timeout) and returns the raw result. Object results are returned as a dictionary.
    func rawRequestForTests(_ method: String) async throws -> JSONValue {
        try await request(method, .null, timeout: 10)
    }
    func rawNotifyForTests(_ method: String) { notify(method, .null) }
}
