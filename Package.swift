// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LogiScroll",
    platforms: [.macOS(.v13)],
    targets: [
        // The controller: HID++ over IOKit, the wheel, the scroller, the settings.
        .target(name: "LogiCore"),
        // The app: starts the controller and shows the settings window.
        .executableTarget(name: "LogiScroll", dependencies: ["LogiCore"]),
        .testTarget(name: "LogiScrollTests", dependencies: ["LogiScroll", "LogiCore"]),
        .testTarget(name: "LogiCoreTests", dependencies: ["LogiCore"],
                    resources: [.copy("Resources")]),
    ]
)
