// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "CrossBar",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "CrossBar", targets: ["CrossBarApp"]),
        .executable(name: "crossbar-cli", targets: ["CrossBarCLI"])
    ],
    dependencies: [
        // The de-facto standard recorder + global hotkey for Mac apps (System Settings-style field).
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "3.0.1"),
        // Streaming decompression of .jsonl.zst usage logs.
        .package(url: "https://github.com/facebook/zstd", exact: "1.5.7"),
        // Updates for the released app: an appcast on GitHub Releases, archives signed with an EdDSA key.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1")
    ],
    targets: [
        .target(
            name: "CrossBarUsage",
            dependencies: [
                .product(name: "libzstd", package: "zstd")
            ],
            path: "Sources/CrossBarUsage",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarSwitch",
            path: "Sources/CrossBarSwitch",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CrossBarSessions",
            dependencies: ["CrossBarSwitch", "CrossBarUsage"],
            path: "Sources/CrossBarSessions",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarKit",
            dependencies: [
                "CrossBarUsage",
                "CrossBarSwitch",
                "CrossBarSessions",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")
            ],
            path: "Sources/CrossBarKit",
            resources: [
                .copy("Resources/ProviderIcons")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CrossBarApp",
            dependencies: [
                "CrossBarKit",
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/CrossBarApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "CrossBarCLI",
            dependencies: ["CrossBarKit", "CrossBarSwitch", "CrossBarUsage"],
            path: "Sources/CrossBarCLI",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarUsageTests",
            dependencies: [
                "CrossBarUsage",
                .product(name: "libzstd", package: "zstd")
            ],
            path: "Tests/CrossBarUsageTests",
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarSessionsTests",
            dependencies: [
                "CrossBarSessions",
                .product(name: "libzstd", package: "zstd")
            ],
            path: "Tests/CrossBarSessionsTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarSwitchTests",
            dependencies: ["CrossBarSwitch"],
            path: "Tests/CrossBarSwitchTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarKitTests",
            dependencies: ["CrossBarKit", "CrossBarSessions"],
            path: "Tests/CrossBarKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarCLITests",
            dependencies: ["CrossBarCLI", "CrossBarKit", "CrossBarUsage"],
            path: "Tests/CrossBarCLITests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
