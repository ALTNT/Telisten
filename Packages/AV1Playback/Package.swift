// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AV1Playback",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "AV1Playback", targets: ["AV1Playback"])],
    targets: [
        .binaryTarget(name: "Libdav1d",
                      url: "https://github.com/mpvkit/libdav1d-build/releases/download/1.5.3/Libdav1d.xcframework.zip",
                      checksum: "d1a32ae6a1f0193e9f05c44c9176844af7f6d2a58cb33843f6f1b8dfd9224083"),
        .target(name: "CDav1dVideo", dependencies: ["Libdav1d"]),
        .target(name: "AV1Playback", dependencies: ["CDav1dVideo"], resources: [.copy("dav1d-LICENSE.txt")]),
        .testTarget(name: "AV1PlaybackTests", dependencies: ["AV1Playback"], resources: [.copy("av1-aac.mp4"), .copy("av1-10bit.mp4")])
    ]
)
