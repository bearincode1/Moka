import Foundation

/// What changed on disk, as the file system tells it: file by file, except for a folder that came whole.
public struct FileChanges: Sendable, ExpressibleByArrayLiteral {
    /// Files and folders that were written, made, moved or removed (absolute paths).
    public var paths: [String]
    /// The folders among them that were moved or cloned into place: nothing else tells what is in them.
    public var whole: Set<String>
    /// Names nothing goes by any more though the disk still finds a file for them: only the case of a letter changed.
    public var gone: [String]
    /// Folders where too much changed at once to name each file: anything in them may have.
    public var unlisted: [String]

    public init(_ paths: [String], whole: Set<String> = [], gone: [String] = [], unlisted: [String] = []) {
        self.paths = paths; self.whole = whole; self.gone = gone; self.unlisted = unlisted
    }
    public init(arrayLiteral paths: String...) { self.init(paths) }

    public var isEmpty: Bool { paths.isEmpty && gone.isEmpty && unlisted.isEmpty }

    /// Whether `path` is one of `folders` or inside one, whatever their number.
    public static func isInside(_ path: String, _ folders: Set<String>) -> Bool {
        guard !folders.isEmpty else { return false }
        var rest = path[...]
        while !rest.isEmpty {
            if folders.contains(String(rest)) { return true }
            guard let slash = rest.utf8.lastIndex(of: 47) else { return false }
            rest = rest[..<slash]
        }
        return false
    }
}
