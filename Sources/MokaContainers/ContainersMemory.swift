import Foundation

/// The last context, and the last namespace per context, used in a project. Kept in `UserDefaults` (personal),
/// never in `.moka/project.json` (shared with the team).
public struct ContainersMemory: @unchecked Sendable {
    let projectID: String
    let defaults: UserDefaults

    public init(projectID: String, defaults: UserDefaults = .standard) {
        self.projectID = projectID
        self.defaults = defaults
    }

    private var prefix: String { "MokaContainers:\(projectID)" }

    public var context: String? {
        get { defaults.string(forKey: "\(prefix):context") }
        nonmutating set { defaults.set(newValue, forKey: "\(prefix):context") }
    }

    public func namespace(for context: String) -> String? { defaults.string(forKey: "\(prefix):namespace:\(context)") }

    public func setNamespace(_ ns: String, for context: String) { defaults.set(ns, forKey: "\(prefix):namespace:\(context)") }

    /// Every key this project uses (for cleanup).
    public func removeAll() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix + ":") { defaults.removeObject(forKey: key) }
    }
}
