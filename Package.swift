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
        // Streaming decompression of .jsonl.zst session logs.
        .package(url: "https://github.com/facebook/zstd", exact: "1.5.7"),
        // The HTTP server for phones and other Macs.
        .package(url: "https://github.com/apple/swift-nio", from: "2.86.0"),
        // Updates for the released app: an appcast on GitHub Releases, archives signed with an EdDSA key.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.11.1")
    ],
    targets: [
        .target(
            name: "CrossBarUsage"
        ),
        .target(
            name: "CrossBarSystem"
        ),
        .target(
            name: "CrossBarMessages",
            dependencies: ["CrossBarUsage"]
        ),
        .target(
            name: "CrossBarLinkLines",
            dependencies: ["CrossBarMessages"]
        ),
        .target(
            name: "CrossBarServer",
            dependencies: [
                "CrossBarSystem",
                "CrossBarMessages",
                "CrossBarUsage",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        // For work on the web dashboard and for tests. It never ships.
        .executableTarget(
            name: "crossbar-server",
            dependencies: ["CrossBarServer", "CrossBarMessages", "CrossBarLinkLines"],
            path: "Sources/CrossBarServerTool"
        ),
        .target(
            name: "CrossBarSeats",
            dependencies: ["CrossBarSystem", "CrossBarMessages", "CrossBarSessions"],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarSessions",
            dependencies: [
                "CrossBarSystem",
                .product(name: "libzstd", package: "zstd")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "CrossBarLink",
            dependencies: ["CrossBarMessages", "CrossBarSystem", "CrossBarServer"]
        ),
        // Accounts, their sign-ins and their limits, without anything that draws: the command line tool uses it too.
        .target(
            name: "CrossBarAccounts",
            dependencies: ["CrossBarSystem", "CrossBarMessages", "CrossBarSeats"]
        ),
        .target(
            name: "CrossBarKit",
            dependencies: [
                "CrossBarAccounts",
                "CrossBarSystem",
                "CrossBarUsage",
                "CrossBarSeats",
                "CrossBarLink",
                "CrossBarSessions",
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")
            ],
            resources: [
                .copy("Resources/ProviderIcons")
            ]
        ),
        .executableTarget(
            name: "CrossBarApp",
            dependencies: [
                "CrossBarKit",
                .product(name: "Sparkle", package: "Sparkle")
            ]
        ),
        .executableTarget(
            name: "CrossBarCLI",
            dependencies: ["CrossBarAccounts", "CrossBarLink", "CrossBarServer", "CrossBarSeats", "CrossBarSessions", "CrossBarUsage"]
        ),
        .testTarget(
            name: "CrossBarUsageTests",
            dependencies: ["CrossBarUsage"]
        ),
        .testTarget(
            name: "CrossBarSessionsTests",
            dependencies: [
                "CrossBarSessions",
                .product(name: "libzstd", package: "zstd")
            ],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "CrossBarSeatsTests",
            dependencies: ["CrossBarSystem", "CrossBarSeats", "CrossBarSessions"]
        ),
        .testTarget(
            name: "CrossBarServerTests",
            dependencies: ["CrossBarServer", "CrossBarMessages", "CrossBarLinkLines", "CrossBarUsage", "CrossBarSystem"]
        ),
        .testTarget(
            name: "CrossBarLinkTests",
            dependencies: ["CrossBarLink", "CrossBarLinkLines", "CrossBarServer", "CrossBarUsage"]
        ),
        .testTarget(
            name: "CrossBarKitTests",
            dependencies: [
                "CrossBarKit",
                "CrossBarMessages",
                "CrossBarAccounts",
                "CrossBarSeats",
                "CrossBarSessions",
                "CrossBarLink",
                "CrossBarLinkLines",
                "CrossBarServer",
                "CrossBarUsage"
            ]
        ),
        .testTarget(
            name: "CrossBarCLITests",
            dependencies: ["CrossBarCLI", "CrossBarAccounts", "CrossBarSeats", "CrossBarUsage"]
        )
    ]
)
