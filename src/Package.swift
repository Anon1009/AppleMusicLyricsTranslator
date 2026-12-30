// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AppleMusicLyricsTranslator",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "AppleMusicLyricsTranslator",
            targets: ["AppleMusicLyricsTranslator"]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppleMusicLyricsTranslator",
            path: "Sources/AppleMusicLyricsTranslator"
        ),
        .testTarget(
            name: "LyricsTests",
            dependencies: ["AppleMusicLyricsTranslator"]
        )
    ]
)
