import Foundation

/// POSIX shell quoting for the commands typed into the Terminal.
public enum ShellQuote {
    private static let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/:@=+-")

    /// The string bare when it is only safe characters, otherwise in single quotes.
    public static func quote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Where Open Shell goes.
public enum ShellTarget: Equatable, Sendable {
    case pod(context: String, namespace: String, pod: String, container: String)
    case docker(container: String)

    /// Runs bash when the image has it, else sh.
    static let remoteShell = "sh -c 'command -v bash >/dev/null && exec bash || exec sh'"

    /// The line typed into the Terminal tab. `exec` makes the remote session replace the tab's local shell,
    /// so leaving the pod ends the tab.
    public var command: String {
        let q = ShellQuote.quote
        switch self {
        case let .pod(context, namespace, pod, container):
            return "exec kubectl --context \(q(context)) -n \(q(namespace)) exec -it \(q(pod)) -c \(q(container)) -- \(Self.remoteShell)"
        case let .docker(container):
            return "exec docker exec -it \(q(container)) \(Self.remoteShell)"
        }
    }

    public var tabTitle: String {
        switch self {
        case let .pod(_, _, pod, _): return shortTitle(pod)
        case let .docker(container): return shortTitle(container)
        }
    }

    public var isProduction: Bool {
        if case let .pod(context, _, _, _) = self { return isProductionContext(context) }
        return false
    }
}

/// A short tab title for a pod or container name: hash-like segments (6+ lowercase letters or digits, with a digit),
/// except the last segment, become their first 4 characters and "…". At most 30 characters.
public func shortTitle(_ name: String) -> String {
    var parts = name.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
    for i in parts.indices.dropLast() {
        let p = parts[i]
        let hashLike = p.count >= 6 && p.allSatisfy { ($0.isLetter && $0.isLowercase && $0.isASCII) || $0.isNumber }
            && p.contains(where: \.isNumber)
        if hashLike { parts[i] = String(p.prefix(4)) + "…" }
    }
    let joined = parts.joined(separator: "-")
    return joined.count > 30 ? String(joined.prefix(29)) + "…" : joined
}
