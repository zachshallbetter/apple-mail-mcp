// swift-tools-version: 6.2
import PackageDescription

let strict: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Core",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "MailParsing", targets: ["MailParsing"]),
        .library(name: "MailIdentity", targets: ["MailIdentity"]),
        .library(name: "MailQuery", targets: ["MailQuery"]),
        .library(name: "MailModel", targets: ["MailModel"]),
        .library(name: "MailIndex", targets: ["MailIndex"]),
        .library(name: "MCPSurface", targets: ["MCPSurface"]),
        .library(name: "XPCProtocol", targets: ["XPCProtocol"]),
        .library(name: "MailScripting", targets: ["MailScripting"]),
        .library(name: "MailPolicy", targets: ["MailPolicy"]),
        .library(name: "MailService", targets: ["MailService"]),
        .library(name: "MailRuntime", targets: ["MailRuntime"]),
        .executable(name: "apple-mail-mcp", targets: ["AppleMailMCP"]),
    ],
    dependencies: [
        // Pinned in .agents/project/formal-resources.json (decision 0007).
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
    ],
    targets: [
        .target(name: "MailParsing", swiftSettings: strict),
        .target(name: "MailIdentity", swiftSettings: strict),
        .target(name: "MailQuery", swiftSettings: strict),
        .target(name: "MailModel", swiftSettings: strict),
        .target(
            name: "MailIndex",
            dependencies: [
                "MailModel", "MailParsing", "MailQuery", "MailIdentity",
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: strict
        ),
        .target(
            name: "MCPSurface",
            dependencies: ["MailModel", .product(name: "MCP", package: "swift-sdk")],
            swiftSettings: strict
        ),
        .target(name: "XPCProtocol", dependencies: ["MailModel"], swiftSettings: strict),
        .target(name: "MailScripting", dependencies: ["MailModel", "MailParsing"], swiftSettings: strict),
        .target(name: "MailPolicy", dependencies: ["MailModel", "MailIdentity"], swiftSettings: strict),
        .target(
            name: "MailService",
            dependencies: ["MailModel", "MailIndex", "MailScripting", "MailPolicy", "MailIdentity", "MailParsing"],
            swiftSettings: strict
        ),
        .target(
            name: "MailRuntime",
            dependencies: ["MailService", "MailIndex", "MailPolicy", "MailScripting", "MailModel"],
            swiftSettings: strict
        ),
        .executableTarget(
            name: "AppleMailMCP",
            dependencies: ["MCPSurface", "MailRuntime", "XPCProtocol"],
            swiftSettings: strict
        ),
        .testTarget(
            name: "MailParsingTests",
            dependencies: ["MailParsing"],
            resources: [.copy("Fixtures")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "MailIdentityTests",
            dependencies: ["MailIdentity"],
            resources: [.copy("Fixtures")],
            swiftSettings: strict
        ),
        .testTarget(name: "MailQueryTests", dependencies: ["MailQuery"], swiftSettings: strict),
        .testTarget(name: "MailModelTests", dependencies: ["MailModel"], swiftSettings: strict),
        .testTarget(name: "MailIndexTests", dependencies: ["MailIndex"], swiftSettings: strict),
        .testTarget(name: "MCPSurfaceTests", dependencies: ["MCPSurface"], swiftSettings: strict),
        .testTarget(name: "XPCProtocolTests", dependencies: ["XPCProtocol"], swiftSettings: strict),
        .testTarget(name: "MailScriptingTests", dependencies: ["MailScripting"], swiftSettings: strict),
        .testTarget(name: "MailPolicyTests", dependencies: ["MailPolicy"], swiftSettings: strict),
        .testTarget(name: "MailServiceTests", dependencies: ["MailService", "XPCProtocol"], swiftSettings: strict),
        .testTarget(name: "AppleMailMCPTests", dependencies: ["AppleMailMCP"], swiftSettings: strict),
    ]
)
