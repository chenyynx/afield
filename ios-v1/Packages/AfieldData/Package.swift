// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AfieldData",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "AfieldData", targets: ["AfieldData"]),
    ],
    dependencies: [
        .package(name: "AfieldClientCore", path: "../AfieldClientCore"),
        .package(name: "MeshCall", path: "../../Vendor/meshcall-swift"),
    ],
    targets: [
        .target(
            name: "AfieldData",
            dependencies: [
                .product(name: "AfieldClientCore", package: "AfieldClientCore"),
                .product(name: "MeshCall", package: "MeshCall"),
            ]
        ),
        .testTarget(
            name: "AfieldDataTests",
            dependencies: [
                "AfieldData",
                .product(name: "AfieldClientCore", package: "AfieldClientCore"),
                .product(name: "MeshCall", package: "MeshCall"),
            ]
        ),
    ]
)
