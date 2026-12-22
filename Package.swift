// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "swift-git",
    platforms: [
        .macOS(.v15),
        .iOS(.v18),
        .visionOS(.v2),
    ],
    products: [
        .library(name: "SwiftGit", targets: ["SwiftGit"]),
    ],
    targets: [
        .target(
            name: "SwiftGit",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny"),
            ],
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
        .testTarget(
            name: "SwiftGitTests",
            dependencies: ["SwiftGit"]
        ),
        .testTarget(
            name: "Benchmarks",
            dependencies: ["SwiftGit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
