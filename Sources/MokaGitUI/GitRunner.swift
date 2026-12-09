import Foundation
import MokaGit

/// Runs git without a shell, never prompting for credentials or an editor.
enum GitRunner {
    static var environment: [String: String] {
        var env = Shell.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_EDITOR"] = "true"
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GCM_INTERACTIVE"] = "never"
        if env["GIT_SSH_COMMAND"] == nil && env["GIT_SSH"] == nil {
            env["GIT_SSH_COMMAND"] = "ssh -o BatchMode=yes"
        }
        return env
    }

    static func run(_ args: [String], cwd: String, stdin: String? = nil) async throws -> GitResult {
        guard let exe = Shell.which("git") else { throw GitError.gitNotFound }
        let env = environment
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                p.environment = env
                p.currentDirectoryURL = URL(fileURLWithPath: cwd)
                let out = Pipe(), err = Pipe(), inp = Pipe()
                p.standardOutput = out; p.standardError = err; p.standardInput = inp
                // git may exit before reading stdin (blame of a path not in HEAD): a write must then fail with EPIPE,
                // not kill the IDE with SIGPIPE or raise an Objective-C exception.
                _ = fcntl(inp.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                do { try p.run() } catch {
                    cont.resume(throwing: GitError.commandFailed(command: "git", message: error.localizedDescription))
                    return
                }
                let box = Box()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { box.out = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                group.enter()
                DispatchQueue.global().async { box.err = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                if let stdin { try? inp.fileHandleForWriting.write(contentsOf: Data(stdin.utf8)) }
                try? inp.fileHandleForWriting.close()
                p.waitUntilExit()
                group.wait()
                cont.resume(returning: GitResult(exitCode: p.terminationStatus,
                                                   stdout: String(decoding: box.out, as: UTF8.self),
                                                   stderr: String(decoding: box.err, as: UTF8.self)))
            }
        }
    }

    private final class Box: @unchecked Sendable { var out = Data(); var err = Data() }
}

struct GitResult: Sendable {
    var exitCode: Int32
    var stdout: String
    var stderr: String
    var succeeded: Bool { exitCode == 0 }
}
