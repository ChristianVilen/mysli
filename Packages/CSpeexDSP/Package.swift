// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CSpeexDSP",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CSpeexDSP", targets: ["CSpeexDSP"])
    ],
    targets: [
        .target(
            name: "CSpeexDSP",
            path: "Sources/CSpeexDSP",
            publicHeadersPath: "include",
            cSettings: [
                .define("FLOATING_POINT"),
                .define("USE_KISS_FFT"),
                .define("EXPORT", to: ""),
                .define("DISABLE_WARNINGS"),
                .define("DISABLE_NOTIFICATIONS"),
                .define("RELEASE")
            ]
        )
    ]
)
