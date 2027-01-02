// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "AppActor",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "AppActor",
            targets: ["AppActor"]
        ),
        .library(
            name: "AppActorUI",
            targets: ["AppActorUI"]
        ),
        .library(
            name: "AppActorPlugin",
            targets: ["AppActorPlugin"]
        )
    ],
    targets: [
        .target(
            name: "AppActor",
            path: "Sources/AppActor",
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy")
            ]
        ),
        .target(
            name: "AppActorPlugin",
            dependencies: ["AppActor", "AppActorUI"],
            path: "Sources/AppActorPlugin"
        ),
        .target(
            name: "AppActorScreens",
            dependencies: ["AppActor"],
            path: "Sources/AppActorScreens",
            linkerSettings: [
                .linkedLibrary("z")
            ]
        ),
        .target(
            name: "AppActorUI",
            dependencies: ["AppActor", "AppActorScreens"],
            path: "Sources/AppActorUI"
        ),
        .testTarget(
            name: "AppActorTests",
            dependencies: ["AppActor"],
            path: "Tests/AppActorTests",
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "AppActorPluginTests",
            dependencies: ["AppActorPlugin", "AppActorUI", "AppActor"],
            path: "Tests/AppActorPluginTests"
        ),
        .testTarget(
            name: "AppActorScreensTests",
            dependencies: ["AppActorScreens", "AppActor"],
            path: "Tests/AppActorScreensTests",
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "AppActorUITests",
            dependencies: ["AppActorUI", "AppActorScreens", "AppActor"],
            path: "Tests/AppActorUITests",
            exclude: ["Fixtures"],
            resources: [.copy("FontFixtures")]
        )
    ]
)
