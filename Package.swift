// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AgentAudio",
    platforms: [
        .macOS("14.2"),
    ],
    products: [
        .executable(name: "agent-audio", targets: ["AgentAudio"]),
        .library(name: "AgentAudioCore", targets: ["AgentAudioCore"]),
    ],
    targets: [
        .target(
            name: "CRingBuffer",
            publicHeadersPath: "include"
        ),
        .target(
            name: "AgentAudioCore",
            dependencies: ["CRingBuffer"]
        ),
        .executableTarget(
            name: "AgentAudio",
            dependencies: ["AgentAudioCore"],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "AgentAudioCoreTests",
            dependencies: ["AgentAudioCore", "CRingBuffer"]
        ),
    ]
)
