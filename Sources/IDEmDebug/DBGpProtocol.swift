import Foundation

// MARK: - Public models

public struct PathMapping: Codable, Hashable, Sendable {
    public var serverPath: String
    public var localPath: String
    public init(serverPath: String, localPath: String) {
        self.serverPath = serverPath
        self.localPath = localPath
    }
}

public struct Breakpoint: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var path: String          // local absolute path
    public var line: Int             // zero-based
    public var condition: String?
    public var enabled: Bool
    public init(id: UUID = UUID(), path: String, line: Int, condition: String? = nil, enabled: Bool = true) {
        self.id = id; self.path = path; self.line = line; self.condition = condition; self.enabled = enabled
    }
}

public struct StackFrame: Sendable, Hashable {
    public var level: Int
    public var function: String
    public var path: String          // local, mapped
    public var line: Int             // zero-based
    public init(level: Int, function: String, path: String, line: Int) {
        self.level = level; self.function = function; self.path = path; self.line = line
    }
}

public struct DebugVariable: Sendable, Hashable, Identifiable {
    public var id: String            // fullname
    public var name: String
    public var fullName: String
    public var type: String
    public var className: String?
    public var value: String?
    public var hasChildren: Bool
    public var numChildren: Int
    public var page: Int
    /// Context the variable was read from (0 locals, 1 superglobals, 2 constants).
    public var context: Int
    public init(name: String, fullName: String, type: String, className: String? = nil, value: String? = nil,
                hasChildren: Bool = false, numChildren: Int = 0, page: Int = 0, context: Int = 0) {
        self.id = fullName; self.name = name; self.fullName = fullName; self.type = type
        self.className = className; self.value = value; self.hasChildren = hasChildren
        self.numChildren = numChildren; self.page = page; self.context = context
    }
}

public enum DebugState: Equatable, Sendable {
    case idle, listening, connected, running, paused(path: String, line: Int), stopped, failed(String)
}

public enum DebugError: Error, LocalizedError {
    case notConnected, notPaused, timeout
    case engine(code: Int, message: String)
    case invalidResponse(String)
    public var errorDescription: String? {
        switch self {
        case .notConnected: return "No active debug session."
        case .notPaused: return "The script is not paused."
        case .timeout: return "The debugger did not answer in time."
        case .engine(let c, let m): return "Xdebug error \(c): \(m)"
        case .invalidResponse(let s): return "Invalid debugger response: \(s)"
        }
    }
}

// MARK: - Packet framing

/// Splits the `<length>\0<xml>\0` stream coming from Xdebug into XML strings.
struct PacketParser {
    private var buffer = Data()

    mutating func feed(_ data: Data) -> [String] {
        buffer.append(data)
        var out: [String] = []
        while true {
            guard let nul = buffer.firstIndex(of: 0) else { break }
            let lenData = buffer[buffer.startIndex..<nul]
            guard let lenStr = String(data: lenData, encoding: .ascii), let len = Int(lenStr) else {
                // Garbage: drop up to and including the NUL to resynchronise.
                buffer.removeSubrange(buffer.startIndex...nul)
                continue
            }
            let bodyStart = buffer.index(after: nul)
            let available = buffer.distance(from: bodyStart, to: buffer.endIndex)
            if available < len + 1 { break }
            let bodyEnd = buffer.index(bodyStart, offsetBy: len)
            if let s = String(data: buffer[bodyStart..<bodyEnd], encoding: .utf8) { out.append(s) }
            buffer.removeSubrange(buffer.startIndex...bodyEnd) // includes trailing NUL
        }
        return out
    }
}

// MARK: - Commands

enum DBGpCommand {
    static func quote(_ s: String) -> String {
        if !s.isEmpty && !s.contains(where: { $0 == " " || $0 == "\"" || $0 == "\\" || $0 == "\t" }) { return s }
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func encode(_ name: String, txid: Int, args: [String] = [], data: String? = nil) -> Data {
        var s = "\(name) -i \(txid)"
        for a in args { s += " " + a }
        if let data { s += " -- " + Data(data.utf8).base64EncodedString() }
        var d = Data(s.utf8)
        d.append(0)
        return d
    }
}

// MARK: - XML tree

final class DBGpNode {
    var name: String
    var attributes: [String: String]
    var children: [DBGpNode] = []
    var text: String = ""
    init(name: String, attributes: [String: String]) { self.name = name; self.attributes = attributes }

    func attr(_ k: String) -> String? { attributes[k] }
    func child(_ n: String) -> DBGpNode? { children.first { $0.name == n } }
    func children(named n: String) -> [DBGpNode] { children.filter { $0.name == n } }
    var decodedText: String {
        if attributes["encoding"] == "base64" { return decodeBase64(text) }
        return text
    }
}

func decodeBase64(_ s: String) -> String {
    let t = s.filter { !$0.isWhitespace }
    guard let d = Data(base64Encoded: t) else { return s }
    return String(decoding: d, as: UTF8.self)
}

final class DBGpXMLParser: NSObject, XMLParserDelegate {
    private var root: DBGpNode?
    private var stack: [DBGpNode] = []

    static func parse(_ xml: String) throws -> DBGpNode {
        let p = DBGpXMLParser()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = p
        parser.shouldProcessNamespaces = false
        guard parser.parse(), let root = p.root else {
            throw DebugError.invalidResponse(parser.parserError?.localizedDescription ?? "parse error")
        }
        return root
    }

    private static func strip(_ n: String) -> String {
        if let r = n.range(of: ":") { return String(n[r.upperBound...]) }
        return n
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        var attrs: [String: String] = [:]
        for (k, v) in attributeDict { attrs[Self.strip(k)] = v }
        let node = DBGpNode(name: Self.strip(elementName), attributes: attrs)
        if let top = stack.last { top.children.append(node) } else { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
    }
}

// MARK: - Response decoding

enum DBGpDecoder {
    static func errorIfAny(_ node: DBGpNode) -> DebugError? {
        guard let e = node.child("error") else { return nil }
        let code = Int(e.attr("code") ?? "") ?? 0
        let msg = e.child("message")?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
        return .engine(code: code, message: msg)
    }

    static func frames(from node: DBGpNode, mapper: PathMapper) -> [StackFrame] {
        node.children(named: "stack").map { s in
            let uri = s.attr("filename") ?? ""
            return StackFrame(level: Int(s.attr("level") ?? "") ?? 0,
                              function: s.attr("where") ?? "{main}",
                              path: mapper.toLocal(PathMapper.path(fromURI: uri)),
                              line: max(0, (Int(s.attr("lineno") ?? "") ?? 1) - 1))
        }
    }

    static func property(_ n: DBGpNode, context: Int) -> DebugVariable {
        func dec(_ s: String?, _ enc: String?) -> String? {
            guard let s else { return nil }
            return enc == "base64" ? decodeBase64(s) : s
        }
        let name = dec(n.attr("name"), n.attr("name_encoding")) ?? ""
        var full = dec(n.attr("fullname"), n.attr("fullname_encoding"))
        if full == nil, let fc = n.child("fullname") { full = fc.decodedText }
        let fullName = full ?? name
        let type = n.attr("type") ?? "string"
        let cls = n.attr("classname")
        let numChildren = Int(n.attr("numchildren") ?? "") ?? 0
        let hasChildren = n.attr("children") == "1" || numChildren > 0
        let raw = n.decodedText
        let value: String?
        switch type {
        case "string":
            let size = Int(n.attr("size") ?? "") ?? raw.utf8.count
            value = "\"" + raw + "\"" + (size > raw.utf8.count ? "…" : "")
        case "array": value = "array(\(numChildren))"
        case "object": value = cls ?? "object"
        case "null": value = "null"
        case "uninitialized": value = nil
        case "bool": value = (raw == "1" || raw.lowercased() == "true") ? "true" : "false"
        default: value = raw
        }
        return DebugVariable(name: name, fullName: fullName, type: type, className: cls, value: value,
                             hasChildren: hasChildren, numChildren: numChildren,
                             page: Int(n.attr("page") ?? "") ?? 0, context: context)
    }
}

// MARK: - Path mapping

struct PathMapper {
    var mappings: [PathMapping]

    private static func norm(_ p: String) -> String {
        var s = p
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }
    private static func replace(_ path: String, from: String, to: String) -> String? {
        let f = norm(from)
        guard !f.isEmpty else { return nil }
        if path == f { return norm(to) }
        if f == "/" { return norm(to) + path }
        if path.hasPrefix(f + "/") { return norm(to) + String(path.dropFirst(f.count)) }
        return nil
    }

    func toLocal(_ serverPath: String) -> String {
        let best = mappings.filter { Self.replace(serverPath, from: $0.serverPath, to: $0.localPath) != nil }
            .max { Self.norm($0.serverPath).count < Self.norm($1.serverPath).count }
        if let best, let r = Self.replace(serverPath, from: best.serverPath, to: best.localPath) { return r }
        return serverPath
    }

    func toServer(_ localPath: String) -> String {
        let best = mappings.filter { Self.replace(localPath, from: $0.localPath, to: $0.serverPath) != nil }
            .max { Self.norm($0.localPath).count < Self.norm($1.localPath).count }
        if let best, let r = Self.replace(localPath, from: best.localPath, to: best.serverPath) { return r }
        return localPath
    }

    static func path(fromURI uri: String) -> String {
        guard uri.hasPrefix("file://") else { return uri }
        var p = String(uri.dropFirst("file://".count))
        p = p.removingPercentEncoding ?? p
        // file:///C:/x -> C:/x
        if p.count >= 3, p.hasPrefix("/"), Array(p)[2] == ":" { p.removeFirst() }
        return p
    }

    static func uri(forPath path: String) -> String {
        "file://" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
    }
}
