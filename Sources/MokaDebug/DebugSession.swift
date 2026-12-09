import Foundation
import Network

/// Thin wrapper over an NWConnection delivering framed DBGp packets on the main queue.
@MainActor
final class DBGpConnection {
    let nw: NWConnection
    private var parser = PacketParser()
    var onPacket: ((String) -> Void)?
    var onClose: (() -> Void)?
    private(set) var closed = false

    init(_ nw: NWConnection) { self.nw = nw }

    func start() {
        nw.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled:
                MainActor.assumeIsolated { self?.finish() }
            default: break
            }
        }
        nw.start(queue: .main)
        receive()
    }

    private func receive() {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                if let d = data, !d.isEmpty {
                    for p in self.parser.feed(d) where !self.closed { self.onPacket?(p) }
                }
                if complete || error != nil { self.finish() } else { self.receive() }
            }
        }
    }

    func send(_ d: Data) { nw.send(content: d, completion: .contentProcessed { _ in }) }

    func sendThenClose(_ d: Data) {
        nw.send(content: d, completion: .contentProcessed { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        })
    }

    func close() { nw.cancel(); finish() }

    private func finish() {
        guard !closed else { return }
        closed = true
        onClose?()
    }
}

@MainActor
public final class DebugSession {
    public let port: Int
    public let ideKey: String?
    public var mappings: [PathMapping]
    public private(set) var state: DebugState = .idle
    public var onStateChange: ((DebugState) -> Void)?
    public var onOutput: ((String) -> Void)?
    /// Called when Xdebug resolves a breakpoint to a different line (zero-based).
    public var onBreakpointResolved: ((UUID, Int) -> Void)?
    public var breakOnFirstLine: Bool = false
    public var isListening: Bool { listener != nil }

    private var listener: NWListener?
    private var active: DBGpConnection?
    private var queued: [DBGpConnection] = []
    private var initialized = false
    private var txid = 0

    private final class Pending {
        var continuation: CheckedContinuation<DBGpNode, Error>?
        var handler: ((DBGpNode) -> Void)?
    }
    private var pending: [Int: Pending] = [:]

    private final class Synced {
        var bp: Breakpoint
        var remoteID: String?
        var removed = false
        init(_ bp: Breakpoint) { self.bp = bp }
    }
    private var desired: [Breakpoint] = []
    private var synced: [UUID: Synced] = [:]

    private var locked = false
    private var lockWaiters: [CheckedContinuation<Void, Never>] = []

    public init(port: Int = 9003, mappings: [PathMapping] = [], ideKey: String? = nil) {
        self.port = port; self.mappings = mappings; self.ideKey = ideKey
    }

    private var mapper: PathMapper { PathMapper(mappings: mappings) }

    // MARK: Listening

    public func startListening() throws {
        guard listener == nil else { return }
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            throw DebugError.invalidResponse("bad port \(port)")
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: p)
        l.newConnectionHandler = { [weak self] nw in
            MainActor.assumeIsolated { self?.accept(nw) }
        }
        l.stateUpdateHandler = { [weak self, weak l] st in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { return }
                if case .failed(let e) = st {
                    self.listener = nil
                    self.setState(.failed("Cannot listen on port \(self.port): \(e)"))
                }
            }
        }
        listener = l
        l.start(queue: .main)
        if active == nil { setState(.listening) }
    }

    public func stopListening() {
        listener?.cancel()
        listener = nil
        for q in queued { q.close() }
        queued.removeAll()
        if let a = active { a.close() }
        setState(.idle)
    }

    private func accept(_ nw: NWConnection) {
        let c = DBGpConnection(nw)
        if active == nil { activate(c) } else { queued.append(c) }
    }

    private func activate(_ c: DBGpConnection) {
        active = c
        initialized = false
        synced = [:]
        pending = [:]
        c.onPacket = { [weak self, weak c] xml in
            guard let self, let c, self.active === c else { return }
            self.handle(xml)
        }
        c.onClose = { [weak self, weak c] in
            guard let self, let c else { return }
            self.connectionClosed(c)
        }
        c.start()
    }

    private func connectionClosed(_ c: DBGpConnection) {
        guard active === c else { queued.removeAll { $0 === c }; return }
        active = nil
        initialized = false
        for (_, p) in pending { p.continuation?.resume(throwing: DebugError.notConnected) }
        pending = [:]
        synced = [:]
        if case .failed = state {} else if listener != nil || state != .idle { setState(.stopped) }
        if listener != nil, !queued.isEmpty { activate(queued.removeFirst()) }
    }

    private func setState(_ s: DebugState) {
        guard s != state else { return }
        state = s
        onStateChange?(s)
    }

    // MARK: Packet handling

    private func handle(_ xml: String) {
        guard let node = try? DBGpXMLParser.parse(xml) else { return }
        switch node.name {
        case "init": handleInit(node)
        case "response":
            guard let tx = Int(node.attr("transaction_id") ?? ""), let p = pending.removeValue(forKey: tx) else { return }
            if let c = p.continuation { p.continuation = nil; c.resume(returning: node) }
            p.handler?(node)
        case "stream":
            onOutput?(node.decodedText)
        case "notify":
            if node.attr("name") == "breakpoint_resolved", let b = node.child("breakpoint") {
                handleResolved(b)
            } else if node.attr("name") != "breakpoint_resolved" {
                let t = node.decodedText
                let body = t.isEmpty ? (node.child("message")?.text ?? "") : t
                if !body.isEmpty { onOutput?(body) }
            }
        default: break
        }
    }

    private func handleResolved(_ b: DBGpNode) {
        guard let rid = b.attr("id"), let ln = Int(b.attr("lineno") ?? "") else { return }
        if let s = synced.values.first(where: { $0.remoteID == rid }) {
            let line = ln - 1
            if line != s.bp.line { onBreakpointResolved?(s.bp.id, line) }
        }
    }

    private func handleInit(_ node: DBGpNode) {
        initialized = true
        setState(.connected)
        let features: [(String, String)] = [("max_depth", "1"), ("max_children", "100"), ("max_data", "4096"),
                                            ("resolved_breakpoints", "1"), ("notify_ok", "1"),
                                            ("extended_properties", "1"), ("breakpoint_details", "1")]
        for (n, v) in features { post("feature_set", ["-n", n, "-v", v]) }
        post("stdout", ["-c", "1"])
        post("stderr", ["-c", "1"])
        syncBreakpoints()
        sendContinuation(breakOnFirstLine ? "step_into" : "run")
    }

    // MARK: Sending

    private func nextTx() -> Int { txid += 1; return txid }

    private func post(_ cmd: String, _ args: [String] = [], data: String? = nil, handler: ((DBGpNode) -> Void)? = nil) {
        guard let c = active, initialized else { return }
        let tx = nextTx()
        if let handler { let p = Pending(); p.handler = handler; pending[tx] = p }
        c.send(DBGpCommand.encode(cmd, txid: tx, args: args, data: data))
    }

    private func sendContinuation(_ cmd: String) {
        setState(.running)
        post(cmd) { [weak self] node in self?.handleStatus(node) }
    }

    private func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { lockWaiters.append($0) }
    }
    private func release() {
        if lockWaiters.isEmpty { locked = false } else { lockWaiters.removeFirst().resume() }
    }

    private func request(_ cmd: String, _ args: [String] = [], data: String? = nil) async throws -> DBGpNode {
        await acquire()
        defer { release() }
        guard let c = active, initialized else { throw DebugError.notConnected }
        let tx = nextTx()
        let node: DBGpNode = try await withCheckedThrowingContinuation { cont in
            let p = Pending(); p.continuation = cont
            pending[tx] = p
            c.send(DBGpCommand.encode(cmd, txid: tx, args: args, data: data))
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if let self, let p = self.pending.removeValue(forKey: tx), let c = p.continuation {
                    p.continuation = nil
                    c.resume(throwing: DebugError.timeout)
                }
            }
        }
        if let e = DBGpDecoder.errorIfAny(node) { throw e }
        return node
    }

    private func requirePaused() throws {
        guard case .paused = state else { throw DebugError.notPaused }
    }

    // MARK: Status handling

    private func handleStatus(_ node: DBGpNode) {
        let status = node.attr("status") ?? ""
        switch status {
        case "break":
            let msg = node.child("message")
            let fallback: (String, Int)? = msg.flatMap { m in
                guard let f = m.attr("filename"), let l = Int(m.attr("lineno") ?? "") else { return nil }
                return (mapper.toLocal(PathMapper.path(fromURI: f)), l - 1)
            }
            Task { @MainActor in
                var loc = fallback
                if let n = try? await self.request("stack_get", ["-d", "0"]),
                   let f = DBGpDecoder.frames(from: n, mapper: self.mapper).first {
                    loc = (f.path, f.line)
                }
                guard self.active != nil else { return }
                let (p, l) = loc ?? ("", 0)
                self.setState(.paused(path: p, line: l))
            }
        case "stopping":
            post("stop")
            setState(.stopped)
        case "stopped":
            setState(.stopped)
            active?.close()
        default:
            if let e = DBGpDecoder.errorIfAny(node) { setState(.failed(e.localizedDescription)) }
        }
    }

    // MARK: Control

    private var isPaused: Bool { if case .paused = state { return true }; return false }
    public func resume() { if isPaused { sendContinuation("run") } }
    public func stepOver() { if isPaused { sendContinuation("step_over") } }
    public func stepInto() { if isPaused { sendContinuation("step_into") } }
    public func stepOut() { if isPaused { sendContinuation("step_out") } }

    /// Detach if paused (the script continues undebugged); otherwise drop the connection.
    public func stop() {
        guard let c = active else { return }
        if isPaused, initialized {
            let tx = nextTx()
            c.sendThenClose(DBGpCommand.encode("detach", txid: tx))
        } else {
            c.close()
        }
    }

    // MARK: Breakpoints

    public func setBreakpoints(_ bps: [Breakpoint]) {
        desired = bps
        syncBreakpoints()
    }

    private func syncBreakpoints() {
        guard active != nil, initialized else { return }
        let ids = Set(desired.map(\.id))
        for (id, s) in synced where !ids.contains(id) { remove(s); synced[id] = nil }
        for bp in desired {
            if let s = synced[bp.id] {
                if s.bp.path == bp.path && s.bp.line == bp.line && s.bp.condition == bp.condition {
                    if s.bp.enabled != bp.enabled { s.bp = bp; updateState(s) }
                } else {
                    remove(s); synced[bp.id] = nil
                    add(bp)
                }
            } else { add(bp) }
        }
    }

    private func add(_ bp: Breakpoint) {
        let s = Synced(bp); synced[bp.id] = s
        var args = ["-t", bp.condition?.isEmpty == false ? "conditional" : "line",
                    "-f", PathMapper.uri(forPath: mapper.toServer(bp.path)), "-n", String(bp.line + 1)]
        if !bp.enabled { args += ["-s", "disabled"] }
        let sentEnabled = bp.enabled
        post("breakpoint_set", args, data: bp.condition?.isEmpty == false ? bp.condition : nil) { [weak self] node in
            guard let self else { return }
            s.remoteID = node.attr("id")
            if s.removed { self.remove(s) }
            else if s.bp.enabled != sentEnabled { self.updateState(s) }
        }
    }

    private func remove(_ s: Synced) {
        guard let rid = s.remoteID else { s.removed = true; return }
        post("breakpoint_remove", ["-d", rid])
    }

    private func updateState(_ s: Synced) {
        guard let rid = s.remoteID else { return }
        post("breakpoint_update", ["-d", rid, "-s", s.bp.enabled ? "enabled" : "disabled"])
    }

    // MARK: Inspection

    public func stack() async throws -> [StackFrame] {
        try requirePaused()
        let n = try await request("stack_get")
        return DBGpDecoder.frames(from: n, mapper: mapper)
    }

    public func variables(frame: Int, context: Int) async throws -> [DebugVariable] {
        try requirePaused()
        let n = try await request("context_get", ["-d", String(frame), "-c", String(context)])
        return n.children(named: "property").map { DBGpDecoder.property($0, context: context) }
    }

    public func children(of v: DebugVariable, frame: Int) async throws -> [DebugVariable] {
        try requirePaused()
        var result: [DebugVariable] = []
        var page = 0
        while page < 50 {
            let n = try await request("property_get", ["-n", DBGpCommand.quote(v.fullName), "-d", String(frame),
                                                       "-c", String(v.context), "-p", String(page)])
            guard let prop = n.child("property") else { break }
            let kids = prop.children(named: "property").map { DBGpDecoder.property($0, context: v.context) }
            result += kids
            if kids.isEmpty || result.count >= v.numChildren { break }
            page += 1
        }
        return result
    }

    public func evaluate(_ expression: String, frame: Int) async throws -> DebugVariable {
        try requirePaused()
        let n = try await request("eval", ["-d", String(frame)], data: expression)
        guard let prop = n.child("property") else { throw DebugError.invalidResponse("eval returned no value") }
        var v = DBGpDecoder.property(prop, context: 0)
        if v.name.isEmpty { v.name = expression }
        if v.fullName.isEmpty { v.fullName = expression }
        v.id = v.fullName
        return v
    }

    public func setValue(_ v: DebugVariable, to newValue: String, frame: Int) async throws {
        try requirePaused()
        var text = newValue
        if v.type == "string", text.count >= 2, text.hasPrefix("\""), text.hasSuffix("\"") {
            text = String(text.dropFirst().dropLast())
        }
        let type = ["string", "int", "float", "bool"].contains(v.type) ? v.type : "string"
        _ = try await request("property_set", ["-n", DBGpCommand.quote(v.fullName), "-d", String(frame),
                                               "-c", String(v.context), "-t", type], data: text)
    }
}
