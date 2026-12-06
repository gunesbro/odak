// swift-tools-version: 5.10
import PackageDescription

var products: [Product] = [
    .library(name: "LIFKit", targets: ["LIFKit"]),
    .library(name: "LIFMCP", targets: ["LIFMCP"]),
]

var targets: [Target] = [
    .target(name: "LIFKit"),
    .target(name: "LIFMCP"),
    .testTarget(name: "LIFKitTests", dependencies: ["LIFKit"], resources: [.copy("Fixtures")]),
    .testTarget(name: "LIFMCPTests", dependencies: ["LIFMCP"]),
]

#if os(macOS)
products += [
    .library(name: "LIFRender", targets: ["LIFRender"]),
    .executable(name: "Odak", targets: ["Odak"]),
    .executable(name: "odak-mcp", targets: ["odak-mcp"]),
]
targets += [
    .target(name: "LIFRender", dependencies: ["LIFKit"], resources: [.process("Shaders.metal")]),
    .target(name: "OdakCore", dependencies: ["LIFKit", "LIFRender", "LIFMCP"]),
    .executableTarget(name: "Odak", dependencies: ["OdakCore", "LIFKit", "LIFRender", "LIFMCP"]),
    .executableTarget(name: "odak-mcp"),
    .testTarget(name: "LIFRenderTests", dependencies: ["LIFRender"]),
    .testTarget(name: "OdakCoreTests", dependencies: ["OdakCore"]),
]
#endif

// Complete concurrency checking everywhere (Swift 5 language mode); the build must stay warning-free.
for target in targets {
    target.swiftSettings = (target.swiftSettings ?? []) + [.enableExperimentalFeature("StrictConcurrency")]
}

let package = Package(
    name: "Odak",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
