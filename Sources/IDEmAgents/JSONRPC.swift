import Foundation
import IDEmCore

public struct JSONRPCError: Error, LocalizedError {
    public var code: Int
    public var message: String
    public init(code: Int, message: String) { self.code = code; self.message = message }
    public var errorDescription: String? { message }
}

/// JSON-RPC 2.0 over a child process's stdin/stdout, newline-delimited (the ACP transport).
public final class JSONRPCConnection: @unchecked Sendable {
    public var onNotification: ((String, [String: Any]) -> Void)?
    public var onRequest: ((String, [String: Any]) async -> Result<Any, JSONRPCError>)?
    public var onExit: ((Int32, String) -> Void)?

    private let process = Process()
    private let stdinHandle: FileHandle
    private let lock = NSLock()
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<Any, Error>] = [:]
    private var exited = false
    private var stderrTail = Data()
    private let writeQueue = DispatchQueue(label: "idem.jsonrpc.write")

    public init(executable: String, args: [String], cwd: String, env: [String: String]) throws {
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        stdinHandle = inPipe.fileHandleForWriting
        // A write to a dead agent must produce EPIPE, not kill the IDE with SIGPIPE.
        _ = fcntl(stdinHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
        let exe = Shell.which(executable) ?? executable
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = Shell.environment.merging(env) { _, new in new }
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        // Real agents run behind npx/node wrappers whose grandchildren may keep stdout open after the
        // direct child exits; don't wait for EOF forever.
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) { self?.finish() }
        }
        try process.run()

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

    deinit { if process.isRunning { process.terminate() } }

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
        if process.isRunning {
            let pid = process.processIdentifier
            let all = [pid] + Self.descendants(of: pid)
            for p in all { kill(p, SIGTERM) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                for p in all where kill(p, 0) == 0 { kill(p, SIGKILL) }
            }
        }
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
            } else {
                onNotification?(method, params)
            }
        } else if let intId = (id as? Int) ?? (id as? NSNumber)?.intValue {
            lock.lock()
            let cont = pending.removeValue(forKey: intId)
            lock.unlock()
            if let err = obj["error"] as? [String: Any] {
                cont?.resume(throwing: JSONRPCError(code: err["code"] as? Int ?? -32603,
                                                    message: err["message"] as? String ?? "error"))
            } else {
                cont?.resume(returning: obj["result"] ?? NSNull())
            }
        }
    }

    private func handleServerRequest(id: Any, method: String, params: [String: Any]) {
        let handler = onRequest
        Task { [weak self] in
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

    /// Recursively collects child pids via `pgrep -P`.
    static func descendants(of pid: Int32) -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-P", String(pid)]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let kids = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { Int32($0) }
        return kids + kids.flatMap { descendants(of: $0) }
    }

    private func finish() {
        process.waitUntilExit()
        lock.lock()
        if exited { lock.unlock(); return }
        exited = true
        let waiting = pending
        pending.removeAll()
        let tail = String(decoding: stderrTail, as: UTF8.self)
        lock.unlock()
        for (_, c) in waiting { c.resume(throwing: JSONRPCError(code: -32000, message: "agent exited")) }
        onExit?(process.terminationStatus, tail)
    }
}
