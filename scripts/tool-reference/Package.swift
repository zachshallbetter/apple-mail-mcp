// swift-tools-version: 6.2
import PackageDescription

// Dumps the MCP surface (tools, prompts, resources) as JSON for docs/reference/tools.md. Not part of the product:
// it serves MailMCPServer with stub services over an in-memory transport and lists what a client would see.
let package = Package(
    name: "ToolReference",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/Core"),
        // Same pin as Packages/Core (decision 0007).
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
    ],
    targets: [
        .executableTarget(
            name: "tool-reference",
            dependencies: [
                .product(name: "MCPSurface", package: "Core"),
                .product(name: "MailModel", package: "Core"),
                .product(name: "MCP", package: "swift-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
