// swift-tools-version: 6.0
import PackageDescription

// Paperboat as a device on the user's own tailnet: an embedded Tailscale node
// that runs inside the app (no VPN profile, no network extension). In the
// iPhone and iPad app, with local ports that lead through it to a Mac; in
// Paperboat Host on a Mac, with ports on the tailnet that lead to the host's own.
// The Mac app compiles these sources as targets of its own package (see
// ../../Package.swift) and does not use this manifest.
//
// The node itself is TailscaleKit from github.com/tailscale/libtailscale, a
// binary this repository does not carry: run Scripts/build-frameworks.sh once
// before building. What is compiled in, and under which licenses:
// THIRD-PARTY.md.
let package = Package(
    name: "PaperboatTailnet",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "PaperboatTailnet", targets: ["PaperboatTailnet"]),
    ],
    targets: [
        .binaryTarget(name: "TailscaleKit", path: "build/TailscaleKit.xcframework"),
        .target(name: "PaperboatTailnet", dependencies: ["TailscaleKit"]),
        // On a Mac, against the local control server of Tests/servers/tailnet
        // (run.sh start), with TS_DISABLE_PORTMAPPER=1 swift test; skipped otherwise.
        .testTarget(name: "PaperboatTailnetTests", dependencies: ["PaperboatTailnet"]),
    ],
    swiftLanguageModes: [.v6]
)
