// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "IDEm",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "IDEm", targets: ["IDEmApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
        // Vendored with a fix for empty-password caching_sha2 auth (see Vendor/mysql-nio/IDEM-PATCH.md).
        .package(path: "Vendor/mysql-nio"),
    ],
    targets: [
        .target(name: "IDEmCore"),
        .target(name: "IDEmSyntax", dependencies: ["IDEmCore"]),
        .target(name: "IDEmEditor", dependencies: ["IDEmSyntax", "IDEmCore"]),
        .target(name: "IDEmLSP", dependencies: ["IDEmCore"]),
        .target(name: "IDEmIndex", dependencies: ["IDEmCore"]),
        .target(name: "IDEmGit", dependencies: ["IDEmCore"]),
        .target(name: "IDEmDatabase", dependencies: ["IDEmCore", "IDEmEditor", .product(name: "MySQLNIO", package: "mysql-nio")]),
        .target(name: "IDEmGitUI", dependencies: ["IDEmCore", "IDEmGit", "IDEmEditor", "IDEmSyntax"]),
        .target(name: "IDEmDebug", dependencies: ["IDEmCore"]),
        .target(name: "IDEmReview", dependencies: ["IDEmCore", "IDEmGit", "IDEmGitUI"]),
        .target(name: "IDEmAgents", dependencies: ["IDEmCore", "IDEmSyntax", "IDEmEditor", "IDEmGit", "IDEmGitUI", "IDEmReview", "IDEmTasks"]),
        .target(name: "IDEmCodeReview", dependencies: ["IDEmCore", "IDEmSyntax", "IDEmEditor", "IDEmGit", "IDEmGitUI", "IDEmReview", "IDEmAgents"]),
        .target(name: "IDEmTasks", dependencies: ["IDEmCore"]),
        .target(name: "IDEmFlows", dependencies: ["IDEmCore", "IDEmGit", "IDEmGitUI", "IDEmAgents", "IDEmCodeReview", "IDEmTasks"]),
        .target(name: "IDEmWorkflows", dependencies: ["IDEmCore", "IDEmGit", "IDEmGitUI", "IDEmAgents", "IDEmCodeReview", "IDEmTasks"], resources: [.copy("Resources")]),
        .target(name: "IDEmTerminal", dependencies: ["IDEmCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(
            name: "IDEmApp",
            dependencies: ["IDEmCore", "IDEmSyntax", "IDEmEditor", "IDEmLSP", "IDEmIndex", "IDEmGit", "IDEmTerminal", "IDEmDatabase", "IDEmGitUI", "IDEmDebug", "IDEmReview", "IDEmAgents", "IDEmCodeReview", "IDEmTasks", "IDEmFlows", "IDEmWorkflows"]
        ),
        .testTarget(name: "IDEmCoreTests", dependencies: ["IDEmCore", "IDEmSyntax", "IDEmEditor"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmSyntaxTests", dependencies: ["IDEmSyntax", "IDEmEditor", "IDEmCore"]),
        .testTarget(name: "IDEmIndexTests", dependencies: ["IDEmIndex"]),
        .testTarget(name: "IDEmGitTests", dependencies: ["IDEmGit"]),
        .testTarget(name: "IDEmLSPTests", dependencies: ["IDEmLSP"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmAppTests", dependencies: ["IDEmApp"]),
        .testTarget(name: "IDEmReviewTests", dependencies: ["IDEmReview"]),
        .testTarget(name: "IDEmDebugTests", dependencies: ["IDEmDebug"]),
        .testTarget(name: "IDEmGitUITests", dependencies: ["IDEmGitUI"]),
        .testTarget(name: "IDEmAgentsTests", dependencies: ["IDEmAgents", "IDEmCore", "IDEmGitUI"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmCodeReviewTests", dependencies: ["IDEmCodeReview", "IDEmCore", "IDEmReview"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmFlowsTests", dependencies: ["IDEmFlows", "IDEmCore", "IDEmTasks", "IDEmCodeReview", "IDEmAgents"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmWorkflowsTests", dependencies: ["IDEmWorkflows", "IDEmCore", "IDEmTasks", "IDEmCodeReview", "IDEmAgents"], resources: [.copy("Fixtures")]),
        .testTarget(name: "IDEmDatabaseTests", dependencies: ["IDEmDatabase"]),
    ]
)
