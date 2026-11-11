// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Files",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.1"),
    ],
    targets: [
        .executableTarget(name: "Files", dependencies: ["SwiftTerm"]),
    ]
)
