import Foundation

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
