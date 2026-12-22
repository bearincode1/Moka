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

    var isRunning: Bool { process.isRunning }
    func close() { if process.isRunning { process.terminate() } }
    deinit { close() }
}

/// One session's share of a tunnel. The tunnel closes with its last lease.
final class TunnelLease: @unchecked Sendable {
    let localPort: Int
    private let release: @Sendable () -> Void
    private let once = OnceFlag()
    init(localPort: Int, release: @escaping @Sendable () -> Void) { self.localPort = localPort; self.release = release }
    func close() { if once.claim() { release() } }
    deinit { close() }
}

/// Shares one `ssh` process among all the sessions to the same server through the same host: every console has its own
/// session, and an ssh login for each would be slow and may ask for a key again.
actor TunnelPool {
    static let shared = TunnelPool()

    struct Key: Hashable { var ssh: SSHTunnelConfig; var host: String; var port: Int }
    struct Tunnel: Sendable { var localPort: Int; var isRunning: @Sendable () -> Bool; var close: @Sendable () -> Void }

    private final class Entry { let task: Task<Tunnel, Error>; var leases = 0; init(_ t: Task<Tunnel, Error>) { task = t } }
    private var entries: [Key: Entry] = [:]
    private let open: @Sendable (Key) async throws -> Tunnel

    init(open: @escaping @Sendable (Key) async throws -> Tunnel = { key in
        let t = try await SSHTunnel.open(key.ssh, remoteHost: key.host, remotePort: key.port)
        return Tunnel(localPort: t.localPort, isRunning: { t.isRunning }, close: { t.close() })
    }) { self.open = open }

    func lease(_ key: Key) async throws -> TunnelLease {
        if let e = entries[key], let t = try? await e.task.value, t.isRunning(), entries[key] === e { return lease(on: e, t, key) }
        let open = self.open
        let e: Entry
        // Another caller may have started a fresh one while this one looked at the old.
        if let current = entries[key], (try? await current.task.value)?.isRunning() == true, entries[key] === current { e = current }
        else { e = Entry(Task { try await open(key) }); entries[key] = e }
        do { return lease(on: e, try await e.task.value, key) }
        catch { if entries[key] === e { entries[key] = nil }; throw error }
    }

    private func lease(on e: Entry, _ t: Tunnel, _ key: Key) -> TunnelLease {
        e.leases += 1
        return TunnelLease(localPort: t.localPort) { [weak self] in Task { await self?.release(e, t, key) } }
    }

    private func release(_ e: Entry, _ t: Tunnel, _ key: Key) {
        e.leases -= 1
        guard e.leases == 0 else { return }
        if entries[key] === e { entries[key] = nil }
        t.close()
    }
}
