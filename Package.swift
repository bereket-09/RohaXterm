// swift-tools-version:6.0
import PackageDescription

// FreeRDP 3 comes from Homebrew (`brew install freerdp`), or from the prefix that
// scripts/build-rdp-deps.sh fills (release builds). scripts/build-app.sh copies the
// dylibs into the .app and rewrites their install names.
let rdp = Context.environment["TERMDECK_RDP_PREFIX"] ?? "/opt/homebrew"

let package = Package(
    name: "TermDeck",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
    ],
    targets: [
        .target(
            name: "CFreeRDPBridge",
            path: "Sources/CFreeRDPBridge",
            cSettings: [
                .unsafeFlags(["-I\(rdp)/include/freerdp3", "-I\(rdp)/include/winpr3", "-Wno-deprecated-declarations"]),
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(rdp)/lib"]),
                .linkedLibrary("freerdp-client3"),
                .linkedLibrary("freerdp3"),
                .linkedLibrary("winpr3"),
            ]
        ),
        .executableTarget(
            name: "TermDeck",
            dependencies: [
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "CFreeRDPBridge",
            ],
            path: "Sources/TermDeck",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
