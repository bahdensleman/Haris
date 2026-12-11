// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "BatteryBar",
    platforms: [.macOS(.v13)],
    dependencies: [
        // Sales task 5: updates. The only external dependency, approved by the owner; pinned exactly.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")
    ],
    targets: [
        .executableTarget(
            name: "BatteryBar",
            dependencies: ["BatteryBarCore", "BatteryBarPlatform", "DiskScanCore",
                           .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/BatteryBar",
            exclude: ["Shell.swift"],
            linkerSettings: [
                .linkedFramework("AppKit"), .linkedFramework("IOKit"),
                .linkedFramework("SystemConfiguration"), .linkedFramework("ServiceManagement"),
            ]
        ),
        .target(
            name: "BatteryBarCore",
            path: "Sources/BatteryBarCore"
        ),
        .target(
            name: "DiskScanCore",
            path: "Sources/DiskScanCore"
        ),
        .target(
            name: "BatteryBarPlatform",
            dependencies: ["BatteryBarCore"],
            path: "Sources",
            sources: ["BatteryBarPlatform", "BatteryBar/Shell.swift"],
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("SystemConfiguration"),
                             .linkedFramework("UserNotifications")]
        ),
        .testTarget(
            name: "NativeAdapterTests",
            dependencies: ["BatteryBarPlatform", "BatteryBarCore"],
            path: "Tests/NativeAdapterTests"
        ),
        .testTarget(
            name: "DiskScanCoreTests",
            dependencies: ["DiskScanCore"],
            path: "Tests/DiskScanCoreTests"
        ),
        .testTarget(
            name: "BatteryBarCoreTests",
            dependencies: ["BatteryBarCore"],
            path: "Tests/BatteryBarCoreTests"
        ),
        .testTarget(
            name: "BatteryBarModuleTests",
            dependencies: ["BatteryBar", "BatteryBarCore", "BatteryBarPlatform", "DiskScanCore"],
            path: "Tests/BatteryBarModuleTests"
        ),
        .testTarget(
            name: "BatteryBarShellTests",
            dependencies: ["BatteryBar"],
            path: "scripts",
            exclude: ["check.sh", "make-icon.swift"],
            sources: ["shell-harness.swift"],
            swiftSettings: [.define("BATTERYBAR_SWIFT_TESTS")]
        )
    ]
)
