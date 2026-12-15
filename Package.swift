// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "M7Manager",
    platforms: [.macOS("15.0")],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0")],
    targets: [.executableTarget(
        name: "M7Manager",
        dependencies: [.product(name: "Sparkle", package: "Sparkle")],
        // The framework is copied next to the executable's bundle by build-common.sh.
        linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
    )]
)
