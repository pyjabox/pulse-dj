// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Pulse",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "Pulse", targets: ["PulseApp"]),
        .executable(name: "pulse-lab", targets: ["PulseLab"]),
        .library(name: "PulseCore", targets: ["PulseCore"]),
        .library(name: "PulseAudio", targets: ["PulseAudio"]),
    ],
    targets: [
        // Library scan, the web app's caches (music/.pulse), beat grid, decoding, DJ edits
        .target(name: "PulseCore", dependencies: ["PulseJSMath", "PulseORT"]),

        // JavaScript's Math.log / exp / cos… bit for bit (V8's fdlibm) for the native track analysis
        .target(name: "PulseJSMath", cxxSettings: [.unsafeFlags(["-ffp-contract=on"])]),

        // ONNX Runtime's C API, loaded at run time (dlopen) for the Beat This! beat tracker
        .target(name: "PulseORT", cSettings: [.headerSearchPath("../../Vendor/onnxruntime/include")]),

        // Real-time audio engine (C++, plain C interface for Swift)
        .target(
            name: "PulseDSP",
            cxxSettings: [
                .headerSearchPath("../../Vendor/signalsmith-stretch/include"),
                .headerSearchPath("../../Vendor/signalsmith-linear/include"),
                .define("SIGNALSMITH_USE_ACCELERATE"),
                .unsafeFlags(["-O3", "-ffp-contract=fast"]),
            ],
            linkerSettings: [.linkedFramework("Accelerate")]
        ),

        // Swift side of the engine: Core Audio output, track / stem loading
        .target(
            name: "PulseAudio",
            dependencies: ["PulseCore", "PulseDSP"],
            linkerSettings: [.linkedFramework("AudioToolbox"), .linkedFramework("CoreAudio")]
        ),

        // The macOS app (SwiftUI + Metal)
        .executableTarget(
            name: "PulseApp",
            dependencies: ["PulseCore", "PulseAudio", "PulseDSP"],
            linkerSettings: [.linkedFramework("Metal"), .linkedFramework("MetalKit")]
        ),

        // Command-line lab: cache checks, decoder calibration, engine benchmarks
        .executableTarget(name: "PulseLab", dependencies: ["PulseCore", "PulseDSP", "PulseAudio"]),

        .testTarget(name: "PulseCoreTests", dependencies: ["PulseCore"]),
        .testTarget(name: "PulseDSPTests", dependencies: ["PulseDSP"]),
    ],
    cxxLanguageStandard: .cxx17
)
