import Foundation
import os

public struct RecipeEntry: Identifiable, Equatable {
    public var id: String { "\(scope.rawValue)/\(name)" }
    public var name: String
    public var scope: WorkflowScope
    public var url: URL?
    public var text: String
    public var recipe: WorkflowRecipe?
    public var error: String?
    public var isShadowed: Bool

    public init(name: String, scope: WorkflowScope, url: URL?, text: String, recipe: WorkflowRecipe?,
                error: String?, isShadowed: Bool = false) {
        self.name = name; self.scope = scope; self.url = url; self.text = text
        self.recipe = recipe; self.error = error; self.isShadowed = isShadowed
    }
}

public enum WorkflowLibraryError: Error, LocalizedError {
    case alreadyExists(URL)
    case invalidRecipe(String)
    case invalidName(String)
    case notRenamable(String)
    case notDeletable(String)
    case invalidRoleID(String)
    case readOnlyRole(String)

    public var errorDescription: String? {
        switch self {
        case .alreadyExists(let url): return "\(url.lastPathComponent) already exists"
        case .invalidRecipe(let name): return "Recipe “\(name)” could not be loaded"
        case .invalidName(let name):
            return "Recipe name “\(name)” is invalid; use lowercase letters and digits, with single hyphens between them."
        case .notRenamable(let name): return "Recipe “\(name)” cannot be renamed"
        case .notDeletable(let name): return "Recipe “\(name)” cannot be deleted"
        case .invalidRoleID(let id):
            return "Role id “\(id)” is invalid; use lowercase letters and digits, with single hyphens between them."
        case .readOnlyRole(let id): return "Built-in role “\(id)” cannot be changed"
        }
    }
}

/// Recipes and roles from the project, the user directory and the app bundle.
@MainActor
public final class WorkflowLibrary {
    private static let recipeSuffix = ".workflow.json"
    private static let roleSuffix = ".role.json"
    private static let log = Logger(subsystem: "Moka", category: "WorkflowLibrary")

    private let userDirectory: URL
    public let projectRecipesDirectory: URL
    private var projectRolesDirectory: URL { projectRecipesDirectory.appendingPathComponent("roles", isDirectory: true) }
    private var userRolesDirectory: URL { userDirectory.appendingPathComponent("roles", isDirectory: true) }

    public private(set) var recipes: [RecipeEntry] = []
    private var rolesByID: [String: (role: WorkflowRole, scope: WorkflowScope)] = [:]
    /// Every role read, by scope (shadowed ones included).
    private var rolesByScope: [WorkflowScope: [String: WorkflowRole]] = [:]

    /// The watched folders by path, with the inode each source was opened on.
    private var sources: [String: (source: DispatchSourceFileSystemObject, inode: UInt64)] = [:]
    private var debounce: DispatchWorkItem?
    private var onChange: (() -> Void)?

    public init(projectRoot: String, userDirectory: URL) {
        self.userDirectory = userDirectory
        self.projectRecipesDirectory = URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(".moka/workflows", isDirectory: true)
        reload()
    }

    // MARK: Queries

    public var roles: [WorkflowRole] { rolesByID.values.map(\.role).sorted { $0.id < $1.id } }
    public func role(_ id: String) -> WorkflowRole? { rolesByID[id]?.role }
    public func roleScope(_ id: String) -> WorkflowScope? { rolesByID[id]?.scope }
    /// The role `id` as `scope` declares it, shadowed or not.
    public func role(_ id: String, in scope: WorkflowScope) -> WorkflowRole? { rolesByScope[scope]?[id] }

    public func effective(named name: String) -> RecipeEntry? {
        recipes.first { $0.name == name && $0.recipe != nil }
    }

    // MARK: Loading

    public func reload() {
        var entries: [RecipeEntry] = []
        entries += loadRecipes(in: projectRecipesDirectory, scope: .project)
        entries += loadRecipes(in: userDirectory, scope: .user)
        for item in (try? BuiltInResources.recipes()) ?? [] {
            entries.append(makeEntry(name: item.name, scope: .builtIn, url: nil, text: item.text))
        }
        entries.sort { ($0.scope, $0.name) < ($1.scope, $1.name) }
        var seen = Set<String>()
        for i in entries.indices where entries[i].recipe != nil {
            entries[i].isShadowed = !seen.insert(entries[i].name).inserted
        }
        recipes = entries

        // Lowest precedence first: a later scope's role replaces an earlier one's.
        let found: [(WorkflowScope, [WorkflowRole])] = [(.builtIn, (try? BuiltInResources.roles()) ?? []),
                                                       (.user, loadRoles(in: userRolesDirectory)),
                                                       (.project, loadRoles(in: projectRolesDirectory))]
        var roles: [String: (role: WorkflowRole, scope: WorkflowScope)] = [:]
        var byScope: [WorkflowScope: [String: WorkflowRole]] = [:]
        for (scope, list) in found {
            for role in list {
                roles[role.id] = (role, scope)
                byScope[scope, default: [:]][role.id] = role
            }
        }
        rolesByID = roles
        rolesByScope = byScope
        // A folder may have appeared (or gone) since the watch was set up: watch what exists now.
        if onChange != nil { armSources() }
    }

    private func loadRecipes(in dir: URL, scope: WorkflowScope) -> [RecipeEntry] {
        files(in: dir, suffix: Self.recipeSuffix).map { url in
            let stem = String(url.lastPathComponent.dropLast(Self.recipeSuffix.count))
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return makeEntry(name: stem, scope: scope, url: url, text: text)
        }
    }

    private func makeEntry(name: String, scope: WorkflowScope, url: URL?, text: String) -> RecipeEntry {
        switch Self.parse(Data(text.utf8), name: name) {
        case .success(let recipe):
            return RecipeEntry(name: name, scope: scope, url: url, text: text, recipe: recipe, error: nil)
        case .failure(let error):
            return RecipeEntry(name: name, scope: scope, url: url, text: text, recipe: nil, error: error.message)
        }
    }

    struct ParseError: Error { var message: String }

    /// The recipe in a file named `name`, or why it cannot be loaded (bad JSON, or another name inside).
    static func parse(_ data: Data, name: String) -> Result<WorkflowRecipe, ParseError> {
        do {
            let recipe = try RecipeCoding.decode(data)
            guard recipe.name == name else {
                return .failure(ParseError(message: "Recipe name “\(recipe.name)” does not match its file name “\(name)”"))
            }
            return .success(recipe)
        } catch {
            return .failure(ParseError(message: error.localizedDescription))
        }
    }

    private func loadRoles(in dir: URL) -> [WorkflowRole] {
        files(in: dir, suffix: Self.roleSuffix).compactMap { url in
            let stem = String(url.lastPathComponent.dropLast(Self.roleSuffix.count))
            do {
                let role = try JSONDecoder().decode(WorkflowRole.self, from: Data(contentsOf: url))
                guard role.id == stem else {
                    Self.log.error("Skipping role \(url.path, privacy: .public): id does not match file name")
                    return nil
                }
                return role
            } catch {
                Self.log.error("Skipping role \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
    }

    private func files(in dir: URL, suffix: String) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { $0.hasSuffix(suffix) }.sorted().map { dir.appendingPathComponent($0) }
    }

    // MARK: Writing

    /// Writes the recipe atomically, stably formatted, and returns the bytes written.
    @discardableResult
    public func save(_ r: WorkflowRecipe, to url: URL) throws -> Data {
        let data = try RecipeCoding.encode(r)
        try data.write(to: url, options: .atomic)
        return data
    }

    /// Writes the role to `<id>.role.json` in the scope's roles folder (the project's by default), atomically and stably
    /// formatted. Built-in roles are not written. The roles are not reloaded.
    @discardableResult
    public func saveRole(_ role: WorkflowRole, scope: WorkflowScope = .project) throws -> URL {
        let dir = try rolesDirectory(scope, id: role.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(role.id)\(Self.roleSuffix)")
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try e.encode(role)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Deletes the scope's file of role `id`; a role with that id in a lower scope then applies. The roles are not
    /// reloaded.
    public func deleteRole(_ id: String, scope: WorkflowScope) throws {
        let dir = try rolesDirectory(scope, id: id)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("\(id)\(Self.roleSuffix)"))
    }

    /// The folder of the scope's role files; refused for built-in roles and for an id that is no file name.
    private func rolesDirectory(_ scope: WorkflowScope, id: String) throws -> URL {
        guard RecipeValidator.isValidID(id) else { throw WorkflowLibraryError.invalidRoleID(id) }
        switch scope {
        case .project: return projectRolesDirectory
        case .user: return userRolesDirectory
        case .builtIn: throw WorkflowLibraryError.readOnlyRole(id)
        }
    }

    public func duplicateToProject(_ entry: RecipeEntry, as name: String) throws -> URL {
        guard var recipe = entry.recipe else { throw WorkflowLibraryError.invalidRecipe(entry.name) }
        let url = try newProjectURL(name)
        recipe.name = name
        try save(recipe, to: url)
        return url
    }

    /// Renames a project or user recipe: its file moves to `<name>.workflow.json` in the same folder (refused when that
    /// file exists), with the new name inside. Built-in recipes and files that do not parse are not renamed. A name
    /// used in another scope is allowed: precedence applies as for any recipe (a project recipe named like a built-in
    /// shadows it). The recipes are not reloaded.
    @discardableResult
    public func rename(_ entry: RecipeEntry, to name: String) throws -> RecipeEntry {
        guard entry.scope != .builtIn, let url = entry.url else { throw WorkflowLibraryError.notRenamable(entry.name) }
        guard RecipeValidator.isValidID(name) else {
            throw WorkflowLibraryError.invalidName(name)
        }
        guard case .success(var recipe) = Self.parse(try Data(contentsOf: url), name: entry.name) else {
            throw WorkflowLibraryError.invalidRecipe(entry.name)
        }
        let target = url.deletingLastPathComponent().appendingPathComponent("\(name)\(Self.recipeSuffix)")
        if FileManager.default.fileExists(atPath: target.path) { throw WorkflowLibraryError.alreadyExists(target) }
        // The move itself refuses a target that appeared meanwhile; the new name is then written over the moved file.
        try FileManager.default.moveItem(at: url, to: target)
        recipe.name = name
        do {
            let data = try save(recipe, to: target)
            return RecipeEntry(name: name, scope: entry.scope, url: target, text: String(decoding: data, as: UTF8.self),
                               recipe: recipe, error: nil)
        } catch {
            do {
                try FileManager.default.moveItem(at: target, to: url)
            } catch let rollback {
                Self.log.error("""
                    Renaming \(url.path, privacy: .public) failed and it stays at \(target.path, privacy: .public): \
                    \(rollback.localizedDescription, privacy: .public)
                    """)
            }
            throw error
        }
    }

    /// Deletes the file of the recipe with the scoped id `<scope>/<name>`: only that scope's file, so a recipe of the
    /// same name in a lower scope then applies. A built-in recipe, or an id that is no file-backed recipe of the
    /// library as it stands, is refused; a file that does not parse is deleted like any other. Only a file goes: a
    /// folder that took a recipe's name (it is listed as an invalid recipe) is refused, and so is whatever the path
    /// became since the recipes were read. The recipes are not reloaded.
    public func deleteRecipe(id: String) throws {
        let entry = recipes.first { $0.id == id }
        guard let entry, entry.scope != .builtIn, let url = entry.url else {
            throw WorkflowLibraryError.notDeletable(entry?.name ?? id)
        }
        // `unlink` takes a file and nothing else: a directory fails instead of going with everything in it.
        var failure: Int32 = 0
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { failure = EINVAL; return }
            if unlink(path) != 0 { failure = errno }
        }
        guard failure == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure),
                          userInfo: [NSFilePathErrorKey: url.path,
                                     NSLocalizedDescriptionKey: String(cString: strerror(failure))])
        }
    }

    public func newProjectRecipe(name: String) throws -> URL {
        let url = try newProjectURL(name)
        try save(WorkflowRecipe(version: 1, name: name, description: nil, inputs: [:], steps: []), to: url)
        return url
    }

    /// The new project recipe file for `name`; refused for a name that is no recipe name (it names the file) and for
    /// a file that exists.
    private func newProjectURL(_ name: String) throws -> URL {
        guard RecipeValidator.isValidID(name) else { throw WorkflowLibraryError.invalidName(name) }
        try FileManager.default.createDirectory(at: projectRecipesDirectory, withIntermediateDirectories: true)
        let url = projectRecipesDirectory.appendingPathComponent("\(name)\(Self.recipeSuffix)")
        if FileManager.default.fileExists(atPath: url.path) { throw WorkflowLibraryError.alreadyExists(url) }
        return url
    }

    // MARK: Watching

    public func startWatching(_ onChange: @escaping () -> Void) {
        stopWatching()
        self.onChange = onChange
        armSources()
    }

    public func stopWatching() {
        debounce?.cancel()
        debounce = nil
        sources.values.forEach { $0.source.cancel() }
        sources = [:]
        onChange = nil
    }

    /// Watches the recipe and role folders. A folder that does not exist yet is watched through its nearest existing
    /// ancestor (`.moka`, then the project root), so its creation reloads the library, and the reload watches it.
    /// A folder already watched keeps its source (an event it has not delivered yet is not lost); a folder that was
    /// replaced (another inode at its path) gets a new one.
    private func armSources() {
        var watched: [String: UInt64] = [:]
        for dir in [projectRecipesDirectory, projectRolesDirectory, userDirectory, userRolesDirectory] {
            var candidate = dir.standardizedFileURL
            while !FileManager.default.fileExists(atPath: candidate.path), candidate.pathComponents.count > 1 {
                candidate.deleteLastPathComponent()
            }
            var info = stat()
            if stat(candidate.path, &info) == 0 { watched[candidate.path] = UInt64(info.st_ino) }
        }
        for (path, entry) in sources where watched[path] != entry.inode {
            entry.source.cancel()
            sources[path] = nil
        }
        for (path, inode) in watched where sources[path] == nil {
            let fd = open(path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .delete, .rename, .extend], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.scheduleReload() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources[path] = (source, inode)
        }
    }

    private func scheduleReload() {
        debounce?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let onChange = self.onChange else { return }
                self.reload() // and watches the folders as they are now
                onChange()
            }
        }
        debounce = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: item)
    }
}
