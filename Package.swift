// swift-tools-version: 5.10
import PackageDescription

var products: [Product] = [
    .library(name: "LIFKit", targets: ["LIFKit"]),
    .library(name: "LIFMCP", targets: ["LIFMCP"]),
]

var targets: [Target] = [
    .target(name: "LIFKit"),
    .target(name: "LIFMCP"),
    .testTarget(name: "LIFKitTests", dependencies: ["LIFKit"], exclude: ["Fixtures"]),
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
    // SwiftUI views and view models; `Odak` keeps only `@main` and the app delegate so the UI is testable.
    .target(name: "OdakUI", dependencies: ["OdakCore", "LIFKit", "LIFRender"], resources: [.process("Resources")]),
    .executableTarget(name: "Odak", dependencies: ["OdakUI", "OdakCore", "LIFKit", "LIFRender", "LIFMCP"]),
    .executableTarget(name: "odak-mcp"),
    .testTarget(name: "LIFRenderTests", dependencies: ["LIFRender"]),
    .testTarget(name: "OdakCoreTests", dependencies: ["OdakCore"]),
    .testTarget(name: "OdakUITests", dependencies: ["OdakUI", "OdakCore", "LIFKit", "LIFRender"]),
]
#endif

// Complete concurrency checking everywhere (Swift 5 language mode); the build must stay warning-free.
for target in targets {
    target.swiftSettings = (target.swiftSettings ?? []) + [.enableExperimentalFeature("StrictConcurrency")]
    // SwiftUI views are size-heavy and not on any hot path (rendering, IO and histograms live elsewhere):
    // optimise the UI module for size in release builds (owner priority: smallest binary).
    if target.name == "OdakUI" {
        target.swiftSettings! += [.unsafeFlags(["-Osize"], .when(configuration: .release))]
    }
}

let package = Package(
    name: "Odak",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
