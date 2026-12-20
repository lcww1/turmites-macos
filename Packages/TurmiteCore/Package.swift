// swift-tools-version:6.2
// TurmiteCore — pure Swift simulation engine (SPEC.md §4). Zero UI, zero dependencies.
import PackageDescription

let package = Package(
    name: "TurmiteCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TurmiteCore", targets: ["TurmiteCore"])
    ],
    targets: [
        .target(
            name: "TurmiteCore"
        ),
        // Shared by both test targets: the app's preset fixtures (one copy
        // of the repo-relative path — review F092). Not a product.
        .target(
            name: "TurmiteTestSupport",
            dependencies: ["TurmiteCore"]
        ),
        .testTarget(
            name: "TurmiteCoreTests",
            dependencies: ["TurmiteCore", "TurmiteTestSupport"],
            // A format-v1 checkpoint captured from the hunts' writer: the
            // reader must keep restoring it (Q29).
            resources: [.copy("Fixtures")]
        ),
        // Performance benchmarks (SPEC.md §10) — swift test-runnable.
        // Meaningful numbers require `swift test -c release --filter Benchmarks`.
        .testTarget(
            name: "TurmiteBenchmarks",
            dependencies: ["TurmiteCore", "TurmiteTestSupport"]
        ),
    ]
)
