// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Moka",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Moka", targets: ["MokaApp"]),
    ],
    dependencies: [
        // 1.99 is the first release with LocalProcessError, which MokaTerminal uses. It needs Swift tools 6.2: with an
        // older toolchain resolution fails here, instead of quietly falling back to 1.2x and failing to compile.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.99.0"),
        // Vendored with a fix for empty-password caching_sha2 auth (see Vendor/mysql-nio/MOKA-PATCH.md).
        .package(path: "Vendor/mysql-nio"),
    ],
    targets: [
        .target(name: "MokaCore", resources: [.copy("Resources")]),
        .target(name: "MokaSyntax", dependencies: ["MokaCore"]),
        .target(name: "MokaEditor", dependencies: ["MokaSyntax", "MokaCore"]),
        .target(name: "MokaLSP", dependencies: ["MokaCore"]),
        .target(name: "MokaIndex", dependencies: ["MokaCore"]),
        .target(name: "MokaGit", dependencies: ["MokaCore"]),
        .target(name: "MokaDatabase", dependencies: ["MokaCore", "MokaEditor", "MokaAgents", .product(name: "MySQLNIO", package: "mysql-nio")]),
        .target(name: "MokaGitUI", dependencies: ["MokaCore", "MokaGit", "MokaEditor", "MokaSyntax"]),
        .target(name: "MokaDebug", dependencies: ["MokaCore"]),
        .target(name: "MokaReview", dependencies: ["MokaCore", "MokaGit", "MokaGitUI"]),
        .target(name: "MokaAgents", dependencies: ["MokaCore", "MokaSyntax", "MokaEditor", "MokaGit", "MokaGitUI", "MokaReview", "MokaTasks"]),
        .target(name: "MokaCodeReview", dependencies: ["MokaCore", "MokaSyntax", "MokaEditor", "MokaGit", "MokaGitUI", "MokaReview", "MokaAgents"]),
        .target(name: "MokaTasks", dependencies: ["MokaCore"]),
        .target(name: "MokaWorkflows", dependencies: ["MokaCore", "MokaGit", "MokaGitUI", "MokaAgents", "MokaCodeReview", "MokaTasks", "MokaReview"], resources: [.copy("Resources")]),
        .target(name: "MokaContainers", dependencies: ["MokaCore"]),
        .target(name: "MokaTerminal", dependencies: ["MokaCore", .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(
            name: "MokaApp",
            dependencies: ["MokaCore", "MokaSyntax", "MokaEditor", "MokaLSP", "MokaIndex", "MokaGit", "MokaTerminal", "MokaDatabase", "MokaGitUI", "MokaDebug", "MokaReview", "MokaAgents", "MokaCodeReview", "MokaTasks", "MokaWorkflows", "MokaContainers"]
        ),
        .testTarget(name: "MokaCoreTests", dependencies: ["MokaCore", "MokaSyntax", "MokaEditor"], resources: [.copy("Fixtures")]),
        .testTarget(name: "MokaSyntaxTests", dependencies: ["MokaSyntax", "MokaEditor", "MokaCore"]),
        .testTarget(name: "MokaIndexTests", dependencies: ["MokaIndex"]),
        .testTarget(name: "MokaGitTests", dependencies: ["MokaGit"]),
        .testTarget(name: "MokaLSPTests", dependencies: ["MokaLSP"], resources: [.copy("Fixtures")]),
        .testTarget(name: "MokaAppTests", dependencies: ["MokaApp"]),
        .testTarget(name: "MokaReviewTests", dependencies: ["MokaReview"]),
        .testTarget(name: "MokaDebugTests", dependencies: ["MokaDebug"]),
        .testTarget(name: "MokaGitUITests", dependencies: ["MokaGitUI"]),
        .testTarget(name: "MokaAgentsTests", dependencies: ["MokaAgents", "MokaCore", "MokaGitUI"], resources: [.copy("Fixtures")]),
        .testTarget(name: "MokaCodeReviewTests", dependencies: ["MokaCodeReview", "MokaCore", "MokaReview"], resources: [.copy("Fixtures")]),
        .testTarget(name: "MokaWorkflowsTests", dependencies: ["MokaWorkflows", "MokaCore", "MokaTasks", "MokaCodeReview", "MokaAgents", "MokaReview"], resources: [.copy("Fixtures")]),
        .testTarget(name: "MokaDatabaseTests", dependencies: ["MokaDatabase"]),
        .testTarget(name: "MokaContainersTests", dependencies: ["MokaContainers", "MokaCore"], resources: [.copy("Fixtures")]),
    ]
)
