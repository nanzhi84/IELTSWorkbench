// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IELTSWorkbench",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "IELTSWorkbench", targets: ["IELTSWorkbench"]),
        .executable(name: "ielts-cli", targets: ["ielts-cli"]),
        .library(name: "IELTSData", targets: ["IELTSData"]),
        .library(name: "IELTSWeb", targets: ["IELTSWeb"]),
        .library(name: "IELTSViews", targets: ["IELTSViews"]),
        .library(name: "IELTSAppCore", targets: ["IELTSAppCore"]),
    ],
    targets: [
        .target(
            name: "IELTSData",
            path: "Sources/Data",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "IELTSWeb",
            dependencies: ["IELTSData"],
            path: "Sources/Web",
            resources: [
                .copy("KoolearnCaptureBridge.js")
            ]
        ),
        .target(
            name: "IELTSViews",
            dependencies: ["IELTSData", "IELTSWeb"],
            path: "Sources/Views",
            resources: [
                .copy("Resources/Fonts")
            ]
        ),
        .target(
            name: "IELTSAppCore",
            dependencies: ["IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Sources/App"
        ),
        .executableTarget(
            name: "IELTSWorkbench",
            dependencies: ["IELTSAppCore"],
            path: "Sources/AppMain"
        ),
        .executableTarget(
            name: "ielts-cli",
            dependencies: ["IELTSData", "IELTSWeb"],
            path: "Sources/CoreCLI"
        ),
        .testTarget(
            name: "IELTSAppCoreTests",
            dependencies: ["IELTSAppCore", "IELTSData", "IELTSViews", "IELTSWeb"],
            path: "Tests/IELTSAppCoreTests"
        ),
    ]
)
