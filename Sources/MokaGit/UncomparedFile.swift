import Foundation

/// Why a changed file has no diff to look at. Every viewer says it in the same words.
public enum UncomparedFile: Equatable, Sendable {
    case binary, tooLarge, unreadable

    /// The longest version, in bytes, a viewer compares.
    public static let largest = 4 << 20

    public var message: String {
        switch self {
        case .binary: return "Binary file: there is no text to compare."
        case .tooLarge: return "This file is too large to compare here."
        case .unreadable: return "This file could not be read."
        }
    }

    /// Nil when both versions are text of a size that can be compared; a missing one could not be read.
    public static func reason(old: String?, new: String?) -> Self? {
        guard let old, let new else { return .unreadable }
        if max(old.utf8.count, new.utf8.count) > largest { return .tooLarge }
        return old.utf8.contains(0) || new.utf8.contains(0) ? .binary : nil
    }
}
