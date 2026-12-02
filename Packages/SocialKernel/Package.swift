// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "SocialKernel",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    // `.static` is LOAD-BEARING for the ReticaSocial app target (same reason as Nbhd's kernel):
    // built as dynamic package frameworks, Xcode's link step for each framework omits
    // ComposableArchitecture's own dependencies (Dependencies, CasePaths, IdentifiedCollections,
    // ...) and the app fails with undefined symbols. Static libraries resolve every symbol at the
    // app executable's final link, where TCA is present.
    //
    // COUPLED INVARIANT: a hosted (app-loaded) test bundle must link NO product of this package.
    // It inherits every symbol from the host app through BUNDLE_LOADER; linking a static product
    // into it too duplicates the code across two images (duplicate ObjC classes, two copies of
    // every DependencyKey static). Tests for this package's code are package tests
    // (`swift test --package-path Packages/SocialKernel`).
    //
    // An app extension (the notification service extension linking SocialNotify) is a separate
    // image in a separate process, so its static copy duplicates nothing at runtime.
    products: [
        .library(name: "SocialNotify", type: .static, targets: ["SocialNotify"]),
        .library(name: "SocialKernel", type: .static, targets: ["SocialKernel"]),
        .library(name: "SocialMesh", type: .static, targets: ["SocialMesh"]),
        .library(name: "SocialMeshTestSupport", type: .static, targets: ["SocialMeshTestSupport"]),
        .library(name: "SocialStore", type: .static, targets: ["SocialStore"]),
        .library(name: "SocialPush", type: .static, targets: ["SocialPush"]),
        .library(name: "SocialFeatures", type: .static, targets: ["SocialFeatures"]),
        .library(name: "SocialUI", type: .static, targets: ["SocialUI"]),
    ],
    dependencies: [
        // Local siblings: apps/ReticaSocial/Packages/SocialKernel -> ios/pods/...
        .package(path: "../../../../pods/ReTiCA"),
        .package(path: "../../../../pods/ReTiCAPush"),
        .package(url: "https://github.com/pointfreeco/swift-composable-architecture", from: "1.26.0"),
        .package(url: "https://github.com/pointfreeco/sqlite-data", from: "1.11.0"),
    ],
    targets: [
        // The notification service extension's only ReticaSocial dependency. No TCA, no SQLite:
        // keep it that way (the extension has a small memory budget).
        .target(
            name: "SocialNotify",
            dependencies: [
                .product(name: "ReTiCA", package: "ReTiCA"),
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
                .product(name: "ReTiCAPushCore", package: "ReTiCAPush"),
            ]
        ),
        .testTarget(
            name: "SocialNotifyTests",
            dependencies: [
                "SocialNotify",
                .product(name: "ReTiCA", package: "ReTiCA"),
            ]
        ),
        .target(
            name: "SocialKernel",
            dependencies: [
                "SocialNotify",
                .product(name: "ReTiCA", package: "ReTiCA"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "SocialKernelTests",
            dependencies: [
                "SocialKernel",
                .product(name: "ReTiCA", package: "ReTiCA"),
            ]
        ),
        // The live bridge from MeshClient to ReTiCA's transport (plan 2).
        .target(
            name: "SocialMesh",
            dependencies: [
                "SocialKernel",
                .product(name: "ReTiCANode", package: "ReTiCA"),
                .product(name: "ReTiCATransport", package: "ReTiCA"),
                .product(name: "ReTiCAInterfaces", package: "ReTiCA"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "SocialMeshTests",
            dependencies: [
                "SocialMesh",
                "SocialKernel",
                "SocialNotify",
                .product(name: "ReTiCA", package: "ReTiCA"),
                .product(name: "ReTiCANode", package: "ReTiCA"),
                .product(name: "ReTiCATransport", package: "ReTiCA"),
                .product(name: "ReTiCAInterfaces", package: "ReTiCA"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        // In-memory fabric of MeshClients for scenario tests (plan 2).
        .target(
            name: "SocialMeshTestSupport",
            dependencies: [
                "SocialKernel",
                "SocialNotify",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "SocialMeshTestSupportTests",
            dependencies: [
                "SocialMeshTestSupport",
                "SocialKernel",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .target(
            name: "SocialStore",
            dependencies: [
                "SocialKernel",
                .product(name: "SQLiteData", package: "sqlite-data"),
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "SocialStoreTests",
            dependencies: [
                "SocialStore",
                "SocialKernel",
                .product(name: "ReTiCA", package: "ReTiCA"),
                .product(name: "ReTiCAKeychain", package: "ReTiCA"),
                .product(name: "SQLiteData", package: "sqlite-data"),
            ]
        ),
        // Push registration with the Gaefu hub (plan 6). App-only (TCA); the extension never links it.
        .target(
            name: "SocialPush",
            dependencies: [
                "SocialNotify",
                .product(name: "ReTiCAPush", package: "ReTiCAPush"),
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .target(
            name: "SocialFeatures",
            dependencies: [
                "SocialNotify",
                "SocialKernel",
                "SocialStore",
                "SocialPush",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .testTarget(
            name: "SocialFeaturesTests",
            dependencies: [
                "SocialFeatures",
                "SocialKernel",
                "SocialStore",
                "SocialMeshTestSupport",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
        .target(
            name: "SocialUI",
            dependencies: [
                "SocialFeatures",
                "SocialKernel",
                .product(name: "ComposableArchitecture", package: "swift-composable-architecture"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
