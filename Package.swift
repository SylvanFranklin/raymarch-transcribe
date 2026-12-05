// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "raymarch-transcribe",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "raymarch-transcribe", targets: ["RaymarchTranscribe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.5"),
    ],
    targets: [
        .executableTarget(name: "RaymarchTranscribe", dependencies: [
            .product(name: "FluidAudio", package: "FluidAudio"),
        ]),
    ]
)
