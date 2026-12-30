// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KeyfobApp",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .executable(name: "Keyfob", targets: ["KeyfobApp"]),
    ],
    targets: [
        .executableTarget(
            name: "KeyfobApp",
            path: "Sources/KeyfobApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Combine"),
                .linkedFramework("Network"),
                .linkedFramework("UserNotifications"),
            ]
        ),
    ]
)
