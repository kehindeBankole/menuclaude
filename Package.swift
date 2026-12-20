// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MenuClaude",
    // macOS 26 is required by the listening feature: SpeechAnalyzer /
    // SpeechTranscriber (Transcriber.swift) ship in 26, and Core Audio process
    // taps need 14.2. The panel itself would run on 14, so if you ever want to
    // support older systems, gate AudioCapture / Transcriber / RecordingController
    // behind @available(macOS 26, *) rather than lowering this blindly.
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "MenuClaude",
            path: "Sources/MenuClaude",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
