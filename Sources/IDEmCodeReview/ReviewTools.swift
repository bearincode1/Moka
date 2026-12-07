import Foundation

/// How a review session starts IDEm's review tools: the IDEm executable itself, in its `--review-tools` mode.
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
    public static let serverName = "idem-review"
    public static let flag = "--review-tools"

    /// The tools for a review of `root`, logging to `logURL`. `executable` defaults to the running executable; nil when
    /// that isn't IDEm (the tests' runner), so a session then gets no tools.
    public static func spec(root: String, logURL: URL, executable: String? = Bundle.main.executablePath) -> ReviewToolsSpec? {
        guard let executable, URL(fileURLWithPath: executable).lastPathComponent == "IDEm" else { return nil }
        return ReviewToolsSpec(command: executable, args: [flag, root, "--log", logURL.path], logURL: logURL)
    }

    /// Runs the tool server when the process was started as `IDEm --review-tools <root> [--log <path>]`; returns false
    /// otherwise, so the app starts normally.
    public static func serveIfRequested(_ arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.count >= 3, arguments[1] == flag else { return false }
        let root = arguments[2]
        var log: URL?
        if let i = arguments.firstIndex(of: "--log"), arguments.indices.contains(i + 1) {
            log = URL(fileURLWithPath: arguments[i + 1])
        }
        ReviewToolServer(root: root, logURL: log).serve(input: .standardInput, output: .standardOutput)
        return true
    }
}
