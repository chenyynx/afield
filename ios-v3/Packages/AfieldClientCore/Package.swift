// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AfieldClientCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "AfieldClientCore", targets: ["AfieldClientCore"]),
    ],
    dependencies: [
        .package(name: "MeshCall", path: "../../Vendor/meshcall-swift"),
    ],
    targets: [
        .target(
            name: "AfieldClientCore",
            dependencies: [
                .product(name: "MeshCall", package: "MeshCall"),
            ],
            resources: [
                .copy("PrivacyInfo.xcprivacy"),
            ]
        ),
        .testTarget(
            name: "AfieldClientCoreTests",
            dependencies: ["AfieldClientCore"]
        ),
    ]
)
