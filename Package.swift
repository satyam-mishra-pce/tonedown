// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ToneDown",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ToneDown", targets: ["ToneDown"]),
        .executable(name: "tonedown-cli", targets: ["tonedown-cli"]),
        .executable(name: "tonedown-bridge", targets: ["tonedown-bridge"]),
        .library(name: "ToneDownKit", targets: ["ToneDownKit"]),
    ],
    dependencies: [
        // Automatic updates. The app bundle embeds Sparkle.framework in Contents/Frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        // Real-time audio core (delay line, censor mask, beep synth). Plain C so the
        // audio I/O threads never touch the Swift runtime, locks, or the allocator.
        .target(name: "CToneDownDSP"),
        .target(
            name: "ToneDownKit",
            dependencies: ["CToneDownDSP"]
        ),
        .executableTarget(
            name: "ToneDown",
            dependencies: ["ToneDownKit", .product(name: "Sparkle", package: "Sparkle")],
            // Find Sparkle.framework in the app bundle's Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .executableTarget(
            name: "tonedown-cli",
            dependencies: ["ToneDownKit"]
        ),
        // Native messaging host the browser extension talks to. Relays bytes to
        // the app's socket; deliberately has no dependencies.
        .executableTarget(name: "tonedown-bridge"),
        .testTarget(
            name: "ToneDownKitTests",
            dependencies: ["ToneDownKit", "CToneDownDSP"]
        ),
    ]
)
