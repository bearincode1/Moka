import Foundation
import MokaCore

/// Runs a command node's shell command: `/bin/zsh -lc <command>` in `cwd`, stdout and stderr merged, the last 200 lines
/// kept. The command runs in its own process group so the timeout can kill its children too.
public struct ShellCommandRunner: WorkflowCommandRunner {
    private static let keptLines = 200
    /// More than any 200 lines are worth; the head of a runaway output is dropped while reading.
    private static let keptBytes = 4_000_000

    public init() {}

    public func run(_ command: String, cwd: String, timeoutSec: Int) async -> CommandResult {
        let box = ProcessBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.runBlocking(command, cwd: cwd, timeoutSec: timeoutSec, box: box))
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func runBlocking(_ command: String, cwd: String, timeoutSec: Int, box: ProcessBox) -> CommandResult {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return CommandResult(exitCode: -1, output: "Could not create a pipe.", timedOut: false) }
        let (readFD, writeFD) = (fds[0], fds[1])
        // Only the child's fds 0-2 survive a spawn, and no other child (a concurrent command) inherits these ends.
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, writeFD, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFD, 2)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addchdir_np(&actions, cwd)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setpgroup(&attr, 0)
        // As the agent spawn does: reset SIGPIPE (ignored process-wide) and the signal mask in the child.
        var allSignals = sigset_t(), noSignals = sigset_t()
        sigfillset(&allSignals)
        sigemptyset(&noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                                              | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argv = ["/bin/zsh", "-lc", command]
        let envp = Shell.environment.map { "\($0.key)=\($0.value)" }
        var cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        var cEnv: [UnsafeMutablePointer<CChar>?] = envp.map { strdup($0) } + [nil]
        defer { for p in cArgs + cEnv { free(p) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, "/bin/zsh", &actions, &attr, &cArgs, &cEnv)
        close(writeFD)
        guard rc == 0 else {
            close(readFD)
            return CommandResult(exitCode: -1, output: "Failed to launch: \(String(cString: strerror(rc)))", timedOut: false)
        }

        if box.started(pid) { kill(-pid, SIGKILL) }
        let timedOut = Flag()
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + .seconds(max(timeoutSec, 0)))
        timer.setEventHandler {
            timedOut.set()
            kill(-pid, SIGKILL)
        }
        timer.resume()

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(readFD, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            collected.append(buffer, count: n)
            if collected.count > keptBytes { collected = collected.suffix(keptBytes) }
        }
        close(readFD)

        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        timer.cancel()
        // Anything the command left running in its group goes with it.
        kill(-pid, SIGKILL)

        let exitCode: Int32
        if timedOut.isSet || box.isCancelled { exitCode = -1 }
        else if status & 0x7f == 0 { exitCode = (status >> 8) & 0xff }
        else { exitCode = 128 + (status & 0x7f) }

        var lines = String(decoding: collected, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var kept = Array(lines.suffix(keptLines))
        if box.isCancelled { kept.append("(cancelled)") }
        return CommandResult(exitCode: exitCode, output: kept.joined(separator: "\n"), timedOut: timedOut.isSet)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

/// The running command's process group, so a cancelled task can kill it.
private final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var cancelled = false

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Records the spawned pid; true when the task was cancelled before it was known.
    func started(_ pid: pid_t) -> Bool { lock.lock(); defer { lock.unlock() }; self.pid = pid; return cancelled }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if pid > 0 { kill(-pid, SIGKILL) }
    }
}
