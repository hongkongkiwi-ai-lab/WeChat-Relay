// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WeChatDesktop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "WeChatDesktop", targets: ["WeChatDesktop"])
    ],
    targets: [
        .executableTarget(
            name: "WeChatDesktop",
            path: "Sources/WeChatDesktop",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("Network"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .testTarget(name: "WeChatDesktopTests", dependencies: ["WeChatDesktop"])
    ]
)
