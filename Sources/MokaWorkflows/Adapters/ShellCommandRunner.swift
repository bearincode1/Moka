import Foundation
import MokaCore

/// Runs a command node's shell command: `/bin/zsh -lc <command>` in `cwd`, stdout and stderr merged and kept whole (up
/// to `keptBytes`). The command runs in its own process group so the timeout can kill its children too.
///
/// The command is over when its shell is. What it left running gets `grace` to finish writing and is then killed with
/// its group, so a server started with `&` neither holds the step until its timeout nor makes passing tests time out.
public struct ShellCommandRunner: WorkflowCommandRunner {
    /// The head of a runaway output is dropped while reading.
    private static let keptBytes = 4_000_000
    private static let grace: TimeInterval = 1
    private static let pollMilliseconds: Int32 = 50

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
        let deadline = Date().addingTimeInterval(TimeInterval(max(timeoutSec, 0)))
        var timedOut = false
        var endOfOutput = false
        var exitedAt: Date?
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while !(endOfOutput && exitedAt != nil) {
            var source = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            if endOfOutput {
                usleep(useconds_t(pollMilliseconds) * 1000) // the command closed its output and goes on
            } else if poll(&source, 1, pollMilliseconds) > 0 {
                let n = read(readFD, &buffer, buffer.count)
                if n > 0 {
                    collected.append(buffer, count: n)
                    if collected.count > 2 * keptBytes { collected = Data(collected.suffix(keptBytes)) }
                } else if n == 0 || errno != EINTR {
                    endOfOutput = true
                }
            }
            if exitedAt == nil {
                if hasExited(pid) {
                    exitedAt = Date()
                } else if !timedOut, Date() >= deadline {
                    timedOut = true
                    kill(-pid, SIGKILL)
                }
            } else if let exitedAt, Date().timeIntervalSince(exitedAt) > grace {
                break
            }
        }
        // Anything the command left running in its group goes with it. Before the shell is reaped, so the group's id
        // cannot have been given to another process.
        kill(-pid, SIGKILL)
        close(readFD)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}

        let exitCode: Int32
        if timedOut || box.isCancelled { exitCode = -1 }
        else if status & 0x7f == 0 { exitCode = (status >> 8) & 0xff }
        else { exitCode = 128 + (status & 0x7f) }

        if collected.count > keptBytes {
            collected = Data(collected.suffix(keptBytes))
            if let nl = collected.firstIndex(of: 0x0A) { collected = Data(collected[(nl + 1)...]) } // no half line
        }
        var output = String(decoding: collected, as: UTF8.self)
        if output.hasSuffix("\n") { output.removeLast() }
        if box.isCancelled { output += output.isEmpty ? "(cancelled)" : "\n(cancelled)" }
        return CommandResult(exitCode: exitCode, output: output, timedOut: timedOut)
    }

    /// Whether the process ended, leaving it to be reaped.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
            if errno != EINTR { return true } // no such child: nothing left to wait for
        }
        return info.si_pid == pid
    }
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
