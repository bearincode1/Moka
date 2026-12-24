import Foundation
import MokaCore

/// Why a kubectl or docker call didn't give a list.
public enum ContainersError: Error, Equatable, Sendable {
    /// "kubectl" or "docker" isn't on the login PATH.
    case toolNotFound(String)
    case timedOut
    /// The first stderr line that says "forbidden" (RBAC).
    case forbidden(String)
    case dockerNotRunning
    /// The first non-empty stderr line.
    case failed(String)

    public var message: String {
        switch self {
        case .toolNotFound("kubectl"): return "kubectl not found. Install it with `brew install kubectl`."
        case .toolNotFound("docker"): return "docker not found. Install it with `brew install --cask docker` or OrbStack."
        case .toolNotFound(let tool): return "\(tool) not found."
        case .timedOut: return "kubectl took too long to answer (20 s)."
        case .forbidden(let line), .failed(let line): return line
        case .dockerNotRunning: return "Docker isn't running"
        }
    }
}

/// Runs the CLI tools. Tests use a fake.
public protocol CommandRunner: Sendable {
    /// The tool's path on the login PATH, or nil when it isn't installed.
    func resolve(_ tool: String) async -> String?
    func run(_ executable: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult
}

/// The user's login-shell environment, read once per app run, so the panel sees the same PATH and KUBECONFIG as the
/// shell opened in the Terminal. Falls back to `Shell.environment`.
public enum LoginEnvironment {
    private actor Cache {
        var task: Task<[String: String], Never>?
        func get() -> Task<[String: String], Never> {
            if let task { return task }
            let t = Task { await LoginEnvironment.capture() }
            task = t
            return t
        }
    }
    private static let cache = Cache()

    public static func current() async -> [String: String] { await cache.get().value }

    private static let marker = "__MOKA_ENV__"

    /// Lets `Shell` find the tools that are only on the PATH of `shell`, the one Moka's terminal opens. True when there are
    /// folders it did not have.
    public static func learnPath(of shell: String) async -> Bool {
        Shell.add(loginPath: await capture(shell: shell)["PATH"] ?? "")
    }

    static func capture(shell: String? = nil) async -> [String: String] {
        let fallback = Shell.environment
        let shell = [shell, ProcessInfo.processInfo.environment["SHELL"]].compactMap { $0 }
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/bin/zsh"
        // Interactive login shell, like the Terminal's; output before the marker (motd, prompts) is ignored.
        guard let r = try? await ProcessRunner.launch(shell, ["-ilc", "printf '\(marker)\\0'; /usr/bin/env -0"],
                                                      environment: fallback, timeout: 5),
              r.succeeded, let range = r.stdout.range(of: marker + "\0") else { return fallback }
        var env: [String: String] = [:]
        for entry in r.stdout[range.upperBound...].split(separator: "\0") {
            guard let eq = entry.firstIndex(of: "="), eq != entry.startIndex else { continue }
            env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return env["PATH"] == nil ? fallback : env
    }
}

/// Runs real processes in the login environment, with a timeout that kills them.
public final class ProcessRunner: CommandRunner, @unchecked Sendable {
    public static let shared = ProcessRunner()

    public func resolve(_ tool: String) async -> String? {
        let path = await LoginEnvironment.current()["PATH"] ?? ""
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(tool)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    public func run(_ executable: String, _ args: [String], timeout: TimeInterval) async throws -> ShellResult {
        let exe: String
        if executable.hasPrefix("/") { exe = executable } else {
            guard let found = await resolve(executable) else { throw ContainersError.toolNotFound(executable) }
            exe = found
        }
        return try await Self.launch(exe, args, environment: await LoginEnvironment.current(), timeout: timeout)
    }

    /// Runs `exe` and collects its output. On timeout: SIGTERM, then SIGKILL after 1 s, and `.timedOut`.
    static func launch(_ exe: String, _ args: [String], environment: [String: String],
                       timeout: TimeInterval) async throws -> ShellResult {
        try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = environment
            p.standardInput = FileHandle.nullDevice
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            let state = RunState()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async { state.out = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            group.enter()
            DispatchQueue.global().async { state.err = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            p.terminationHandler = { proc in
                // A killed child's grandchildren may keep the pipes open: don't wait for them after a timeout.
                let finish = {
                    guard state.claim() else { return }
                    if state.didTimeOut { cont.resume(throwing: ContainersError.timedOut); return }
                    cont.resume(returning: ShellResult(exitCode: proc.terminationStatus,
                                                       stdout: String(decoding: state.out, as: UTF8.self),
                                                       stderr: String(decoding: state.err, as: UTF8.self)))
                }
                if state.didTimeOut { finish() } else { group.notify(queue: .global(), execute: finish) }
            }
            do {
                try p.run()
            } catch {
                cont.resume(throwing: ShellError.launchFailed(error.localizedDescription))
                return
            }
            // The deadline ends the run even when the child has exited but a background job it left still holds
            // the pipes (an rc file's `(job &)`): the output would never reach EOF.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                state.didTimeOut = true
                if p.isRunning {
                    p.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                    }
                }
                if state.claim() { cont.resume(throwing: ContainersError.timedOut) }
            }
        }
    }
}

private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var _out = Data(), _err = Data(), _timedOut = false, _claimed = false
    /// True for the one caller that may resume the continuation.
    func claim() -> Bool { lock.withLock { defer { _claimed = true }; return !_claimed } }
    var out: Data { get { lock.withLock { _out } } set { lock.withLock { _out = newValue } } }
    var err: Data { get { lock.withLock { _err } } set { lock.withLock { _err = newValue } } }
    var didTimeOut: Bool { get { lock.withLock { _timedOut } } set { lock.withLock { _timedOut = newValue } } }
}
