// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MoteHost",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "MoteHostApp", targets: ["MoteHostApp"]),
        .executable(name: "MoteBenchmark", targets: ["MoteBenchmark"]),
    ],
    targets: [
        .target(
            name: "CMoteFFI",
            path: "Sources/CMoteFFI",
            publicHeadersPath: ".",
            linkerSettings: [
                .unsafeFlags(["-LSources/CMoteFFI", "-lmote_ffi"]),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation"),
                .linkedLibrary("resolv"),
            ]
        ),
        .target(
            name: "MoteFFIBindings",
            dependencies: ["CMoteFFI"],
            path: "Sources/MoteFFIBindings"
        ),
        .target(
            name: "CaptureEngine",
            path: "Sources/CaptureEngine",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .target(
            name: "VirtualDisplay",
            path: "Sources/VirtualDisplay",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
            ]
        ),
        .target(
            name: "SemanticEngine",
            path: "Sources/SemanticEngine",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Vision"),
            ]
        ),
        .target(
            name: "HostCore",
            dependencies: [
                "MoteFFIBindings",
                "CaptureEngine",
                "VirtualDisplay",
                "SemanticEngine",
            ],
            path: "Sources/HostCore"
        ),
        .executableTarget(
            name: "MoteHostApp",
            dependencies: [
                "HostCore",
                "MoteFFIBindings",
                "SemanticEngine",
            ],
            path: "Sources/MoteHostApp"
        ),
        .executableTarget(
            name: "MoteBenchmark",
            dependencies: [
                "HostCore",
                "MoteFFIBindings",
                "CaptureEngine",
                "VirtualDisplay",
                "SemanticEngine",
            ],
            path: "Sources/MoteBenchmark"
        ),
    ]
)
