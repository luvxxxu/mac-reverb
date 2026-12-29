// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Ullim",
    platforms: [.macOS("14.2")],
    targets: [
        // 실시간 오디오 스레드에서 도는 리버브 DSP (C)
        .target(
            name: "ReverbDSP",
            cSettings: [.unsafeFlags(["-O3", "-ffast-math"])]
        ),
        // 메뉴바 앱
        .executableTarget(
            name: "Ullim",
            dependencies: ["ReverbDSP"],
            swiftSettings: [.unsafeFlags(["-swift-version", "5"])]
        ),
        // 오프라인 DSP 검증 도구
        .executableTarget(
            name: "ReverbCheck",
            dependencies: ["ReverbDSP"],
            swiftSettings: [.unsafeFlags(["-swift-version", "5"])]
        ),
    ]
)
