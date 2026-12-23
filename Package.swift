// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QuotaBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "QuotaBar"),
        .testTarget(name: "QuotaBarTests", dependencies: ["QuotaBar"])
    ]
)
