// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "swift-git",
    platforms: [
        .macOS("27.3")
    ],
    products: [
        .library(name: "SwiftGit", targets: ["SwiftGit"])
    ],
    targets: [
        .target(
            name: "SwiftGit",
            swiftSettings: [
                .enableUpcomingFeature("ExistentialAny")
            ],
            linkerSettings: [
                .linkedLibrary("z")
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
