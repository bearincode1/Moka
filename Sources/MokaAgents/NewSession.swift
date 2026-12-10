import AppKit
import MokaCore
import MokaTasks

/// Something attached to the first prompt of a session.
public struct Attachment: Hashable {
    public enum Kind: String, Hashable { case file, selection, symbol, commit }
    public var kind: Kind
    public var label: String
    public var block: ContentBlock
    /// For a selection, its file's name and lines (`chipName`).
    var lines: (file: String, start: Int, end: Int)?
    public init(kind: Kind, label: String, block: ContentBlock) { self.kind = kind; self.label = label; self.block = block }
    public static func == (a: Attachment, b: Attachment) -> Bool { a.kind == b.kind && a.label == b.label && a.block == b.block }
    public func hash(into h: inout Hasher) { h.combine(kind); h.combine(label); h.combine(block) }

    /// What a chip and the transcript show: `Cart.php:40–58` for a selection, the file name for a file, else the label.
    public var chipName: String {
        if let l = lines { return l.start == l.end ? "\(l.file):\(l.start)" : "\(l.file):\(l.start)–\(l.end)" }
        if kind == .file { return (label as NSString).lastPathComponent }
        return label
    }

    static func relative(_ path: String, root: String?) -> String {
        guard let root, path.hasPrefix(root + "/") else { return (path as NSString).abbreviatingWithTildeInPath }
        return String(path.dropFirst(root.count + 1))
    }

    /// A file: `resource_link` to its `file://` URL.
    public static func file(path: String, root: String?) -> Attachment {
        let rel = relative(path, root: root)
        return Attachment(kind: .file, label: rel, block: .resourceLink(uri: URL(fileURLWithPath: path).absoluteString, name: rel))
    }

    /// An editor selection: an embedded `resource` with the text, labelled `@relpath#Lx-y`.
    public static func selection(path: String, root: String?, text: String, startLine: Int, endLine: Int) -> Attachment {
        let label = "@\(relative(path, root: root))#L\(startLine)-\(endLine)"
        var a = Attachment(kind: .selection, label: label,
                           block: .resource(uri: URL(fileURLWithPath: path).absoluteString, text: text, mimeType: nil))
        a.lines = ((path as NSString).lastPathComponent, startLine, endLine)
        return a
    }

    /// A symbol: `resource_link` to the file with a `#L<line>` fragment (1-based line).
    public static func symbol(name: String, path: String, line: Int) -> Attachment {
        Attachment(kind: .symbol, label: name, block: .resourceLink(uri: URL(fileURLWithPath: path).absoluteString + "#L\(line)", name: name))
    }

    /// A commit: `resource` with the text of `git show --stat <sha>`.
    public static func commit(sha: String, subject: String, showStat: String) -> Attachment {
        Attachment(kind: .commit, label: "\(sha.prefix(8)) \(subject)",
                   block: .resource(uri: "git:commit/\(sha)", text: showStat, mimeType: "text/plain"))
    }
}

public struct NewSessionRequest: Equatable {
    public var prompt: String
    public var attachments: [Attachment]
    public var profileID: String
    public var isolate: Bool
    public var mode: String?
    public var model: String?
    /// The thinking effort chosen for a conversation; nil for the agent's own.
    public var effort: String?
    /// The worktree the user is viewing: where a "current worktree" (non-isolated) session works.
    public var root: String?
    public var initialTitle: String?
    public var branchTitle: String?
    public var taskOrigin: TaskOrigin?
    public init(prompt: String, attachments: [Attachment], profileID: String, isolate: Bool = true, mode: String? = nil, model: String? = nil, effort: String? = nil, root: String? = nil,
                initialTitle: String? = nil, branchTitle: String? = nil, taskOrigin: TaskOrigin? = nil) {
        self.prompt = prompt; self.attachments = attachments; self.profileID = profileID; self.isolate = isolate; self.mode = mode
        self.model = model; self.effort = effort
        self.root = root; self.initialTitle = initialTitle; self.branchTitle = branchTitle; self.taskOrigin = taskOrigin
    }
}

public extension AgentProfile {
    /// True when the profile's executable resolves on the user PATH.
    var isInstalled: Bool { Shell.which(command) != nil }
}
