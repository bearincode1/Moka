import Foundation

/// Cheap line-start index kept in sync with the text via NSTextStorage edit notifications.
final class LineTable {
    private(set) var starts: [Int] = [0]
    private(set) var length = 0
    private var scratch = [UInt16](repeating: 0, count: 256)

    var lineCount: Int { starts.count }

    func reset(_ s: NSString) {
        length = s.length
        starts.removeAll(keepingCapacity: true)
        starts.append(0)
        if length == 0 { return }
        var buf = [UInt16](repeating: 0, count: length)
        s.getCharacters(&buf, range: NSRange(location: 0, length: length))
        for k in 0..<length where buf[k] == 10 { starts.append(k + 1) }
    }

    func update(_ s: NSString, edited: NSRange, delta: Int) {
        let oldLength = length
        length = s.length
        let oldStart = min(max(0, edited.location), oldLength)
        let oldEnd = min(max(oldStart, edited.location + edited.length - delta), oldLength)
        let first = line(of: oldStart)
        let lastOld = line(of: oldEnd)
        let lastOldEnd = lastOld + 1 < starts.count ? starts[lastOld + 1] - 1 : oldLength
        let regionStart = starts[first]
        let regionEnd = max(regionStart, min(length, lastOldEnd + delta))
        var newStarts = [regionStart]
        let len = regionEnd - regionStart
        if len > 0 {
            if scratch.count < len { scratch = [UInt16](repeating: 0, count: len + 256) }
            s.getCharacters(&scratch, range: NSRange(location: regionStart, length: len))
            for k in 0..<len where scratch[k] == 10 { newStarts.append(regionStart + k + 1) }
        }
        starts.replaceSubrange(first...lastOld, with: newStarts)
        if delta != 0 {
            var k = first + newStarts.count
            while k < starts.count { starts[k] += delta; k += 1 }
        }
    }

    /// Zero-based line containing the UTF-16 offset.
    func line(of offset: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    func offset(line: Int, character: Int) -> Int {
        let l = min(max(0, line), starts.count - 1)
        let start = starts[l]
        let end = l + 1 < starts.count ? starts[l + 1] - 1 : length
        return min(start + max(0, character), end)
    }

    func lineStart(_ line: Int) -> Int { starts[min(max(0, line), starts.count - 1)] }
}
