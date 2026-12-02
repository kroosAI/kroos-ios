// swift-tools-version:5.9
// KroosKit: the Kroos AI Chatbot for iOS (and macOS) apps.
import PackageDescription

let package = Package(
    name: "KroosKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "KroosKit", targets: ["KroosKit"])],
    targets: [
        .target(name: "KroosKit", path: "Sources/KroosKit"),
        .testTarget(name: "KroosKitTests", dependencies: ["KroosKit"], path: "Tests/KroosKitTests"),
    ]
)
