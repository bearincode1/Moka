import Foundation
import MokaCore

public struct JSONRPCError: Error, LocalizedError, @unchecked Sendable {
    public var code: Int
    public var message: String
    /// What the other side attached to the error (plain JSON values, never changed): agents put the real reason here.
    public var data: Any?
    public init(code: Int, message: String, data: Any? = nil) { self.code = code; self.message = message; self.data = data }
    public var errorDescription: String? { message }
}

/// JSON-RPC 2.0 over a child process's stdin/stdout, newline-delimited (the ACP transport).
public final class JSONRPCConnection: @unchecked Sendable {
    public var onNotification: ((String, [String: Any]) -> Void)?
    public var onRequest: ((String, [String: Any]) async -> Result<Any, JSONRPCError>)?
    public var onExit: ((Int32, String) -> Void)?

    private let pid: pid_t
    private let stdinHandle: FileHandle
    private let lock = NSLock()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    /// The peer's requests being handled, by id, so `$/cancel_request` can cancel one.
    private var serving: [String: Task<Void, Never>] = [:]
    private var exited = false
    private var exitStatus: Int32 = 0
    private let reaped = DispatchGroup()
    private var stderrTail = Data()
    private let writeQueue = DispatchQueue(label: "moka.jsonrpc.write")

    public init(executable: String, args: [String], cwd: String, env: [String: String]) throws {
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        stdinHandle = inPipe.fileHandleForWriting
        // A write to a dead agent must produce EPIPE, not kill the IDE with SIGPIPE.
        _ = fcntl(stdinHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        let exe = Shell.which(executable) ?? executable
        let environment = Shell.environment.merging(env) { _, new in new }

        // posix_spawn so the agent leads its own process group: terminate() can then signal the whole tree,
        // including grandchildren orphaned by an exited npx/sh wrapper.
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_adddup2(&fa, inPipe.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&fa, outPipe.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&fa, errPipe.fileHandleForWriting.fileDescriptor, 2)
        posix_spawn_file_actions_addchdir_np(&fa, cwd)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setpgroup(&attr, 0)
        // CLOEXEC_DEFAULT: the child inherits only fds 0-2, none of the IDE's other descriptors.
        // Reset inherited signal dispositions (e.g. SIGPIPE ignored process-wide) and mask, as NSTask does.
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals)
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv = ([exe] + args).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, exe, &fa, &attr, argv, envp)
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        guard rc == 0 else {
            try? stdinHandle.close()
            throw JSONRPCError(code: -32000, message: "cannot launch \(exe): \(String(cString: strerror(rc)))")
        }
        pid = child

        // Reap the direct child; stdout EOF may never come if a grandchild keeps the pipe open.
        reaped.enter()
        Thread.detachNewThread { [weak self, child] in
            var status: Int32 = 0
            while waitpid(child, &status, 0) < 0 && errno == EINTR {}
            let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : status & 0x7f
            self?.lock.lock(); self?.exitStatus = code; self?.lock.unlock()
            self?.reaped.leave()
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self?.finish() }
        }

        let group = DispatchGroup()
        let errHandle = errPipe.fileHandleForReading
        group.enter()
        Thread.detachNewThread { [weak self] in
            defer { group.leave() }
            while true {
                let d = errHandle.availableData
                if d.isEmpty { break }
                self?.appendStderr(d)
            }
        }
        let outHandle = outPipe.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var buffer = Data()
            while true {
                let d = outHandle.availableData
                if d.isEmpty { break }
                buffer.append(d)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    self?.handleLine(line)
                }
            }
            group.wait()
            self?.finish()
        }
    }

    /// Set once a probe saw the group empty (ESRCH). POSIX never reuses a pgid while the group has a member,
    /// so signalling `-pgid` is safe until the group has been observed empty; after that the id may be reused.
    private(set) var groupGone = false
    /// Test hook: number of signals actually sent to the group.
    private(set) var groupSignalCount = 0

    /// Signals the process group unless it was already observed empty. Returns true if a signal was sent.
    @discardableResult
    func signalGroup(_ sig: Int32) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if groupGone { return false }
        if kill(-pid, 0) != 0 && errno == ESRCH { groupGone = true; return false }
        groupSignalCount += 1
        kill(-pid, sig)
        return true
    }

    /// Test hook: probes the group, latching `groupGone` on ESRCH. Returns true while the group still exists.
    func probeGroup() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if groupGone { return false }
        if kill(-pid, 0) != 0 && errno == ESRCH { groupGone = true; return false }
        return true
    }

    deinit { signalGroup(SIGKILL) }

    // MARK: Public API

    public var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: stderrTail, as: UTF8.self)
    }

    public func request(_ method: String, _ params: [String: Any]) async throws -> Any {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if exited {
                lock.unlock()
                cont.resume(throwing: JSONRPCError(code: -32000, message: "agent exited"))
                return
            }
            let id = nextId
            nextId += 1
            pending[id] = cont
            lock.unlock()
            if !send(["jsonrpc": "2.0", "id": id, "method": method, "params": params]) {
                lock.lock()
                let c = pending.removeValue(forKey: id)
                lock.unlock()
                c?.resume(throwing: JSONRPCError(code: -32602, message: "invalid params"))
            }
        }
    }

    public func notify(_ method: String, _ params: [String: Any]) {
        send(["jsonrpc": "2.0", "method": method, "params": params])
    }

    public func terminate() {
        signalGroup(SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in self?.signalGroup(SIGKILL) }
        writeQueue.async { [stdinHandle] in try? stdinHandle.close() }
    }

    // MARK: Internals

    /// Returns false when the object is not serializable as JSON (nothing is written).
    @discardableResult
    private func send(_ object: [String: Any]) -> Bool {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        else { return false }
        data.append(0x0A)
        writeQueue.async { [stdinHandle, weak self] in
            if let self {
                self.lock.lock(); let dead = self.exited; self.lock.unlock()
                if dead { return }
            }
            try? stdinHandle.write(contentsOf: data)
        }
        return true
    }

    private func appendStderr(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        stderrTail.append(d)
        if stderrTail.count > 4096 { stderrTail = stderrTail.suffix(4096) }
    }

    private func handleLine(_ line: Data) {
        guard !line.isEmpty, let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        let method = obj["method"] as? String
        let id = obj["id"]
        if let method {
            let params = obj["params"] as? [String: Any] ?? [:]
            if let id {
                handleServerRequest(id: id, method: method, params: params)
            } else if method == "$/cancel_request" {
                guard let id = params["requestId"] else { return }
                lock.lock(); let task = serving["\(id)"]; lock.unlock()
                task?.cancel()
            } else {
                onNotification?(method, params)
            }
        } else if let intId = (id as? Int) ?? (id as? NSNumber)?.intValue {
            lock.lock()
            let cont = pending.removeValue(forKey: intId)
            lock.unlock()
            if let err = obj["error"] as? [String: Any] {
                cont?.resume(throwing: JSONRPCError(code: err["code"] as? Int ?? -32603,
                                                    message: err["message"] as? String ?? "error", data: err["data"]))
            } else {
                cont?.resume(returning: obj["result"] ?? NSNull())
            }
        }
    }

    private func handleServerRequest(id: Any, method: String, params: [String: Any]) {
        let handler = onRequest
        lock.lock(); defer { lock.unlock() }   // held until the task is stored: it removes itself when done
        serving["\(id)"] = Task { [weak self] in
            defer { self?.served(id) }
            let result: Result<Any, JSONRPCError> = await handler?(method, params)
                ?? .failure(JSONRPCError(code: -32601, message: "Method not found: \(method)"))
            switch result {
            case .success(let value):
                let ok = self?.send(["jsonrpc": "2.0", "id": id, "result": value])
                if ok == false {
                    self?.send(["jsonrpc": "2.0", "id": id, "error": ["code": -32603, "message": "invalid result"]])
                }
            case .failure(let e):
                self?.send(["jsonrpc": "2.0", "id": id, "error": ["code": e.code, "message": e.message]])
            }
        }
    }

    private func served(_ id: Any) { lock.lock(); serving["\(id)"] = nil; lock.unlock() }

    private func finish() {
        _ = reaped.wait(timeout: .now() + 5)
        lock.lock()
        if exited { lock.unlock(); return }
        exited = true
        let status = exitStatus
        let waiting = pending
        pending.removeAll()
        let tail = String(decoding: stderrTail, as: UTF8.self)
        lock.unlock()
        _ = probeGroup()   // latch groupGone as soon as the process ends
        // Exit first: a caller whose request fails may stop the client at once, and a stopped client ignores the
        // exit, so failing the requests first could lose the exit and the agent's stderr.
        onExit?(status, tail)
        for (_, c) in waiting { c.resume(throwing: JSONRPCError(code: -32000, message: "agent exited")) }
    }
}
