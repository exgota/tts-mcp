// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "tts-mcp",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "SpeechEngine", targets: ["SpeechEngine"]),
        .executable(name: "tts-mcp", targets: ["tts-mcp"]),
    ],
    targets: [
        .target(name: "SpeechEngine", exclude: ["Vendored/LICENSE"]),
        .target(name: "AgentHooks"),
        .executableTarget(name: "tts-mcp", dependencies: ["SpeechEngine", "AgentHooks"]),
        .testTarget(name: "SpeechEngineTests", dependencies: ["SpeechEngine"]),
        .testTarget(name: "AgentHooksTests", dependencies: ["AgentHooks"]),
        .testTarget(name: "tts-mcpTests", dependencies: ["tts-mcp", "AgentHooks", "SpeechEngine"]),
    ],
    swiftLanguageModes: [.v5]
)
