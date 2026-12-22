import Foundation

/// One version of a file as the diffs read it: its lines without their endings, and what the endings were.
public struct DiffText: Sendable, Equatable {
    public enum Ending: Sendable {
        case unix, windows
        public var name: String { self == .unix ? "LF" : "CRLF" }
    }

    public let lines: [Substring]
    /// Whether the last line ends with a line break. True for an empty file, which misses nothing.
    public let endsWithNewline: Bool
    /// The line ending most lines have; nil for a text without any.
    public let ending: Ending?
    /// The lines that end the Windows way.
    let windowsLines: Set<Int>

    public init(_ text: String) {
        var text = text
        text.makeContiguousUTF8()
        var lines = TextLines.split(text)
        endsWithNewline = lines.last?.isEmpty ?? true
        if endsWithNewline { lines.removeLast() }
        var windows: Set<Int> = []
        // A "\r" after the last line break ends nothing: it stays in the text.
        for i in lines.indices where i < lines.count - 1 || endsWithNewline {
            let line = TextLines.withoutCarriageReturn(lines[i])
            if line.utf8.count < lines[i].utf8.count { windows.insert(i); lines[i] = line }
        }
        let ended = lines.count - (endsWithNewline ? 0 : 1)
        ending = ended <= 0 ? nil : windows.count * 2 > ended ? .windows : .unix
        windowsLines = windows
        self.lines = lines
    }

    /// Whether line `i` ends in another way than most of the file.
    public func hasOddEnding(_ i: Int) -> Bool {
        guard let ending, i < lines.count - 1 || endsWithNewline else { return false }
        return windowsLines.contains(i) != (ending == .windows)
    }
}
