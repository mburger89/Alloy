// swift-tools-version: 6.1
import Foundation
import PackageDescription

// ALLOY_LINUX_HOST=1 selects the Linux server build (static musl SDK, scripts/build-linux-host.sh): only the targets
// the `alloy-host` daemon and its tests need, and only the MetalUI dependency. Unset, this is the full macOS package.
let linuxHost = ProcessInfo.processInfo.environment["ALLOY_LINUX_HOST"] == "1"
// The Linux host links its own, trimmed ICU data (scripts/linux-icu-data.sh) instead of the SDK's 34 MB one: the build script passes
// the object's path here. Absent (the VM's native test build, macOS), nothing changes.
let icuObject = linuxHost ? ProcessInfo.processInfo.environment["ALLOY_ICU_OBJECT"] : nil
let icuLinkerSettings: [LinkerSetting] = icuObject.map { [.unsafeFlags([$0])] } ?? []
let linuxTargets: Set<String> = [
    "AlloyCore", "AlloyRPC", "AlloyRemote", "AlloyACP", "AlloyTerminal", "AlloyHost", "AlloyFakeACP", "AlloyTestSupport",
    "AlloyLinuxSmoke", "CHostSupport", "AlloyRemoteTests", "AlloyACPTests", "AlloyTerminalTests", "AlloyLinuxTests",
]
let linuxProducts: Set<String> = ["alloy-host", "AlloyCore"]

let allProducts: [Product] = [
        .executable(name: "Alloy", targets: ["Alloy"]),
        // The server-side program of remote workspaces. Depends on AlloyRemote, AlloyACP and AlloyTerminal (agents and ptys; no AppKit, AlloyKit or UI).
        .executable(name: "alloy-host", targets: ["AlloyHost"]),
        // The `alloy` shell command (shipped as Contents/Helpers/alloy). Links only Foundation, AppKit and AlloyCLIProtocol.
        .executable(name: "alloy-cli", targets: ["AlloyCLI"]),
        .library(name: "AlloyKit", targets: ["AlloyKit"]),
        .library(name: "AlloyCore", targets: ["AlloyCore"]),
        .library(name: "AlloyHighlight", targets: ["AlloyHighlight"]),
]

let metalUI: Package.Dependency = .package(name: "MetalUI", path: "../MetalUI")
let allDependencies: [Package.Dependency] = [
        // Tree-sitter runtime and grammars, each pinned to an exact version or revision. Python, JavaScript, CSS
        // and YAML are held to the last tags whose manifest lists `src/scanner.c` statically: the newer tags test
        // `FileManager.fileExists("src/scanner.c")` against the build's cwd, which skips the scanner and fails to link.
        .package(url: "https://github.com/ChimeHQ/SwiftTreeSitter", revision: "08ef81eb8620617b55b08868126707ad72bf754f"), // the 0.25.0 tag was removed when the repo moved to tree-sitter/swift-tree-sitter; same commit
        // Sparkle 2 updater (binary xcframework). Linked into AlloyKit; Task 4 adds the driver. Exact pin.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
        // Swift's repo keeps the generated parser.c only on the `-with-generated-files` tags; pin that tag's revision.
        .package(url: "https://github.com/alex-pinkus/tree-sitter-swift",
                 revision: "82bb3a533e0801fd2bbaa11dc49676e10bf41948"),   // 0.7.4-with-generated-files
        .package(url: "https://github.com/tree-sitter/tree-sitter-python", exact: "0.23.6"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-javascript", exact: "0.23.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-typescript", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-json", exact: "0.24.8"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-markdown", exact: "0.5.4"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-bash", exact: "0.25.1"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-rust", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-go", exact: "0.25.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-c", exact: "0.24.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-cpp", exact: "0.23.4"),
        .package(url: "https://github.com/tree-sitter-grammars/tree-sitter-yaml", exact: "0.7.0"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-html", exact: "0.23.2"),
        .package(url: "https://github.com/tree-sitter/tree-sitter-css", exact: "0.23.2"),
]

let allTargets: [Target] = [
        // UI-free logic: wire protocol, sessions, edit ledger.
        .target(name: "AlloyCore", dependencies: ["CHostSupport", .product(name: "MetalUICodeBuffer", package: "MetalUI")]),
        // Linux-only C helpers (mimalloc options and collect, pidfd_open) behind stubs that compile everywhere. No dependencies.
        .target(name: "CHostSupport"),
        // JSON-RPC over stdio: framing, connection, child process (shared by the language-server client and plugins). UI-free.
        .target(name: "AlloyRPC", dependencies: ["AlloyCore"]),
        // The `alloy` shell command's wire protocol: argument parsing, request model, client handshake. Foundation only.
        .target(name: "AlloyCLIProtocol"),
        .executableTarget(name: "AlloyCLI", dependencies: ["AlloyCLIProtocol"]),
        // Remote workspaces: the wire protocol (frames, multiplexed channels) between the app and `alloy-host`. UI-free.
        .target(name: "AlloyRemote", dependencies: ["AlloyCore", "AlloyRPC"]),
        .executableTarget(name: "AlloyHost", dependencies: ["CHostSupport", "AlloyRemote", "AlloyACP", "AlloyTerminal", .product(name: "MetalUITerminal", package: "MetalUI")],
                          linkerSettings: icuLinkerSettings),
        // Language Server Protocol client: sessions, document sync. UI-free.
        .target(
            name: "AlloyLSP",
            dependencies: [
                "AlloyCore",
                "AlloyRPC",
                "AlloyHighlight",
                .product(name: "MetalUICodeBuffer", package: "MetalUI"),
            ]
        ),
        // Agent Client Protocol client: framing, JSON-RPC connection, v1 models, agent process. UI-free.
        .target(name: "AlloyACP", dependencies: ["AlloyCore"]),
        // Test-only scriptable ACP agent (no dependencies; scripted through FAKE_ACP_SCRIPT).
        .executableTarget(name: "AlloyFakeACP"),
        // Test-only scriptable language server. Not a product: the test targets depend on it, so SwiftPM always builds it.
        .executableTarget(name: "AlloyFakeLSP", dependencies: ["AlloyCore", "AlloyLSP", "AlloyRPC"]),
        // Test-only scriptable plugin process (JSON-RPC over stdio). Not a product: the test targets depend on it.
        .executableTarget(name: "AlloyFakePlugin", dependencies: ["AlloyCore", "AlloyRPC"]),
        // Shared helpers of the tests that run the fake server (its path, polling, launch and result collectors).
        .target(name: "AlloyLSPTestSupport", dependencies: ["AlloyLSP", "AlloyRPC"]),
        // Test doubles shared by the test targets.
        .target(
            name: "AlloyTestSupport",
            dependencies: ["AlloyCore", "AlloyTerminal", .product(name: "MetalUITerminal", package: "MetalUI")]
        ),
        // Real shells behind the terminal panel: the pty seam, sessions, manager. UI-free.
        .target(name: "AlloyTerminal", dependencies: ["AlloyCore", .product(name: "MetalUITerminal", package: "MetalUI")]),
        // Tree-sitter highlighting for CodeView and chat code fences.
        .target(
            name: "AlloyHighlight",
            dependencies: [
                "AlloyCore",
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
                .product(name: "TreeSitterSwift", package: "tree-sitter-swift"),
                .product(name: "TreeSitterPython", package: "tree-sitter-python"),
                .product(name: "TreeSitterJavaScript", package: "tree-sitter-javascript"),
                .product(name: "TreeSitterTypeScript", package: "tree-sitter-typescript"),
                .product(name: "TreeSitterJSON", package: "tree-sitter-json"),
                .product(name: "TreeSitterMarkdown", package: "tree-sitter-markdown"),
                .product(name: "TreeSitterBash", package: "tree-sitter-bash"),
                .product(name: "TreeSitterRust", package: "tree-sitter-rust"),
                .product(name: "TreeSitterGo", package: "tree-sitter-go"),
                .product(name: "TreeSitterC", package: "tree-sitter-c"),
                .product(name: "TreeSitterCPP", package: "tree-sitter-cpp"),
                .product(name: "TreeSitterYAML", package: "tree-sitter-yaml"),
                .product(name: "TreeSitterHTML", package: "tree-sitter-html"),
                .product(name: "TreeSitterCSS", package: "tree-sitter-css"),
            ]
        ),
        // Plugin manifest, catalog, installer and host. UI-free.
        .target(name: "AlloyPlugins", dependencies: ["AlloyCore", "AlloyRPC"]),
        // Everything but the entry point, so a test imports it plainly.
        .target(
            name: "AlloyKit",
            dependencies: [
                "AlloyCLIProtocol",
                "AlloyCore",
                "AlloyHighlight",
                "AlloyLSP",
                "AlloyRPC",
                "AlloyPlugins",
                "AlloyRemote",
                "AlloyTerminal",
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "MetalUIMarkdown", package: "MetalUI"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "MetalUITerminalUI", package: "MetalUI"),
            ]
        ),
        .executableTarget(
            name: "Alloy",
            dependencies: [
                "AlloyKit",
                "AlloyACP",
                .product(name: "MetalUI", package: "MetalUI"),
            ],
            // Sparkle.framework lives in Alloy.app/Contents/Frameworks (scripts/bundle-macos.sh).
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "AlloyCoreTests",
            dependencies: ["AlloyCore", "AlloyTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "AlloyACPTests",
            dependencies: ["AlloyACP", "AlloyCore", "AlloyFakeACP", "AlloyTestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "AlloyLSPTests",
            dependencies: ["AlloyLSP", "AlloyRPC", "AlloyCore", "AlloyLSPTestSupport", "AlloyFakeLSP",
                           .product(name: "MetalUICodeBuffer", package: "MetalUI")]
        ),
        .testTarget(name: "AlloyPluginsTests", dependencies: ["AlloyPlugins", "AlloyCore", "AlloyRPC", "AlloyTestSupport", "AlloyFakePlugin"]),
        .testTarget(
            name: "AlloyRemoteTests",
            dependencies: ["AlloyRemote", "AlloyRPC", "AlloyCore", "AlloyTestSupport", "AlloyHost", "AlloyFakeACP"],
            resources: [.copy("Support")]
        ),
        .testTarget(name: "AlloyCLIProtocolTests", dependencies: ["AlloyCLIProtocol"]),
        .testTarget(name: "AlloyRPCTests", dependencies: ["AlloyRPC", "AlloyCore", "AlloyLSPTestSupport"]),
        .testTarget(
            name: "AlloyHighlightTests",
            dependencies: [
                "AlloyHighlight",
                "AlloyCore",
                .product(name: "MetalUICodeBuffer", package: "MetalUI"),
                .product(name: "SwiftTreeSitter", package: "SwiftTreeSitter"),
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "MetalUITesting", package: "MetalUI"),
            ]
        ),
        .testTarget(
            name: "AlloyTerminalTests",
            dependencies: ["AlloyTerminal", "AlloyCore", "AlloyTestSupport",
                           .product(name: "MetalUITerminal", package: "MetalUI")]
        ),
        .testTarget(
            name: "AlloyKitTests",
            dependencies: [
                "AlloyKit",
                "AlloyTerminal",
                "AlloyLSP",
                "AlloyRPC",
                "AlloyPlugins",
                "AlloyRemote",
                "AlloyTestSupport",
                "AlloyLSPTestSupport",
                "AlloyFakeLSP",
                "AlloyFakePlugin",
                // The daemon the remote-window tests reach through the fake ssh (built beside the tests).
                "AlloyHost",
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "MetalUITesting", package: "MetalUI"),
                .product(name: "MetalUITestingSnapshot", package: "MetalUI"),
                .product(name: "MetalUITerminalUI", package: "MetalUI"),
            ],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "ReleaseScriptTests"),
        // Linux-only tests of the host build (placeholder until Task 2 onwards).
        .testTarget(name: "AlloyLinuxTests", dependencies: ["AlloyRemote", "AlloyRPC", "AlloyCore", "AlloyTestSupport", "AlloyHost"]),
        // Test-only executable of the Linux harness: Foundation only, prints `alloy-linux-smoke ok <uname -m>`.
        .executableTarget(name: "AlloyLinuxSmoke", linkerSettings: icuLinkerSettings),
]

let package = Package(
    name: "Alloy",
    platforms: [.macOS(.v14)],
    products: linuxHost ? allProducts.filter { linuxProducts.contains($0.name) } : allProducts,
    dependencies: linuxHost ? [metalUI] : [metalUI] + allDependencies,
    targets: linuxHost
        ? allTargets.filter { linuxTargets.contains($0.name) }
        : allTargets.filter { $0.name != "AlloyLinuxTests" },
    swiftLanguageModes: [.v6]
)
