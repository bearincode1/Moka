import Foundation
import IDEmCore

/// Runs a command node's shell command: `/bin/zsh -lc <command>` in `cwd`, stdout and stderr merged, the last 200 lines
/// kept. The command runs in its own process group so the timeout can kill its children too.
public struct ShellCommandRunner: WorkflowCommandRunner {
    private static let keptLines = 200
    /// More than any 200 lines are worth; the head of a runaway output is dropped while reading.
    private static let keptBytes = 4_000_000

    public init() {}

    public func run(_ command: String, cwd: String, timeoutSec: Int) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runBlocking(command, cwd: cwd, timeoutSec: timeoutSec))
            }
        }
    }

    private static func runBlocking(_ command: String, cwd: String, timeoutSec: Int) -> CommandResult {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return CommandResult(exitCode: -1, output: "Could not create a pipe.", timedOut: false) }
        let (readFD, writeFD) = (fds[0], fds[1])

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
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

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
        if timedOut.isSet { exitCode = -1 }
        else if status & 0x7f == 0 { exitCode = (status >> 8) & 0xff }
        else { exitCode = 128 + (status & 0x7f) }

        var lines = String(decoding: collected, as: UTF8.self).components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let kept = Array(lines.suffix(keptLines))
        return CommandResult(exitCode: exitCode, output: kept.joined(separator: "\n"), timedOut: timedOut.isSet)
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
