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
        // The HTTP server for phones and other Macs.
        .package(url: "https://github.com/apple/swift-nio", from: "2.86.0"),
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
            name: "CrossBarFiles",
            path: "Sources/CrossBarFiles",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CrossBarMessages",
            dependencies: ["CrossBarUsage"],
            path: "Sources/CrossBarMessages",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CrossBarServer",
            dependencies: [
                "CrossBarMessages",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ],
            path: "Sources/CrossBarServer",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // For work on the web dashboard and for tests. It never ships.
        .executableTarget(
            name: "crossbar-server",
            dependencies: ["CrossBarServer", "CrossBarMessages"],
            path: "Sources/CrossBarServerTool",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CrossBarSeats",
            dependencies: ["CrossBarFiles", "CrossBarMessages"],
            path: "Sources/CrossBarSeats",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarSessions",
            dependencies: ["CrossBarFiles", "CrossBarUsage"],
            path: "Sources/CrossBarSessions",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarLink",
            dependencies: ["CrossBarMessages", "CrossBarServer"],
            path: "Sources/CrossBarLink",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "CrossBarKit",
            dependencies: [
                "CrossBarUsage",
                "CrossBarSeats",
                "CrossBarLink",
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
            dependencies: ["CrossBarKit", "CrossBarLink", "CrossBarServer", "CrossBarSeats", "CrossBarUsage"],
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
            name: "CrossBarSeatsTests",
            dependencies: ["CrossBarFiles", "CrossBarSeats"],
            path: "Tests/CrossBarSeatsTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarServerTests",
            dependencies: ["CrossBarServer", "CrossBarMessages"],
            path: "Tests/CrossBarServerTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarLinkTests",
            dependencies: ["CrossBarLink", "CrossBarSeats"],
            path: "Tests/CrossBarLinkTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarKitTests",
            dependencies: ["CrossBarKit", "CrossBarSeats", "CrossBarSessions", "CrossBarLink"],
            path: "Tests/CrossBarKitTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "CrossBarCLITests",
            dependencies: ["CrossBarCLI", "CrossBarKit", "CrossBarSeats", "CrossBarUsage"],
            path: "Tests/CrossBarCLITests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
