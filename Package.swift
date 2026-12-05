// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Hub",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "HubCore", targets: ["HubCore"]),
        .executable(name: "Hub", targets: ["Hub"]),
    ],
    targets: [
        .target(name: "HubCore"),
        .executableTarget(name: "Hub", dependencies: ["HubCore"]),
        .testTarget(name: "HubCoreTests", dependencies: ["HubCore"]),
    ],
    swiftLanguageModes: [.v5]
)
