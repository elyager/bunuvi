// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Bunuvi",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Bunuvi", targets: ["Bunuvi"]),
        .executable(name: "ModelLab", targets: ["ModelLab"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.12.0"),
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", exact: "0.1.3"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", from: "0.30.6"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.7.0"),
    ],
    targets: [
        .target(
            name: "SpeechCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLX", package: "mlx-swift"),
            ],
            resources: [.copy("Resources/cohere_server.py")]
        ),
        .executableTarget(
            name: "Bunuvi",
            dependencies: [
                "SpeechCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ]
        ),
        .executableTarget(
            name: "ModelLab",
            dependencies: ["SpeechCore"],
            resources: [
                .copy("Resources/phonon_worker.py"),
                .copy("Resources/mlx_audio_worker.py"),
                .copy("Resources/tinyasr_worker.py"),
            ]
        ),
        .testTarget(
            name: "BunuviTests",
            dependencies: ["Bunuvi", "SpeechCore"]
        ),
        .testTarget(
            name: "ModelLabTests",
            dependencies: ["ModelLab", "SpeechCore"]
        ),
    ]
)
