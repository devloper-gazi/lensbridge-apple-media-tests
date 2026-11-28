// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LensBridgeMediaSample",
    platforms: [.iOS(.v16)],
    products: [.library(name: "LensBridgeMediaSample", targets: ["LensBridgeMediaSample"])],
    targets: [
        .target(name: "LensBridgeMediaSample"),
        .testTarget(name: "LensBridgeMediaSampleTests", dependencies: ["LensBridgeMediaSample"])
    ]
)
