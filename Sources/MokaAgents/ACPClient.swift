import Foundation
import MokaCore

/// Runs `op` but gives up after `seconds`; on timeout `onTimeout` runs and the error is thrown
/// (the abandoned operation is not awaited, so a hung call cannot block the caller).
func raceTimeout<T>(_ seconds: Double, onTimeout: @escaping () -> Error,
                    _ op: @escaping () async throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
        let lock = NSLock()
        var done = false
        func finish(_ r: Result<T, Error>) {
            lock.lock(); let first = !done; done = true; lock.unlock()
            guard first else { return }
            cont.resume(with: r)
        }
        Task { do { finish(.success(try await op())) } catch { finish(.failure(error)) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(.failure(onTimeout())) }
    }
}

/// Agent Client Protocol client over a spawned agent process.
public final class ACPClient: @unchecked Sendable {
    public var onUpdate: ((SessionUpdate) -> Void)?
    /// The raw `update` object of each `session/update` (delivered right after `onUpdate`, on the main thread).
    public var onRawUpdate: (([String: Any]) -> Void)?
    /// The raw params of each permission request (called on the main actor just before `onPermission`).
    public var onRawPermission: (([String: Any]) -> Void)?
    public var onPermission: ((PermissionRequest) async -> String?)?
    public var onConfigOptionsChanged: (@MainActor ([AgentConfigOption]) -> Void)?
    public var onExit: ((String) -> Void)?
    public var readFile: ((String) -> String?)?
    public var writeFile: ((String, String) -> Void)?
    /// How long the agent gets to answer `initialize` before `start()` gives up.
    public var initializeTimeout: TimeInterval = 15
    public private(set) var supportsLoad = false
    public private(set) var modes: [(id: String, name: String)] = []
    /// Review mode: no file writes are advertised or served, and permission requests are answered automatically —
    /// read-like tools are allowed, everything else is rejected. Set before `start()`.
    public var readOnly = false
    /// Shows the agent's questions. Set before `start()`: agents only offer theirs to a client that says it takes forms
    /// (the Claude adapter turns its question tool off otherwise, the Codex one answers for the user). The task is
    /// cancelled when the agent withdraws the question.
    public var onQuestion: (@MainActor (QuestionForm, [String: Any]) async -> QuestionReply)?
    public private(set) var configOptions: [AgentConfigOption] = []
    /// The names of the slash commands the agent offers.
    public private(set) var commands: [String] = []
    /// The tokens a prompt used, when the agent reports them with its result (on the main thread, before `prompt` returns).
    public var onTurnUsage: ((TokenUsage) -> Void)?
    /// The model the agent reports for the session (`models.currentModelId`), when it reports one.
    public private(set) var currentModel: String?
    /// The current mode id when the agent reports it.
    public private(set) var currentMode: String?

    private let profile: AgentProfile
    private let cwd: String
    private let lock = NSLock()
    private var connection: JSONRPCConnection?
    private var sessionId: String?
    private var stopped = false

    public init(profile: AgentProfile, cwd: String) {
        self.profile = profile
        self.cwd = cwd
    }

    // MARK: Lifecycle

    public func start() async throws {
        let conn = try JSONRPCConnection(executable: profile.command, args: profile.args, cwd: cwd, env: profile.env)
        setConnection(conn)
        conn.onNotification = { [weak self] method, params in self?.handleNotification(method, params) }
        conn.onRequest = { [weak self] method, params in
            await self?.handleRequest(method, params) ?? .failure(JSONRPCError(code: -32601, message: "Method not found"))
        }
        conn.onExit = { [weak self] code, stderr in
            guard let self else { return }
            self.lock.lock(); let was = self.stopped; self.lock.unlock()
            if was { return }
            let tail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = "Agent exited (code \(code))" + (tail.isEmpty ? "" : ": \(tail)")
            DispatchQueue.main.async { self.onExit?(msg) }
        }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        var capabilities: [String: Any] = ["fs": ["readTextFile": true, "writeTextFile": !readOnly], "terminal": false]
        if onQuestion != nil { capabilities["elicitation"] = ["form": [String: Any]()] }
        let params: [String: Any] = [
            "protocolVersion": 1,
            "clientCapabilities": capabilities,
            "clientInfo": ["name": "Moka", "version": version],
        ]
        do {
            let limit = initializeTimeout
            let shown = limit == limit.rounded() ? String(Int(limit)) : String(limit)
            let r = try await raceTimeout(limit, onTimeout: { [weak conn] in
                let tail = conn?.stderrText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return JSONRPCError(code: -32001, message: "Agent did not respond to initialize within \(shown) s"
                                    + (tail.isEmpty ? "" : ": \(tail)"))
            }) { try await conn.request("initialize", params) }
            let caps = (r as? [String: Any])?["agentCapabilities"] as? [String: Any]
            supportsLoad = caps?["loadSession"] as? Bool ?? false
        } catch {
            stop()
            throw error
        }
    }

    /// `mcpServers`: MCP servers the agent should connect to for this session (ACP stdio entries: name, command, args, env).
    public func newSession(mcpServers: [[String: Any]] = []) async throws -> String {
        let r = try await conn().request("session/new", ["cwd": cwd, "mcpServers": mcpServers]) as? [String: Any]
        guard let id = r?["sessionId"] as? String else { throw JSONRPCError(code: -32603, message: "session/new returned no sessionId") }
        setSession(id)
        await readSessionState(r)
        return id
    }

    @MainActor private func readSessionState(_ r: [String: Any]?) {
        let modeInfo = r?["modes"] as? [String: Any]
        let available = modeInfo?["availableModes"] as? [[String: Any]] ?? []
        let parsed: [(id: String, name: String)] = available.compactMap { m in
            guard let i = m["id"] as? String else { return nil }
            return (i, m["name"] as? String ?? i)
        }
        configOptions = AgentConfigOption.parse(r?["configOptions"] as? [[String: Any]] ?? [])
        if !parsed.isEmpty { modes = parsed }
        if let cur = modeInfo?["currentModeId"] as? String { currentMode = cur }
        let modelInfo = r?["models"] as? [String: Any]
        if let cur = modelInfo?["currentModelId"] as? String {
            let list = modelInfo?["availableModels"] as? [[String: Any]] ?? []
            let name = list.first { $0["modelId"] as? String == cur }?["name"] as? String
            currentModel = name ?? cur
        }
        onConfigOptionsChanged?(configOptions)
    }

    public func loadSession(_ id: String, mcpServers: [[String: Any]] = []) async throws {
        setSession(id)
        let c = try conn()
        let r = try await c.request("session/load", ["sessionId": id, "cwd": cwd, "mcpServers": mcpServers]) as? [String: Any]
        await readSessionState(r)
        await MainActor.run {}  // flush replayed updates queued on the main thread
    }

    public func prompt(_ blocks: [ContentBlock]) async throws -> StopReason {
        let c = try conn()
        let r = try await c.request("session/prompt", ["sessionId": currentSession(), "prompt": blocks.map(\.json)]) as? [String: Any]
        // Updates are hopped to main in order: this makes sure they landed first.
        let usage = TokenUsage(turn: r?["usage"] as? [String: Any])
        await MainActor.run { if let usage { onTurnUsage?(usage) } }
        return (r?["stopReason"] as? String).flatMap(StopReason.init(rawValue:)) ?? .end_turn
    }

    public func cancel() {
        lock.lock(); let c = connection; lock.unlock()
        c?.notify("session/cancel", ["sessionId": currentSession()])
    }

    public func setMode(_ id: String) async throws {
        _ = try await conn().request("session/set_mode", ["sessionId": currentSession(), "modeId": id])
    }

    @MainActor public func setConfigOption(id: String, value: String) async throws {
        _ = try await conn().request("session/set_config_option", [
            "sessionId": currentSession(), "configId": id, "value": value,
        ])
        guard let index = configOptions.firstIndex(where: { $0.id == id }) else { return }
        configOptions[index].currentValue = value
        onConfigOptionsChanged?(configOptions)
    }

    public func stop() {
        lock.lock(); stopped = true; let c = connection; lock.unlock()
        c?.terminate()
    }

    // MARK: Internals

    /// MCP servers whose tool calls a read-only session approves: Moka's own review tools. Agents such as Codex ask
    /// to approve every MCP call; calls to other servers, and every other kind of call, keep the read-only policy.
    public var approvedMCPServers: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return approved }
        set { lock.lock(); approved = newValue; lock.unlock() }
    }
    private var approved: Set<String> = []
    /// The MCP server each announced tool call targets, by call id (an approval request names only the id).
    private var mcpCallServers: [String: String] = [:]

    /// Remembers the server of an MCP tool call the agent announces (`rawInput.server`, as Codex reports it).
    private func noteMCPServer(_ update: [String: Any]) {
        guard let kind = update["sessionUpdate"] as? String, kind == "tool_call" || kind == "tool_call_update",
              let id = update["toolCallId"] as? String,
              let server = (update["rawInput"] as? [String: Any])?["server"] as? String else { return }
        lock.lock(); mcpCallServers[id] = server; lock.unlock()
    }

    private func mcpServer(of callID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return mcpCallServers[callID]
    }

    private func setConnection(_ c: JSONRPCConnection) { lock.lock(); connection = c; lock.unlock() }
    private func setSession(_ id: String) { lock.lock(); sessionId = id; lock.unlock() }

    private func conn() throws -> JSONRPCConnection {
        lock.lock(); defer { lock.unlock() }
        guard let connection else { throw JSONRPCError(code: -32000, message: "agent not started") }
        return connection
    }

    private func currentSession() -> String {
        lock.lock(); defer { lock.unlock() }
        return sessionId ?? ""
    }

    private func handleNotification(_ method: String, _ params: [String: Any]) {
        guard method == "session/update", let u = params["update"] as? [String: Any] else { return }
        noteMCPServer(u)
        let update = SessionUpdate.parse(u)
        DispatchQueue.main.async { [weak self] in
            if case .configOptions(let options) = update {
                self?.configOptions = options
                self?.onConfigOptionsChanged?(options)
            }
            if u["sessionUpdate"] as? String == "available_commands_update" {
                self?.commands = (u["availableCommands"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            }
            self?.onUpdate?(update)
            self?.onRawUpdate?(u)
        }
    }

    private func handleRequest(_ method: String, _ params: [String: Any]) async -> Result<Any, JSONRPCError> {
        switch method {
        case "session/request_permission":
            let req = PermissionRequest.parse(params)
            if readOnly {
                let approved = mcpServer(of: req.toolCall.id).map { approvedMCPServers.contains($0) } ?? false
                return Self.autoAnswer(req, approvedMCPCall: approved)
            }
            let handler = onPermission
            let rawHook = onRawPermission
            let choice: String? = await MainActor.run { () -> Task<String?, Never> in
                Task { @MainActor in
                    rawHook?(params)
                    return await handler?(req)
                }
            }.value
            if let choice { return .success(["outcome": ["outcome": "selected", "optionId": choice]]) }
            return .success(["outcome": ["outcome": "cancelled"]])
        case "elicitation/create":
            guard let onQuestion, let form = QuestionForm(params: params) else { return .failure(Self.invalid("unsupported form")) }
            guard let reply = await onQuestion(form, params).json else { return .failure(JSONRPCError(code: -32800, message: "question closed")) }
            return .success(reply)
        case "fs/read_text_file":
            guard let path = params["path"] as? String else { return .failure(Self.invalid("missing path")) }
            guard let real = resolveInsideWorktree(path) else { return .failure(Self.outside) }
            let hook = readFile
            let override: String? = await MainActor.run { hook?(real) ?? hook?(path) }
            var content: String
            if let override { content = override }
            else if let s = try? String(contentsOfFile: real, encoding: .utf8) { content = s }
            else { return .failure(JSONRPCError(code: -32602, message: "cannot read file")) }
            let line = (params["line"] as? NSNumber)?.intValue
            let limit = (params["limit"] as? NSNumber)?.intValue
            if line != nil || limit != nil {
                let lines = content.components(separatedBy: "\n")
                let start = max((line ?? 1) - 1, 0)
                let slice = lines.dropFirst(start).prefix(limit ?? Int.max)
                content = slice.joined(separator: "\n")
            }
            return .success(["content": content])
        case "fs/write_text_file":
            if readOnly { return .failure(JSONRPCError(code: -32602, message: "read-only review session")) }
            guard let path = params["path"] as? String, let content = params["content"] as? String else {
                return .failure(Self.invalid("missing path or content"))
            }
            guard let real = resolveInsideWorktree(path) else { return .failure(Self.outside) }
            do {
                try FileManager.default.createDirectory(atPath: (real as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true)
                try content.write(toFile: real, atomically: true, encoding: .utf8)
            } catch {
                return .failure(JSONRPCError(code: -32603, message: "write failed: \(error.localizedDescription)"))
            }
            let hook = writeFile
            await MainActor.run { hook?(real, content) }
            return .success([String: Any]())
        default:
            return .failure(JSONRPCError(code: -32601, message: "Method not found: \(method)"))
        }
    }

    /// Read-only policy for review runs: allow reading, searching and thinking, reject everything else. Network fetches
    /// are rejected too: the reviewed diff is untrusted input, and an injected instruction must not be able to send the
    /// repository to an outside host.
    /// A read-only session's answer: reads, searches and thinking are allowed, and so is a call to an approved MCP
    /// server (`approvedMCPCall`); anything else is refused.
    static func autoAnswer(_ request: PermissionRequest, approvedMCPCall: Bool = false) -> Result<Any, JSONRPCError> {
        let allowed: Set<ToolKind> = [.read, .search, .think]
        let allow = approvedMCPCall || allowed.contains(request.toolCall.kind)
        let option = PermissionOption.preferred(in: request.options, allow: allow)
        if let option { return .success(["outcome": ["outcome": "selected", "optionId": option]]) }
        return .success(["outcome": ["outcome": "cancelled"]])
    }

    private static let outside = JSONRPCError(code: -32602, message: "path outside session worktree")
    private static func invalid(_ m: String) -> JSONRPCError { JSONRPCError(code: -32602, message: m) }

    /// Canonical path of `path` if it lies inside the canonical worktree, else nil. Symlinks are resolved on the
    /// deepest existing ancestor, so not-yet-existing files are judged by their parent directory.
    func resolveInsideWorktree(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        let root = Self.canonical(cwd)
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: url.path) && url.path != "/" {
            rest.insert(url.lastPathComponent, at: 0)
            url.deleteLastPathComponent()
        }
        var resolved = Self.canonical(url.path)
        for c in rest { resolved = (resolved as NSString).appendingPathComponent(c) }
        return (resolved == root || resolved.hasPrefix(root + "/")) ? resolved : nil
    }

    private static func canonical(_ p: String) -> String {
        var buf = [Int8](repeating: 0, count: Int(PATH_MAX))
        if realpath(p, &buf) != nil { return String(cString: buf) }
        return URL(fileURLWithPath: p).resolvingSymlinksInPath().path
    }
}
