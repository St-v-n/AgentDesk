// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentDesk",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.7")],
    targets: [
        .executableTarget(name: "AgentDesk", dependencies: ["SwiftTerm"], swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals")]),
        .testTarget(name: "AgentDeskTests", dependencies: ["AgentDesk"]),
    ],
    swiftLanguageModes: [.v5]
)
