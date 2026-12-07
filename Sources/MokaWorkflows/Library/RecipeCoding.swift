import Foundation

public enum RecipeDecodingError: Error, Equatable {
    case unknownType(String, nodeID: String?)
    case missingField(String, nodeID: String?)
    case unsupportedVersion(Int)
    case multipleStopConditions
}

extension RecipeDecodingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unknownType(let t, let id):
            return "Unknown node type \"\(t)\"" + (id.map { " in node \"\($0)\"" } ?? "")
        case .missingField(let f, let id):
            return "Missing \"\(f)\"" + (id.map { " in node \"\($0)\"" } ?? "")
        case .unsupportedVersion(let v):
            return "Unsupported recipe version \(v) (expected 1)"
        case .multipleStopConditions:
            return "A repeat stopCondition may have only one of verdict, containsText, fileCheck"
        }
    }
}

public enum RecipeCoding {
    public static let supportedVersion = 1

    public static func decode(_ data: Data) throws -> WorkflowRecipe {
        struct VersionProbe: Decodable { var version: Int? }
        if let v = try JSONDecoder().decode(VersionProbe.self, from: data).version, v != supportedVersion {
            throw RecipeDecodingError.unsupportedVersion(v)
        }
        return try JSONDecoder().decode(WorkflowRecipe.self, from: data)
    }

    public static func encode(_ r: WorkflowRecipe) throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try e.encode(r)
        data.append(0x0A)
        return data
    }
}
