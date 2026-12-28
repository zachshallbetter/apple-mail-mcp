# Apple Mail MCP diagrams

## Xcode targets

![Xcode targets for the Apple Mail MCP app, agent, Mail extension, and CLI, with their dependencies](xcode-targets-dark.png)

The graph shows the [Xcode project at `af44bb6`](https://github.com/zachshallbetter/apple-mail-mcp/blob/af44bb6335957d341ded1b6ac3a63a37044eb9a8/AppleMailMCP.xcodeproj/project.pbxproj). The extractor shows Core as a package reference. The package map below shows Core’s own modules.

To refresh the Xcode graph, run from the repository root with [GitHub Next Projections](https://github.com/githubnext/projections) v0.8.0.

```sh
./docs/diagrams/refresh.sh af44bb6335957d341ded1b6ac3a63a37044eb9a8 xcode-targets
```

## Core package modules

![Core products, targets, and module dependencies](core-modules-dark.png)

The graph shows the Swift package manifest at [`bcf0a1d9`](https://github.com/zachshallbetter/apple-mail-mcp/blob/bcf0a1d9ace1cd8c3655f54a1352d02572b6a981/Packages/Core/Package.swift).

To refresh it, run from the repository root with Projections v0.5.0.

```sh
./docs/diagrams/refresh.sh bcf0a1d9ace1cd8c3655f54a1352d02572b6a981
```

After a Core dependency change, render the new revision and update the source link.

[Read and write walkthrough](request-flow/README.md)
