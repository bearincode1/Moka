import Foundation

/// A running container as `docker ps` lists it.
public struct DockerContainer: Equatable, Sendable {
    public let id: String
    public let name: String
    public let image: String
    public let status: String

    public init(id: String, name: String, image: String, status: String) {
        self.id = id; self.name = name; self.image = image; self.status = status
    }
}

public enum DockerParse {
    /// `docker ps --format '{{json .}}'`: one JSON object per line. Sorted by name.
    public static func containers(_ stdout: String) throws -> [DockerContainer] {
        struct Line: Decodable { let ID: String; let Names: String; let Image: String; let Status: String }
        return try stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { line -> DockerContainer in
                let l = try JSONDecoder().decode(Line.self, from: Data(line.utf8))
                return DockerContainer(id: l.ID, name: l.Names, image: l.Image, status: l.Status)
            }
            .sorted { $0.name < $1.name }
    }
}
