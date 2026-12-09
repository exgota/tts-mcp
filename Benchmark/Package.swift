// swift-tools-version: 6.2
import PackageDescription

// Benchmark and verification harness for tts-mcp. It is a separate package so the shipped
// binary never links the speech recognizer used as the transcription oracle.
let package = Package(
    name: "TTSBenchmark",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(name: "tts-mcp", path: ".."),
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "5be40c5efd544dfa8dcc6feea22c8068e5a10763", traits: []),
    ],
    targets: [
        .executableTarget(
            name: "TTSBenchmark",
            dependencies: [
                .product(name: "SpeechEngine", package: "tts-mcp"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]),
    ],
    swiftLanguageModes: [.v5]
)
