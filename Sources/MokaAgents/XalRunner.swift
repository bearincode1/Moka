import Foundation
import MokaCore

/// Runs one Xal headless invocation and streams its JSONL stdout records.
public final class XalRunner: @unchecked Sendable {
    public let command: String
    public let arguments: [String]
    public let cwd: String

    private let lock = NSLock()
    private var process: Process?
    private var stderr = ""

    public init(command: String, arguments: [String], cwd: String) {
        self.command = command
        self.arguments = arguments
        self.cwd = cwd
    }

    public var stderrText: String {
        lock.lock(); defer { lock.unlock() }
        return stderr
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return process?.isRunning ?? false
    }

    /// Returns the child exit status after stdout and stderr have both been drained.
    public func run(onLine: @escaping @MainActor (String) -> Void) async throws -> Int32 {
        let child = Process()
        let output = Pipe()
        let errors = Pipe()
        child.executableURL = URL(fileURLWithPath: Shell.which(command) ?? command)
        child.arguments = arguments
        child.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        child.standardOutput = output
        child.standardError = errors
        child.environment = Shell.environment
        install(child)

        let readers = DispatchGroup()
        readers.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readers.leave() }
            Self.readLines(from: output.fileHandleForReading) { line in
                DispatchQueue.main.async { onLine(line) }
            }
        }
        readers.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { readers.leave() }
            let text = Self.readText(from: errors.fileHandleForReading)
            self?.appendStderr(text)
        }

        let status: Int32
        do {
            status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                child.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
                do {
                    try child.run()
                    try? output.fileHandleForWriting.close()
                    try? errors.fileHandleForWriting.close()
                } catch {
                    try? output.fileHandleForWriting.close()
                    try? errors.fileHandleForWriting.close()
                    continuation.resume(throwing: error)
                }
            }
        } catch {
            await waitForReaders(readers)
            clear(child)
            throw error
        }
        await waitForReaders(readers)
        clear(child)
        return status
    }

    public func cancel() {
        lock.lock(); let child = process; lock.unlock()
        if let child, child.isRunning { child.terminate() }
    }

    private func clear(_ child: Process) {
        lock.lock()
        if process === child { process = nil }
        lock.unlock()
    }

    private func install(_ child: Process) {
        lock.lock(); defer { lock.unlock() }
        process = child
        stderr = ""
    }

    private func appendStderr(_ value: String) {
        guard !value.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        stderr += value
        if stderr.count > 16_000 { stderr = String(stderr.suffix(16_000)) }
    }

    private func waitForReaders(_ group: DispatchGroup) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            group.notify(queue: .main) { continuation.resume() }
        }
    }

    private static func readLines(from handle: FileHandle, onLine: (String) -> Void) {
        defer { try? handle.close() }
        var buffer = Data()
        while true {
            let chunk = handle.readData(ofLength: 4096)
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstRange(of: Data([0x0A])) {
                let line = Data(buffer[..<newline.lowerBound])
                buffer.removeSubrange(..<newline.upperBound)
                if !line.isEmpty { onLine(String(decoding: line, as: UTF8.self)) }
            }
        }
        if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
    }

    private static func readText(from handle: FileHandle) -> String {
        defer { try? handle.close() }
        var data = Data()
        while true {
            let chunk = handle.readData(ofLength: 4096)
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
