// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WeChatMobile",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "WeChatMobileKit", targets: ["WeChatMobileKit"])
    ],
    targets: [
        .target(
            name: "WeChatMobileKit",
            path: "Sources/WeChatMobile"
        ),
        .testTarget(
            name: "WeChatMobileKitTests",
            dependencies: ["WeChatMobileKit"],
            path: "Tests/WeChatMobileKitTests"
        )
    ]
)
