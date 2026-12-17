// swift-tools-version: 6.2
import PackageDescription

// The app's non-UI core (models, domain, business, repositories, services that
// do not touch SwiftUI views) compiled as a Swift package so `swift test` can
// cover it on macOS. Mirrors the v2 client package layout: the target compiles
// the same source files the app target does (no copies), excluding only the
// directories that need the app shell or UIKit.
//
// The app target's build settings this mirrors: SWIFT_VERSION = 5.0,
// SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor,
// SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY = YES.
let package = Package(
    name: "AfieldAppCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "AfieldAppCore", targets: ["AfieldAppCore"]),
    ],
    dependencies: [
        .package(name: "AfieldClientCore", path: "Packages/AfieldClientCore"),
        .package(name: "AfieldData", path: "Packages/AfieldData"),
        .package(name: "MeshCall", path: "Vendor/meshcall-swift"),
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.11.1"),
    ],
    targets: [
        .target(
            name: "AfieldAppCore",
            dependencies: [
                .product(name: "AfieldClientCore", package: "AfieldClientCore"),
                .product(name: "AfieldData", package: "AfieldData"),
                .product(name: "MeshCall", package: "MeshCall"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Afield",
            exclude: [
                "App",
                "Assets.xcassets",
                "Background",
                "Notifications",
                "Resources",
                "Services",
                "Stores",
                "Views",
                "ios-dark.icon",
                // UIKit-only image rendering (UIImage / UIGraphicsImageRenderer).
                "Business/AccountAvatarProcessor.swift",
            ],
            sources: [
                "API",
                "Network",
                "Models",
                "Domain",
                "Business",
                "Repositories",
                "Diagnostics",
                "PhoneBridge",
                "Data",
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
        .testTarget(
            name: "AfieldAppCoreTests",
            dependencies: [
                "AfieldAppCore",
                .product(name: "AfieldData", package: "AfieldData"),
                .product(name: "AfieldClientCore", package: "AfieldClientCore"),
                .product(name: "MeshCall", package: "MeshCall"),
            ],
            swiftSettings: [
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
