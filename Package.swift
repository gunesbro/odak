// swift-tools-version: 5.10
import PackageDescription
import Foundation

var products: [Product] = [
    .library(name: "LIFKit", targets: ["LIFKit"]),
    .library(name: "LIFMCP", targets: ["LIFMCP"]),
    .library(name: "LIFAnalysis", targets: ["LIFAnalysis"]),
    .executable(name: "odak-mcp", targets: ["odak-mcp"]),
]

var targets: [Target] = [
    .target(name: "LIFKit"),
    .target(name: "LIFMCP"),
    // Quantification (puncta, cells): pure Swift, no Accelerate, so Linux and macOS give identical numbers.
    .target(name: "LIFAnalysis", dependencies: ["LIFKit"]),
    // The `odak-mcp` stdio bridge: portable logic (headers, forwarding, launch policy) in a library so it is
    // tested on Linux too; `odak-mcp` itself is a two-line `main.swift`.
    .target(name: "OdakBridgeCore", dependencies: ["LIFMCP"]),
    .executableTarget(name: "odak-mcp", dependencies: ["OdakBridgeCore"]),
    // Validation CLI for `.github/workflows/validate-analysis.yml` (fixtures + Odak's outputs); not shipped.
    .executableTarget(name: "odak-analyze", dependencies: ["LIFAnalysis"]),
    .testTarget(name: "LIFKitTests", dependencies: ["LIFKit"], exclude: ["Fixtures"]),
    .testTarget(name: "LIFMCPTests", dependencies: ["LIFMCP", "OdakBridgeCore"]),
    .testTarget(name: "LIFAnalysisTests", dependencies: ["LIFAnalysis", "LIFKit"]),
]

#if os(macOS)
products += [
    .library(name: "LIFRender", targets: ["LIFRender"]),
    .executable(name: "Odak", targets: ["Odak"]),
]
targets += [
    .target(name: "LIFRender", dependencies: ["LIFKit"], resources: [.process("Shaders.metal")]),
    .target(name: "OdakCore", dependencies: ["LIFKit", "LIFRender", "LIFMCP", "LIFAnalysis"]),
    // SwiftUI views and view models; `Odak` keeps only `@main` and the app delegate so the UI is testable.
    .target(name: "OdakUI", dependencies: ["OdakCore", "LIFKit", "LIFRender", "LIFAnalysis"], resources: [.process("Resources")]),
    .executableTarget(name: "Odak", dependencies: ["OdakUI", "OdakCore", "LIFKit", "LIFRender", "LIFMCP", "LIFAnalysis"]),
    // Performance probe for `.github/workflows/perf.yml`; not shipped in the app bundle.
    .executableTarget(name: "odak-bench", dependencies: ["OdakCore", "LIFKit", "LIFAnalysis"]),
    .testTarget(name: "LIFRenderTests", dependencies: ["LIFRender"]),
    .testTarget(name: "OdakCoreTests", dependencies: ["OdakCore", "LIFMCP", "LIFAnalysis"]),
    .testTarget(name: "OdakUITests", dependencies: ["OdakUI", "OdakCore", "LIFKit", "LIFRender", "LIFMCP", "LIFAnalysis"]),
]
#endif

// ODAK_ANALYSIS_ONLY=1 keeps only LIFKit + LIFAnalysis and their tests: CI runs the analysis speed gates in a
// release build without compiling the app's test targets (which use debug-only hooks).
if ProcessInfo.processInfo.environment["ODAK_ANALYSIS_ONLY"] != nil {
    let keep: Set<String> = ["LIFKit", "LIFAnalysis", "LIFAnalysisTests"]
    targets = targets.filter { keep.contains($0.name) }
    products = products.filter { ["LIFKit", "LIFAnalysis"].contains($0.name) }
}

// Complete concurrency checking everywhere (Swift 5 language mode); the build must stay warning-free.
for target in targets {
    target.swiftSettings = (target.swiftSettings ?? []) + [.enableExperimentalFeature("StrictConcurrency")]
}

// Release builds of the UI-side targets optimise for size (binary budget, owner ruling 2026-12-07); the hot paths
// in LIFKit and LIFRender keep -O. `unsafeFlags` is fine here: Odak is a root package, never a dependency.
// ODAK_NO_OSIZE=1 builds them with -O instead (A/B performance runs).
let sizeOptimised = ProcessInfo.processInfo.environment["ODAK_NO_OSIZE"] == nil
for target in targets where sizeOptimised && ["OdakCore", "OdakUI", "Odak"].contains(target.name) {
    target.swiftSettings = (target.swiftSettings ?? []) + [.unsafeFlags(["-Osize"], .when(configuration: .release))]
}

// The app exports no symbols in release (nothing loads it as a library or looks symbols up with dlsym): every public
// declaration of the linked modules then stops being a dead-strip root and `strip -x` can drop its name (binary size,
// v1.1 Task D1 fix round). Debug builds and the test targets are unchanged.
for target in targets where target.name == "Odak" {
    target.linkerSettings = (target.linkerSettings ?? [])
        + [.unsafeFlags(["-Xlinker", "-no_exported_symbols"], .when(configuration: .release))]
}

let package = Package(
    name: "Odak",
    defaultLocalization: "en",
    platforms: [.macOS(.v14)],
    products: products,
    targets: targets
)
