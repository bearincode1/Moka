import Foundation

/// Walks a project's files, whatever its size: about half the time of `FileManager`'s enumerator.
public enum FileWalk {
    /// Visits every regular file under `root` with its path relative to it, leaving out what `excluded` names, by name
    /// ("node_modules") or by path ("var/cache"). Links are not followed. `visit` returns false to stop.
    /// For a folder inside the project, `base` is its own path there with a "/" at the end: `excluded` counts from the project.
    public static func files(in root: String, base: String = "", excluded: Set<String>, visit: (String) -> Bool) {
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
        defer { free(argv[0]) }
        guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return }
        defer { fts_close(fts) }
        let skip = root.utf8.count + (root.hasSuffix("/") ? 0 : 1)
        while let entry = fts_read(fts) {
            let info = Int32(entry.pointee.fts_info)
            guard entry.pointee.fts_level > 0, info == FTS_D || info == FTS_F else { continue }
            let rel = String(cString: entry.pointee.fts_path + skip)
            let name = rel.utf8.lastIndex(of: 47).map { String(rel[rel.utf8.index(after: $0)...]) } ?? rel
            if excluded.contains(name) || excluded.contains(base + rel) {
                if info == FTS_D { fts_set(fts, entry, FTS_SKIP) }
                continue
            }
            if info == FTS_F, !visit(rel) { return }
        }
    }
}
