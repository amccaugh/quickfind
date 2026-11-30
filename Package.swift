// swift-tools-version:5.7
// Lets Xcode / SourceKit open the project. The supported build is ./build.sh, which
// compiles with swiftc and assembles the .app bundle (Command Line Tools are enough).
import PackageDescription

let package = Package(
    name: "QuickFind",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "QuickFind",
            path: "Sources/QuickFind",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("Quartz"),
                .linkedFramework("CoreServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("IOKit"),
            ]
        )
    ]
)
