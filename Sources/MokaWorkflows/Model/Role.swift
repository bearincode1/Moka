import Foundation
import MokaCore

public enum RoleAccess: String, Codable, Sendable { case readOnly, write }

/// Where a recipe or role comes from. Declaration order is precedence order (project wins).
public enum WorkflowScope: String, Codable, Sendable, Comparable {
    case project, user, builtIn

    private var rank: Int {
        switch self {
        case .project: return 0
        case .user: return 1
        case .builtIn: return 2
        }
    }

    public static func < (a: WorkflowScope, b: WorkflowScope) -> Bool { a.rank < b.rank }
}

public struct WorkflowRole: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var description: String
    public var access: RoleAccess
    public var instructions: String
    public var profile: String?
    public var model: String?

    public init(id: String, name: String, description: String, access: RoleAccess, instructions: String,
                profile: String? = nil, model: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.access = access
        self.instructions = instructions
        self.profile = profile
        self.model = model
    }
}

public struct ResolvedAgent: Codable, Equatable, Hashable, Sendable {
    public var profileID: String
    public var model: String?
    public var warning: String?

    public init(profileID: String, model: String?, warning: String?) {
        self.profileID = profileID
        self.model = model
        self.warning = warning
    }
}

public enum RoleResolver {
    /// Step override, then the project's setting for the role, then the role file, then the default profile.
    /// A level whose profile is not installed is skipped together with its model; the first such level
    /// produces the warning.
    public static func resolve(role: WorkflowRole, stepProfile: String?, stepModel: String?,
                               projectSetting: FlowStageChoice?, defaultProfile: String,
                               profileExists: (String) -> Bool, profileName: (String) -> String) -> ResolvedAgent {
        let levels: [(profile: String?, model: String?)] = [
            (stepProfile, stepModel),
            (projectSetting?.profileID, projectSetting?.model),
            (role.profile, role.model),
        ]
        var missing: String?
        for level in levels {
            guard let p = level.profile, !p.isEmpty else { continue }
            if profileExists(p) {
                return ResolvedAgent(profileID: p, model: level.model, warning: warning(role, missing, profileName(p)))
            }
            if missing == nil { missing = p }
        }
        return ResolvedAgent(profileID: defaultProfile, model: nil,
                             warning: warning(role, missing, profileName(defaultProfile)))
    }

    private static func warning(_ role: WorkflowRole, _ missing: String?, _ usingName: String) -> String? {
        missing.map { "\(role.id): profile `\($0)` not installed, using \(usingName)" }
    }
}

/// Roles and recipes bundled with the app.
public enum BuiltInResources {
    public static func roles() throws -> [WorkflowRole] {
        try files(in: "roles", suffix: ".role.json").map { try JSONDecoder().decode(WorkflowRole.self, from: $0.data) }
    }

    /// Recipe texts keyed by file stem (the part before `.workflow.json`).
    public static func recipes() throws -> [(name: String, text: String)] {
        try files(in: "recipes", suffix: ".workflow.json").map {
            (name: $0.stem, text: String(decoding: $0.data, as: UTF8.self))
        }
    }

    private static func files(in folder: String, suffix: String) throws -> [(stem: String, data: Data)] {
        guard let base = Bundle.module.resourceURL?.appendingPathComponent("Resources").appendingPathComponent(folder) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: base.path).filter { $0.hasSuffix(suffix) }.sorted()
        return try names.map { (String($0.dropLast(suffix.count)), try Data(contentsOf: base.appendingPathComponent($0))) }
    }
}
