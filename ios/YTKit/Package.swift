// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YTKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "YTCore", targets: ["YTCore"]),
        .library(name: "YTUI", targets: ["YTUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.0.0"),
    ],
    targets: [
        // Everything that is not UI: OAuth, YouTube Data API, quota ledger, RSS, cache, media server client.
        .target(name: "YTCore", dependencies: [.product(name: "GRDB", package: "GRDB.swift")]),
        // SwiftUI screens and the player. The Xcode app target is only an entry point around this.
        .target(name: "YTUI", dependencies: ["YTCore"]),
        .testTarget(name: "YTCoreTests", dependencies: ["YTCore"]),
        .testTarget(name: "YTUITests", dependencies: ["YTUI"]),
    ],
    swiftLanguageModes: [.v5]
)
