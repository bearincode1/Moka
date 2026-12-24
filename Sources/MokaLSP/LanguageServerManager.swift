import Foundation
import MokaCore

/// Owns language-server clients for one project worktree root.
@MainActor
public final class LanguageServerManager {
    private enum Group: Hashable { case php, python, js, swift }

    public let rootPath: String
    private var settings: AppSettings
    private var disabledPlugins: Set<PluginID>

    public var onDiagnostics: ((String, [Diagnostic]) -> Void)?
    public var onStatusChange: ((Language, LanguageServerStatus) -> Void)?

    private var clients: [Group: LSPClient] = [:]
    private var starting: [Group: Task<LSPClient?, Never>] = [:]
    private var statuses: [Group: LanguageServerStatus] = [:]
    private var commands: [Group: LanguageServerCommand] = [:]
    private var licence: String?
    private var generation: [Group: Int] = [:]
    private var failedAt: [Group: Date] = [:]

    public init(rootPath: String, settings: AppSettings, disabledPlugins: Set<PluginID> = []) {
        self.rootPath = rootPath
        self.settings = settings
        self.disabledPlugins = disabledPlugins
        self.licence = settings.intelephenseLicenceKey
    }

    private func group(for language: Language) -> Group? {
        switch language {
        case .php: return .php
        case .python: return .python
        case .javascript, .typescript: return .js
        case .swift: return .swift
        default: return nil
        }
    }

    private func languages(of g: Group) -> Set<Language> {
        switch g {
        case .php: return [.php]
        case .python: return [.python]
        case .js: return [.javascript, .typescript]
        case .swift: return [.swift]
        }
    }

    private func plugin(of g: Group) -> PluginID {
        switch g {
        case .php: return .phpIntelligence
        case .python: return .pythonIntelligence
        case .js: return .jsIntelligence
        case .swift: return .swiftIntelligence
        }
    }

    private func command(of g: Group, _ s: AppSettings) -> LanguageServerCommand {
        switch g {
        case .php: return s.phpServer
        case .python: return s.pythonServer
        case .js: return s.jsServer
        case .swift: return s.swiftServer
        }
    }

    private func isEnabled(_ g: Group) -> Bool {
        let p = plugin(of: g)
        return settings.isEnabled(p) && !disabledPlugins.contains(p)
    }

    /// The plugin a language's server needs, when it is one that starts off and the user has not turned on. Nil also when
    /// the project turned it off, or the user did with one that starts on: they know.
    public func pluginOffByDefault(for language: Language) -> PluginID? {
        guard let g = group(for: language) else { return nil }
        let p = plugin(of: g)
        return PluginID.defaultEnabled.contains(p) || settings.isEnabled(p) || disabledPlugins.contains(p) ? nil : p
    }

    public func status(for language: Language) -> LanguageServerStatus {
        guard let g = group(for: language) else { return .stopped }
        return statuses[g] ?? .stopped
    }

    private func setStatus(_ g: Group, _ s: LanguageServerStatus) {
        guard statuses[g] != s else { return }
        statuses[g] = s
        for l in languages(of: g).sorted(by: { $0.rawValue < $1.rawValue }) { onStatusChange?(l, s) }
    }

    public func update(settings new: AppSettings, disabledPlugins newDisabled: Set<PluginID>) {
        settings = new
        disabledPlugins = newDisabled
        for g in [Group.php, .python, .js, .swift] {
            let changed = commands[g] != nil && commands[g] != command(of: g, new)
                || (g == .php && licence != new.intelephenseLicenceKey)
            if !isEnabled(g) || changed {
                stop(g)
            }
        }
        licence = new.intelephenseLicenceKey
    }

    private func stop(_ g: Group) {
        generation[g, default: 0] += 1
        let c = clients.removeValue(forKey: g)
        starting.removeValue(forKey: g)?.cancel()
        commands.removeValue(forKey: g)
        failedAt.removeValue(forKey: g)
        if c != nil || statuses[g] != nil { setStatus(g, .stopped) }
        if let c { Task { await c.shutdown() } }
    }

    public func client(for language: Language) async -> LSPClient? {
        guard let g = group(for: language), isEnabled(g) else { return nil }
        if let c = clients[g] {
            if case .failed = statuses[g] ?? .stopped {
                if let t = failedAt[g], Date().timeIntervalSince(t) < 30 { return nil }
                stop(g)
            } else {
                return c
            }
        }
        if let t = starting[g] { return await t.value }
        let gen = generation[g, default: 0]
        let cmd = command(of: g, settings)
        let task = Task { @MainActor [weak self] () -> LSPClient? in
            guard let self else { return nil }
            return await self.launch(g, cmd, gen)
        }
        starting[g] = task
        let result = await task.value
        if generation[g, default: 0] == gen { starting.removeValue(forKey: g) }
        return result
    }

    private func launch(_ g: Group, _ cmd: LanguageServerCommand, _ gen: Int) async -> LSPClient? {
        if Shell.resolveServer(cmd.executable) == nil {
            setStatus(g, .notInstalled(hint: LSPClient.installHint(for: cmd.executable)))
            starting.removeValue(forKey: g)
            return nil
        }
        var initOptions: JSONValue?
        var wsSettings: JSONValue?
        if (cmd.executable as NSString).lastPathComponent == "intelephense" {
            let cache = NSHomeDirectory() + "/Library/Caches/Moka/intelephense"
            try? FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
            var o: [String: JSONValue] = ["storagePath": .string(cache), "clearCache": false]
            if let k = settings.intelephenseLicenceKey, !k.isEmpty { o["licenceKey"] = .string(k) }
            initOptions = .object(o)
            wsSettings = ["intelephense": ["files": [
                "maxSize": 5000000,
                "exclude": ["**/.git/**", "**/node_modules/**", "**/var/cache/**", "**/storage/framework/**"],
            ]]]
        }
        let client = LSPClient(command: cmd, rootPath: g == .swift ? Self.swiftPackageRoot(for: rootPath) : rootPath, languages: languages(of: g),
                               initializationOptions: initOptions, workspaceSettings: wsSettings)
        let diagnosticsOn = settings.isEnabled(.diagnostics)
        await client.setDiagnosticsHandler { [weak self] path, diags in
            guard diagnosticsOn else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onDiagnostics?(path, diags) } }
        }
        await client.setStatusHandler { [weak self] s in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation[g, default: 0] == gen else { return }
                    if case .failed = s { self.failedAt[g] = Date() }
                    self.setStatus(g, s)
                }
            }
        }
        clients[g] = client
        commands[g] = cmd
        do { try await client.start() } catch {
            if generation[g, default: 0] == gen {
                clients.removeValue(forKey: g)
                commands.removeValue(forKey: g)
                if case .notInstalled = await client.status {} else { failedAt[g] = Date() }
            }
            await client.shutdown()
            return nil
        }
        if generation[g, default: 0] != gen {
            await client.shutdown()
            return nil
        }
        return client
    }

    // MARK: Files written outside the editor

    private var lastChanges: Task<Void, Never>?
    private let told = Told()

    /// The files the servers have been told of. The first time one is heard of it may be new, and some servers (Swift's,
    /// Python's) only look at a new file when told that it is.
    private actor Told {
        private var files = Set<String>()
        func changes(in changes: FileChanges, root: String, languages: Set<Language>, excluded: Set<String>) -> [FileChange] {
            LanguageServerManager.changes(in: changes, root: root, languages: languages, excluded: excluded, told: &files)
        }
    }

    /// Tells the servers in use about files an agent, git or another program wrote, moved or removed (absolute paths,
    /// folders too). Starts none. The task ends once they are told; batches go out in the order they came.
    @discardableResult
    public func filesChanged(_ changes: FileChanges, excluded: Set<String> = []) -> Task<Void, Never>? {
        let inUse = clients.map { (languages(of: $0.key), $0.value) }
        guard !inUse.isEmpty, !changes.paths.isEmpty || !changes.gone.isEmpty else { return nil }
        let earlier = lastChanges, told = told, root = rootPath
        let task = Task.detached(priority: .utility) {
            await earlier?.value
            for (languages, client) in inUse {
                await client.didChangeWatchedFiles(told.changes(in: changes, root: root, languages: languages, excluded: excluded))
            }
        }
        lastChanges = task
        return task
    }

    /// Files that are not source and still change what a server says.
    private nonisolated static let projectFiles: [Language: Set<String>] = [
        .typescript: ["tsconfig.json", "jsconfig.json", "package.json"],
        .python: ["pyrightconfig.json", "pyproject.toml"],
        .swift: ["Package.swift", "Package.resolved"],
    ]

    /// What `changes` mean to a server of `languages`: its files, and those inside a folder that came whole. A folder that
    /// went is told by its own name, as what was in it is no longer there to list.
    nonisolated static func changes(in changes: FileChanges, root: String, languages: Set<Language>, excluded: Set<String>,
                                    told: inout Set<String>) -> [FileChange] {
        let config = languages.reduce(into: Set<String>()) { $0.formUnion(projectFiles[$1] ?? []) }
        func concerns(_ path: String) -> Bool {
            languages.contains(Language.detect(path: path)) || config.contains((path as NSString).lastPathComponent)
        }
        var out: [FileChange] = []
        func isThere(_ path: String) { out.append(FileChange(path: path, kind: told.insert(path).inserted ? .created : .changed)) }
        var missing = Set<String>()
        func isGone(_ path: String, isFolder: Bool) {
            missing.insert(path)
            if isFolder || concerns(path) || (path as NSString).pathExtension.isEmpty { out.append(FileChange(path: path, kind: .deleted)) }
        }
        for path in changes.gone {
            var isFolder: ObjCBool = false
            FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
            isGone(path, isFolder: isFolder.boolValue)
        }
        for path in changes.paths {
            var isFolder: ObjCBool = false
            if !FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) {
                isGone(path, isFolder: changes.whole.contains(path))
            } else if !isFolder.boolValue {
                if concerns(path) { isThere(path) }
            } else if changes.whole.contains(path) {
                for old in told where old.hasPrefix(path + "/") && !FileManager.default.fileExists(atPath: old) { isGone(old, isFolder: false) }
                let base = path.hasPrefix(root + "/") ? path.dropFirst(root.count + 1) + "/" : ""
                FileWalk.files(in: path, base: base, excluded: excluded) { rel in
                    if concerns(rel) { isThere(path + "/" + rel) }
                    return out.count < 20_000
                }
            }
        }
        if !missing.isEmpty { told = told.filter { !FileChanges.isInside($0, missing) } }
        return out
    }

    /// SwiftPM root for sourcekit-lsp: the nearest `Package.swift` — `root` itself, then a package up to two
    /// levels below it (monorepos), then an ancestor. Falls back to `root`.
    public nonisolated static func swiftPackageRoot(for root: String) -> String {
        let fm = FileManager.default
        func hasPkg(_ d: String) -> Bool { fm.fileExists(atPath: d + "/Package.swift") }
        if hasPkg(root) { return root }
        let skip: Set<String> = [".build", ".git", "node_modules", "vendor", ".swiftpm", "DerivedData"]
        func subdirs(_ d: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: d)) ?? []).sorted().filter { n in
                var isDir: ObjCBool = false
                return !n.hasPrefix(".") && !skip.contains(n) && fm.fileExists(atPath: d + "/" + n, isDirectory: &isDir) && isDir.boolValue
            }.map { d + "/" + $0 }
        }
        let l1 = subdirs(root)
        if let hit = l1.first(where: hasPkg) { return hit }
        for d in l1 { if let hit = subdirs(d).first(where: hasPkg) { return hit } }
        var dir = (root as NSString).deletingLastPathComponent
        while dir.count > 1 {
            if hasPkg(dir) { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return root
    }

    public func stopAll() async {
        let all = clients
        for g in [Group.php, .python, .js, .swift] {
            generation[g, default: 0] += 1
            starting.removeValue(forKey: g)?.cancel()
            if statuses[g] != nil { setStatus(g, .stopped) }
        }
        clients.removeAll()
        commands.removeAll()
        for (_, c) in all { await c.shutdown() }
    }
}
