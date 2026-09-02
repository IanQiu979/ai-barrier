// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ai-barrier",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ai-barrier", targets: ["ai-barrier"]),
        .library(name: "AIBarrierKit", targets: ["AIBarrierKit"]),
    ],
    targets: [
        // Thin C shim: libsandbox's sandbox_check() is variadic and libproc is not
        // importable from Swift without a module map, so both live here.
        .target(name: "CSandbox", path: "Sources/CSandbox"),
        .target(name: "AIBarrierKit", dependencies: ["CSandbox"], path: "Sources/AIBarrierKit"),
        .executableTarget(name: "ai-barrier", dependencies: ["AIBarrierKit"], path: "Sources/ai-barrier"),
        .testTarget(name: "AIBarrierKitTests", dependencies: ["AIBarrierKit"], path: "Tests/AIBarrierKitTests"),
    ]
)
