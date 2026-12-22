import Foundation
import MokaAgents

/// How a review session starts Moka's review tools: the Moka executable itself, in its `--review-tools` mode.
public struct ReviewToolsSpec: Sendable, Equatable {
    public var command: String
    public var args: [String]
    /// Where the server logs each call, for the engine to read afterwards.
    public var logURL: URL

    public init(command: String, args: [String], logURL: URL) {
        self.command = command; self.args = args; self.logURL = logURL
    }

    /// The `mcpServers` entry an ACP `session/new` takes.
    public var mcpServer: [String: Any] {
        ["name": ReviewTools.serverName, "command": command, "args": args, "env": [[String: String]]()]
    }
}

public enum ReviewTools {
    public static let serverName = "moka-review"
    public static let flag = "--review-tools"

    static let excludeFlag = "--exclude"

    /// The tools for a review of `root`, logging to `logURL` and keeping back the files in `excluding`. `executable`
    /// defaults to the running executable; nil when that isn't Moka (the tests' runner), so a session then gets no tools.
    public static func spec(root: String, logURL: URL, excluding: CopiedFileSet = .none,
                            executable: String? = Bundle.main.executablePath) -> ReviewToolsSpec? {
        guard let executable, URL(fileURLWithPath: executable).lastPathComponent == "Moka" else { return nil }
        let hidden = excluding.isEmpty ? [] : [excludeFlag, excluding.encoded]
        return ReviewToolsSpec(command: executable, args: [flag, root, "--log", logURL.path] + hidden, logURL: logURL)
    }

    /// The files the server's command line says to keep back; nil when it names some that cannot be read.
    static func excluded(in arguments: [String]) -> CopiedFileSet? {
        guard let i = arguments.firstIndex(of: excludeFlag) else { return CopiedFileSet.none }
        return arguments.indices.contains(i + 1) ? CopiedFileSet(encoded: arguments[i + 1]) : nil
    }

    /// Runs the tool server when the process was started as `Moka --review-tools <root> [--log <path>] [--exclude <set>]`;
    /// returns false otherwise, so the app starts normally. Without knowing which files to keep back it serves nothing.
    public static func serveIfRequested(_ arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.count >= 3, arguments[1] == flag else { return false }
        guard let excluding = excluded(in: arguments) else { return true }
        var log: URL?
        if let i = arguments.firstIndex(of: "--log"), arguments.indices.contains(i + 1) {
            log = URL(fileURLWithPath: arguments[i + 1])
        }
        ReviewToolServer(root: arguments[2], logURL: log, excluding: excluding).serve(input: .standardInput, output: .standardOutput)
        return true
    }
}

/// What a reviewer may read: files inside the review worktree, except the ones the review leaves out (credential files
/// Moka copied there, a run's own folder). The tool server and the agent's file requests ask the same question here.
struct ReviewFileAccess: Sendable {
    enum Place: Equatable { case outside, leftOut, inside(String) }

    let root: String
    let excluding: CopiedFileSet
    private let realRoot: String
    private let canonicalRoot: String

    init(root: String, excluding: CopiedFileSet) {
        self.root = root
        self.excluding = excluding
        realRoot = Self.real(root) ?? root
        canonicalRoot = Self.canonical(realRoot)
    }

    /// Where `path` (absolute, or relative to the worktree) leads, symlinks resolved. A left-out file is recognised by
    /// the name asked for, by where a link leads, and by its name on disk when the volume ignores upper and lower case.
    func place(_ path: String) -> Place {
        let joined = path.hasPrefix("/") ? path : root + "/" + path
        let standard = URL(fileURLWithPath: joined).standardizedFileURL.path
        let resolved = Self.real(standard) ?? standard
        guard resolved == realRoot || resolved.hasPrefix(realRoot + "/") else { return .outside }
        let names = [(standard, root), (standard, realRoot), (resolved, realRoot), (Self.canonical(resolved), canonicalRoot)]
            .compactMap { full, base in full.hasPrefix(base + "/") ? String(full.dropFirst(base.count + 1)) : nil }
        return names.contains(where: excluding.contains) ? .leftOut : .inside(resolved)
    }

    private static func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// The path spelled as the volume stores it.
    private static func canonical(_ path: String) -> String {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path
    }
}
