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
            let cache = NSHomeDirectory() + "/Library/Caches/IDEm/intelephense"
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
