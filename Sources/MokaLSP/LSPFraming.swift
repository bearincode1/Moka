import Foundation

/// Incremental parser for `Content-Length` framed messages. Feed arbitrary chunks; get whole bodies back.
public struct LSPFrameParser {
    private var buffer = Data()
    public init() {}

    private static let separator = Data([13, 10, 13, 10])

    /// Appends bytes and returns every complete message body now available.
    public mutating func feed(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var out: [Data] = []
        while true {
            guard let sep = buffer.range(of: Self.separator) else {
                // Guard against junk without headers growing forever.
                if buffer.count > 1 << 20 { buffer.removeAll() }
                break
            }
            let headerData = buffer.subdata(in: buffer.startIndex..<sep.lowerBound)
            let header = String(decoding: headerData, as: UTF8.self)
            var length: Int?
            for line in header.split(whereSeparator: { $0.isNewline }) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                if line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "content-length" {
                    length = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
                }
            }
            guard let length, length >= 0 else {
                // Malformed header block: drop it and resync.
                buffer = Data(buffer.suffix(from: sep.upperBound))
                continue
            }
            let bodyStart = sep.upperBound
            guard buffer.endIndex - bodyStart >= length else { break }
            out.append(buffer.subdata(in: bodyStart..<(bodyStart + length)))
            buffer = Data(buffer.suffix(from: bodyStart + length))
        }
        return out
    }

    /// Wraps a JSON body in a frame.
    public static func frame(_ body: Data) -> Data {
        var d = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        d.append(body)
        return d
    }
}
