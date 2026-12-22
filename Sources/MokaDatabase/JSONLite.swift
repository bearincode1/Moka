import Foundation

/// Minimal JSON parser that keeps number tokens verbatim (needed for exact decimals / UInt64 rendering).
indirect enum JSONLite: Equatable {
    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([JSONLite])
    case object([(String, JSONLite)])

    static func == (a: JSONLite, b: JSONLite) -> Bool { a.render() == b.render() }

    /// Display form for result grids: strings raw, null -> nil, composites as compact JSON.
    var display: String? {
        switch self {
        case .null: return nil
        case .string(let s): return s
        default: return render()
        }
    }

    func render() -> String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n
        case .string(let s): return ResultExport.jsonString(s)
        case .array(let a): return "[" + a.map { $0.render() }.joined(separator: ",") + "]"
        case .object(let o): return "{" + o.map { ResultExport.jsonString($0.0) + ":" + $0.1.render() }.joined(separator: ",") + "}"
        }
    }

    struct ParseError: Error { var message: String }

    static func parse(_ text: Substring.UTF8View) throws -> JSONLite {
        var p = Parser(bytes: Array(text))
        let v = try p.value()
        return v
    }
    static func parse(_ s: String) throws -> JSONLite { try parse(s[...].utf8) }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0
        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func ws() { while i < bytes.count, [32, 9, 10, 13].contains(bytes[i]) { i += 1 } }

        mutating func value() throws -> JSONLite {
            ws()
            guard i < bytes.count else { throw ParseError(message: "unexpected end") }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1; var items: [(String, JSONLite)] = []
                ws()
                if i < bytes.count, bytes[i] == UInt8(ascii: "}") { i += 1; return .object(items) }
                while true {
                    ws()
                    guard case .string(let k) = try value() else { throw ParseError(message: "bad key") }
                    ws()
                    guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw ParseError(message: "expected :") }
                    i += 1
                    items.append((k, try value()))
                    ws()
                    guard i < bytes.count else { throw ParseError(message: "unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "}") { i += 1; return .object(items) }
                    throw ParseError(message: "bad object")
                }
            case UInt8(ascii: "["):
                i += 1; var items: [JSONLite] = []
                ws()
                if i < bytes.count, bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
                while true {
                    items.append(try value())
                    ws()
                    guard i < bytes.count else { throw ParseError(message: "unexpected end") }
                    if bytes[i] == UInt8(ascii: ",") { i += 1; continue }
                    if bytes[i] == UInt8(ascii: "]") { i += 1; return .array(items) }
                    throw ParseError(message: "bad array")
                }
            case UInt8(ascii: "\""):
                return .string(try string())
            case UInt8(ascii: "t"): i += 4; return .bool(true)
            case UInt8(ascii: "f"): i += 5; return .bool(false)
            case UInt8(ascii: "n"): i += 4; return .null
            default:
                let s = i
                while i < bytes.count, !([44, 93, 125, 32, 10, 13, 9].contains(bytes[i])) { i += 1 }
                guard i > s else { throw ParseError(message: "bad token") }
                return .number(String(decoding: bytes[s..<i], as: UTF8.self))
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard i + 4 <= bytes.count, let v = UInt32(String(decoding: bytes[i..<i + 4], as: UTF8.self), radix: 16) else {
                throw ParseError(message: "bad escape")
            }
            i += 4
            return v
        }

        mutating func string() throws -> String {
            i += 1
            var out = [UInt8]()
            while i < bytes.count {
                let c = bytes[i]
                if c == UInt8(ascii: "\"") { i += 1; return String(decoding: out, as: UTF8.self) }
                if c == UInt8(ascii: "\\") {
                    i += 1
                    guard i < bytes.count else { break }
                    let e = bytes[i]; i += 1
                    switch e {
                    case UInt8(ascii: "n"): out.append(10)
                    case UInt8(ascii: "t"): out.append(9)
                    case UInt8(ascii: "r"): out.append(13)
                    case UInt8(ascii: "b"): out.append(8)
                    case UInt8(ascii: "f"): out.append(12)
                    case UInt8(ascii: "u"):
                        var cp = try hex4()
                        if (0xD800..<0xDC00).contains(cp), i + 1 < bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                            i += 2
                            let lo = try hex4()
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
                        }
                        out.append(contentsOf: Array(String(Unicode.Scalar(cp) ?? "\u{FFFD}").utf8))
                    default: out.append(e)
                    }
                } else { out.append(c); i += 1 }
            }
            throw ParseError(message: "unterminated string")
        }
    }
}

extension JSONLite {
    /// Valid JSON with line breaks and indentation; every token stays as it was written. nil when `s` is not JSON.
    static func pretty(_ s: String) -> String? {
        guard (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: [.fragmentsAllowed])) != nil else { return nil }
        var out: [UInt8] = []
        let bytes = Array(s.utf8)
        out.reserveCapacity(bytes.count * 2)
        var depth = 0, i = 0
        func line() { out.append(10); out.append(contentsOf: repeatElement(32, count: depth * 2)) }
        func next(_ from: Int) -> Int { var j = from; while j < bytes.count, [32, 9, 10, 13].contains(bytes[j]) { j += 1 }; return j }
        while i < bytes.count {
            let c = bytes[i]
            switch c {
            case 34:
                out.append(c); i += 1
                while i < bytes.count {
                    out.append(bytes[i])
                    if bytes[i] == 92, i + 1 < bytes.count { out.append(bytes[i + 1]); i += 2; continue }
                    i += 1
                    if out.last == 34 { break }
                }
                continue
            case 123, 91:
                out.append(c)
                let j = next(i + 1)
                if j < bytes.count, bytes[j] == c + 2 { out.append(bytes[j]); i = j + 1; continue }
                depth += 1; line()
            case 125, 93: depth -= 1; line(); out.append(c)
            case 44: out.append(c); line()
            case 58: out.append(c); out.append(32)
            case 32, 9, 10, 13: break
            default: out.append(c)
            }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}
