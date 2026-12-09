import Foundation
import Darwin

/// `ssh -N -L` port forward on a free local port. Terminated on close.
final class SSHTunnel: @unchecked Sendable {
    let localPort: Int
    private let process: Process

    private init(localPort: Int, process: Process) { self.localPort = localPort; self.process = process }

    static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DatabaseError.message("Cannot allocate local port") }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw DatabaseError.message("Cannot allocate local port") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard got == 0 else { throw DatabaseError.message("Cannot allocate local port") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    static func arguments(_ ssh: SSHTunnelConfig, localPort: Int, remoteHost: String, remotePort: Int) -> [String] {
        var args = ["-N", "-L", "\(localPort):\(remoteHost):\(remotePort)",
                    "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes",
                    "-o", "ServerAliveInterval=30", "-p", String(ssh.port)]
        if let key = ssh.identityFile, !key.isEmpty { args += ["-i", (key as NSString).expandingTildeInPath] }
        args.append(ssh.user.isEmpty ? ssh.host : "\(ssh.user)@\(ssh.host)")
        return args
    }

    static func open(_ ssh: SSHTunnelConfig, remoteHost: String, remotePort: Int) async throws -> SSHTunnel {
        let port = try freePort()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = arguments(ssh, localPort: port, remoteHost: remoteHost, remotePort: remotePort)
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { throw DatabaseError.message("Cannot launch ssh: \(error.localizedDescription)") }
        // Wait until the local port accepts connections or ssh exits.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if !p.isRunning {
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw DatabaseError.message("SSH tunnel failed: \(msg.isEmpty ? "ssh exited with status \(p.terminationStatus)" : msg)")
            }
            if canConnect(port: port) { return SSHTunnel(localPort: port, process: p) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        p.terminate()
        throw DatabaseError.message("SSH tunnel timed out")
    }

    private static func canConnect(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }

    func close() { if process.isRunning { process.terminate() } }
    deinit { close() }
}
