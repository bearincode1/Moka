import Foundation
import zlib

/// Minimal ZIP archive writer: stored (uncompressed) entries, CRC-32, fixed 1980-01-01 timestamp.
struct ZipWriter {
    private struct Entry { let name: Data; let crc: UInt32; let size: UInt32; let offset: UInt32 }
    private var body = Data()
    private var entries: [Entry] = []

    private static let dosDate: UInt16 = (0 << 9) | (1 << 5) | 1   // 1980-01-01
    private static let dosTime: UInt16 = 0
    private static let utf8Flag: UInt16 = 1 << 11

    mutating func add(path: String, data: Data) {
        let name = Data(path.utf8)
        let crc = data.withUnsafeBytes { buf -> UInt32 in
            UInt32(zlib.crc32(0, buf.bindMemory(to: UInt8.self).baseAddress, uInt(buf.count)))
        }
        let entry = Entry(name: name, crc: crc, size: UInt32(data.count), offset: UInt32(body.count))
        entries.append(entry)
        body.le32(0x04034b50); body.le16(20); body.le16(Self.utf8Flag); body.le16(0)
        body.le16(Self.dosTime); body.le16(Self.dosDate)
        body.le32(crc); body.le32(entry.size); body.le32(entry.size)
        body.le16(UInt16(name.count)); body.le16(0)
        body.append(name); body.append(data)
    }

    func finish() -> Data {
        var out = body
        let dirStart = UInt32(out.count)
        for e in entries {
            out.le32(0x02014b50); out.le16(20); out.le16(20); out.le16(Self.utf8Flag); out.le16(0)
            out.le16(Self.dosTime); out.le16(Self.dosDate)
            out.le32(e.crc); out.le32(e.size); out.le32(e.size)
            out.le16(UInt16(e.name.count)); out.le16(0); out.le16(0); out.le16(0); out.le16(0)
            out.le32(0); out.le32(e.offset)
            out.append(e.name)
        }
        let dirSize = UInt32(out.count) - dirStart
        out.le32(0x06054b50); out.le16(0); out.le16(0)
        out.le16(UInt16(entries.count)); out.le16(UInt16(entries.count))
        out.le32(dirSize); out.le32(dirStart); out.le16(0)
        return out
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { append(UInt8(v & 0xff)); append(UInt8(v >> 8)) }
    mutating func le32(_ v: UInt32) { le16(UInt16(v & 0xffff)); le16(UInt16(v >> 16)) }
}
