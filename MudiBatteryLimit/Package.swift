// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MudiBatteryLimit",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "MudiBatteryLimit")]
)
