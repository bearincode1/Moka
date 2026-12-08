import Foundation
import MokaCore

/// Listing timeout: GKE auth can be slow the first time.
let listingTimeout: TimeInterval = 20

/// Runs a tool after resolving it; exit 0 is success whatever stderr says.
private func call(_ runner: CommandRunner, _ tool: String, _ args: [String]) async throws -> String {
    guard let exe = await runner.resolve(tool) else { throw ContainersError.toolNotFound(tool) }
    let r = try await runner.run(exe, args, timeout: listingTimeout)
    guard r.succeeded else { throw classify(tool: tool, stderr: r.stderr) }
    return r.stdout
}

private func classify(tool: String, stderr: String) -> ContainersError {
    let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    if tool == "docker", stderr.contains("Cannot connect to the Docker daemon") { return .dockerNotRunning }
    if let line = lines.first(where: { $0.range(of: "forbidden", options: .caseInsensitive) != nil }) { return .forbidden(line) }
    return .failed(lines.first ?? "\(tool) failed")
}

/// Kubernetes through the user's own kubectl. Every call names its context; nothing changes kubectl's config.
public struct KubeClient: Sendable {
    let runner: CommandRunner
    public init(runner: CommandRunner) { self.runner = runner }

    public func contexts() async throws -> [String] {
        KubeParse.contexts(try await call(runner, "kubectl", ["config", "get-contexts", "-o", "name"]))
    }

    public func currentContext() async -> String? {
        guard let out = try? await call(runner, "kubectl", ["config", "current-context"]) else { return nil }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    public func namespaces(context: String) async throws -> [String] {
        try KubeParse.namespaces(Data(try await call(runner, "kubectl", ["--context", context, "get", "namespaces", "-o", "json"]).utf8))
    }

    public func pods(context: String, namespace: String) async throws -> [KubePod] {
        try KubeParse.pods(Data(try await call(runner, "kubectl", ["--context", context, "-n", namespace, "get", "pods", "-o", "json"]).utf8))
    }
}

/// Docker through the user's own docker CLI and its current context.
public struct DockerClient: Sendable {
    let runner: CommandRunner
    public init(runner: CommandRunner) { self.runner = runner }

    public func contextName() async -> String? {
        guard let out = try? await call(runner, "docker", ["context", "show"]) else { return nil }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    public func containers() async throws -> [DockerContainer] {
        try DockerParse.containers(try await call(runner, "docker", ["ps", "--format", "{{json .}}"]))
    }
}
