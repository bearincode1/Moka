import Foundation

/// One container's state inside a pod.
public struct KubeContainerStatus: Equatable, Sendable {
    public let name: String
    public let ready: Bool
    public let running: Bool
    public let waitingReason: String?

    public init(name: String, ready: Bool, running: Bool, waitingReason: String?) {
        self.name = name; self.ready = ready; self.running = running; self.waitingReason = waitingReason
    }
}

/// What double-clicking a pod does.
public enum ShellChoice: Equatable, Sendable {
    /// Open a shell in this container.
    case open(String)
    /// Ask which container (default container first).
    case choose([String])
    /// No shell: the message says why.
    case notRunning(String)
}

/// A pod as `kubectl get pods -o json` describes it, reduced to what the Containers panel shows.
public struct KubePod: Equatable, Sendable {
    public let name: String
    public let namespace: String
    public let phase: String
    /// `spec.containers` names in spec order. Init containers are not included.
    public let containers: [String]
    /// The `kubectl.kubernetes.io/default-container` annotation.
    public let defaultContainer: String?
    public let statuses: [KubeContainerStatus]
    /// The first owner reference.
    public let ownerKind: String?
    public let ownerName: String?
    public let startTime: Date?
    /// `metadata.deletionTimestamp` is set.
    public let terminating: Bool

    public init(name: String, namespace: String, phase: String, containers: [String], defaultContainer: String? = nil,
                statuses: [KubeContainerStatus] = [], ownerKind: String? = nil, ownerName: String? = nil,
                startTime: Date? = nil, terminating: Bool = false) {
        self.name = name; self.namespace = namespace; self.phase = phase; self.containers = containers
        self.defaultContainer = defaultContainer; self.statuses = statuses; self.ownerKind = ownerKind
        self.ownerName = ownerName; self.startTime = startTime; self.terminating = terminating
    }

    private func status(_ container: String) -> KubeContainerStatus? { statuses.first { $0.name == container } }

    /// Ready containers over all containers, e.g. "2/2".
    public var readyText: String {
        "\(containers.filter { status($0)?.ready == true }.count)/\(containers.count)"
    }

    /// "Terminating", else the first container's waiting reason, else the phase.
    public var statusText: String {
        if terminating { return "Terminating" }
        for c in containers { if let reason = status(c)?.waitingReason { return reason } }
        return phase
    }

    public var isRunning: Bool { phase == "Running" && !terminating }

    /// The name pods are grouped under: the Deployment for a ReplicaSet, the owner's name for other owners, else "Other".
    public var group: String {
        guard let ownerKind, let ownerName else { return "Other" }
        if ownerKind == "ReplicaSet", let dash = ownerName.lastIndex(of: "-") { return String(ownerName[..<dash]) }
        return ownerName
    }

    public func shellChoice() -> ShellChoice {
        let ordered = defaultContainer.map { d in containers.contains(d) ? [d] + containers.filter { $0 != d } : containers }
            ?? containers
        // Only containers that are running can take a shell.
        let running = ordered.filter { status($0)?.running == true }
        guard isRunning, !running.isEmpty else { return .notRunning("\(shortTitle(name)) isn't running (\(statusText))") }
        return containers.count == 1 ? .open(running[0]) : .choose(running)
    }
}

/// Pods under one owner.
public struct PodGroup: Equatable, Sendable {
    public let name: String
    public let pods: [KubePod]
    public init(name: String, pods: [KubePod]) { self.name = name; self.pods = pods }
}

/// A context is production when its name contains "prod", ignoring case.
public func isProductionContext(_ name: String) -> Bool {
    name.range(of: "prod", options: .caseInsensitive) != nil
}

/// Parsing of kubectl output.
public enum KubeParse {
    /// `kubectl config get-contexts -o name`: one name per line.
    public static func contexts(_ stdout: String) -> [String] {
        stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// `kubectl get namespaces -o json`, sorted by name.
    public static func namespaces(_ json: Data) throws -> [String] {
        try JSONDecoder().decode(List<NamedItem>.self, from: json).items.map(\.metadata.name).sorted()
    }

    /// `kubectl get pods -o json`.
    public static func pods(_ json: Data) throws -> [KubePod] {
        try JSONDecoder().decode(List<PodItem>.self, from: json).items.map(\.pod)
    }

    /// Groups sorted by name with "Other" last; pods sorted by name.
    public static func group(_ pods: [KubePod]) -> [PodGroup] {
        let byGroup = Dictionary(grouping: pods, by: \.group)
        let names = byGroup.keys.filter { $0 != "Other" }.sorted() + (byGroup["Other"] == nil ? [] : ["Other"])
        return names.map { PodGroup(name: $0, pods: byGroup[$0]!.sorted { $0.name < $1.name }) }
    }

    // MARK: Decoding mirrors (only the fields used)

    private struct List<Item: Decodable>: Decodable { let items: [Item] }
    private struct NamedItem: Decodable { struct Meta: Decodable { let name: String }; let metadata: Meta }

    private struct PodItem: Decodable {
        struct Owner: Decodable { let kind: String; let name: String }
        struct Meta: Decodable {
            let name: String
            let namespace: String?
            let annotations: [String: String]?
            let ownerReferences: [Owner]?
            let deletionTimestamp: String?
        }
        struct Container: Decodable { let name: String }
        struct Spec: Decodable { let containers: [Container] }
        struct State: Decodable {
            struct Waiting: Decodable { let reason: String? }
            struct Running: Decodable {}
            let waiting: Waiting?
            let running: Running?
        }
        struct ContainerStatus: Decodable { let name: String; let ready: Bool; let state: State? }
        struct Status: Decodable { let phase: String?; let startTime: String?; let containerStatuses: [ContainerStatus]? }
        let metadata: Meta
        let spec: Spec
        let status: Status?

        var pod: KubePod {
            let owner = metadata.ownerReferences?.first
            return KubePod(
                name: metadata.name,
                namespace: metadata.namespace ?? "",
                phase: status?.phase ?? "Unknown",
                containers: spec.containers.map(\.name),
                defaultContainer: metadata.annotations?["kubectl.kubernetes.io/default-container"],
                statuses: (status?.containerStatuses ?? []).map {
                    KubeContainerStatus(name: $0.name, ready: $0.ready, running: $0.state?.running != nil,
                                        waitingReason: $0.state?.waiting?.reason)
                },
                ownerKind: owner?.kind,
                ownerName: owner?.name,
                startTime: status?.startTime.flatMap { ISO8601DateFormatter().date(from: $0) },
                terminating: metadata.deletionTimestamp != nil)
        }
    }
}
