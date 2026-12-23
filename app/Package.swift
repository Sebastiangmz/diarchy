// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Diarchy",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DiarchyCore", targets: ["DiarchyCore"]),
        .library(name: "DiarchyWindowsCore", targets: ["DiarchyWindowsCore"]),
        .executable(name: "Diarchy", targets: ["Diarchy"]),
        .executable(name: "DiarchyWindows", targets: ["DiarchyWindows"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orchetect/MenuBarExtraAccess", exact: "1.3.1"),
    ],
    targets: [
        .target(name: "DiarchyCore"),
        .target(name: "DiarchyWindowsCore", dependencies: ["DiarchyCore"]),
        .executableTarget(
            name: "Diarchy",
            dependencies: [
                "DiarchyCore",
                .product(name: "MenuBarExtraAccess", package: "MenuBarExtraAccess"),
            ]),
        .executableTarget(name: "DiarchyWindows", dependencies: ["DiarchyCore", "DiarchyWindowsCore"]),
        .testTarget(name: "DiarchyCoreTests", dependencies: ["DiarchyCore"]),
        .testTarget(name: "DiarchyWindowsCoreTests", dependencies: ["DiarchyWindowsCore"]),
    ]
)
