import Foundation

public struct ShellResult: Sendable {
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String
    public var succeeded: Bool { exitCode == 0 }
    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode; self.stdout = stdout; self.stderr = stderr
    }
}

public enum ShellError: Error, LocalizedError {
    case launchFailed(String)
    case nonZeroExit(command: String, code: Int32, stderr: String)
    public var errorDescription: String? {
        switch self {
        case .launchFailed(let m): return "Failed to launch: \(m)"
        case .nonZeroExit(let c, let code, let e): return "\(c) exited with \(code): \(e)"
        }
    }
}

/// Runs command-line tools without a shell (no string interpolation into sh -c).
public enum Shell {
    /// The user's login PATH, so Homebrew / npm global tools are found even when launched from Finder.
    public static var userPath: String {
        pathLock.lock(); defer { pathLock.unlock() }
        return path
    }
    private static let pathLock = NSLock()
    nonisolated(unsafe) private static var path: String = {
        var parts = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let home = NSHomeDirectory()
        for extra in ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.composer/vendor/bin",
                      "\(home)/.config/composer/vendor/bin", "\(home)/.npm-global/bin", "\(home)/.local/bin",
                      "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !parts.contains(extra) {
            parts.append(extra)
        }
        return parts.joined(separator: ":")
    }()

    /// Adds the folders a login shell has on its PATH and an app opened from the Finder does not (Node's, when nvm, fnm or
    /// mise brings it). They go last, so what was found until now is still found where it was. False when none was new.
    @discardableResult
    public static func add(loginPath: String) -> Bool {
        pathLock.lock(); defer { pathLock.unlock() }
        var parts = path.split(separator: ":")
        let count = parts.count
        for folder in loginPath.split(separator: ":") where folder.hasPrefix("/") && !parts.contains(folder) { parts.append(folder) }
        path = parts.joined(separator: ":")
        return parts.count > count
    }

    public static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = userPath
        return env
    }

    static func environment(for exe: String) -> [String: String] {
        var env = environment
        if (exe as NSString).lastPathComponent == "git" {
            env["GIT_OPTIONAL_LOCKS"] = "0"
        }
        return env
    }

    /// Finds an executable on the user PATH.
    public static func which(_ name: String) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        for dir in userPath.split(separator: ":") {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// Like `which`, but also finds Xcode-toolchain tools (e.g. `sourcekit-lsp`) through `xcrun --find`.
    public static func resolveServer(_ name: String) -> String? {
        if let p = which(name) { return p }
        guard name == "sourcekit-lsp" else { return nil }
        xcrunLock.lock(); defer { xcrunLock.unlock() }
        do {
            if let c = xcrunCache[name] { return c }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["--find", name]
            p.environment = environment
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            var found: String? = nil
            if (try? p.run()) != nil {
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                let s = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if p.terminationStatus == 0, FileManager.default.isExecutableFile(atPath: s) { found = s }
            }
            if let found { xcrunCache[name] = found }
            return found
        }
    }
    private static let xcrunLock = NSLock()
    nonisolated(unsafe) private static var xcrunCache: [String: String] = [:]

    /// Runs `executable` (name or absolute path) with arguments and returns its output.
    ///
    /// `stopsOnCancel` ends the program when the task is cancelled: for a search or an analysis nobody waits for any
    /// more, never for one that changes something. `outputLimit` ends it once it has printed that many bytes.
    @discardableResult
    public static func run(_ executable: String, _ args: [String], cwd: String? = nil, stdin: String? = nil,
                           stopsOnCancel: Bool = false, outputLimit: Int = .max) async throws -> ShellResult {
        guard let exe = which(executable) else { throw ShellError.launchFailed("\(executable) not found on PATH") }
        // NSTask raises an Objective-C exception, which Swift cannot catch (the app aborts), for more than 4096 arguments
        // ("too many arguments … limit is 4096"), and posix_spawn fails past ARG_MAX. Refuse such a command line here
        // instead; pass long lists on stdin.
        let env = environment(for: exe)
        let argBytes = ([exe] + args).reduce(0) { $0 + $1.utf8.count + 1 + 8 }
            + env.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 2 + 8 }
        if args.count >= maxArguments || argBytes > maxCommandLineBytes {
            throw ShellError.launchFailed("\(executable): the command line is too long (\(args.count) arguments)")
        }
        if let cwd {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
                throw ShellError.launchFailed("\(executable): the folder \(cwd) does not exist")
            }
        }
        let running = RunningProcess()
        return try await withTaskCancellationHandler { try await withCheckedThrowingContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.environment = env
            if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            let inPipe = Pipe()
            p.standardInput = inPipe
            // A child that exits before reading all of stdin must give EPIPE, not kill the app with SIGPIPE.
            _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            // Read concurrently to avoid pipe-buffer deadlocks.
            let group = DispatchGroup()
            let outBox = DataBox(), errBox = DataBox()
            group.enter()
            DispatchQueue.global().async {
                let handle = out.fileHandleForReading
                if outputLimit == .max { outBox.data = handle.readDataToEndOfFile() }
                else {
                    while let part = try? handle.read(upToCount: 1 << 16), !part.isEmpty {
                        outBox.data.append(part)
                        if outBox.data.count >= outputLimit { running.stop(); break }
                    }
                }
                group.leave()
            }
            group.enter()
            DispatchQueue.global().async { errBox.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            p.terminationHandler = { proc in
                group.notify(queue: .global()) {
                    cont.resume(returning: ShellResult(exitCode: proc.terminationStatus,
                                                       stdout: String(decoding: outBox.data, as: UTF8.self),
                                                       stderr: String(decoding: errBox.data, as: UTF8.self)))
                }
            }
            do {
                try p.run()
                running.started(p)
                if let stdin { try? inPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8)) }   // throws, unlike write(_:)
                try? inPipe.fileHandleForWriting.close()
            } catch {
                cont.resume(throwing: ShellError.launchFailed(error.localizedDescription))
            }
        } } onCancel: { if stopsOnCancel { running.stop() } }
    }

    /// NSTask's own cap on the argument count (the executable path included).
    static let maxArguments = 4096
    /// ARG_MAX on macOS is 1 MiB for arguments plus environment; stay well under it.
    static let maxCommandLineBytes = 768 * 1024

    /// Like `run` but throws on non-zero exit and returns stdout.
    public static func output(_ executable: String, _ args: [String], cwd: String? = nil, stdin: String? = nil) async throws -> String {
        let r = try await run(executable, args, cwd: cwd, stdin: stdin)
        guard r.succeeded else {
            throw ShellError.nonZeroExit(command: ([executable] + args).joined(separator: " "), code: r.exitCode, stderr: r.stderr)
        }
        return r.stdout
    }
}

private final class DataBox: @unchecked Sendable { var data = Data() }

/// A program that can be told to stop from any thread, also before it has started.
private final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stopped = false

    func started(_ p: Process) {
        lock.lock(); defer { lock.unlock() }
        process = p
        if stopped, p.isRunning { p.terminate() }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let process, process.isRunning { process.terminate() }
    }
}
