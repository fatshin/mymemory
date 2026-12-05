// swift-tools-version:5.9
// 同梱する Whisper のモデルを Mac で読み込み、アプリと同じ設定で文字起こしする確認用の道具。
// 使い方: cd scripts/whisper-probe && swift run -c release WhisperProbe ../../Models/WhisperKit <音声 (16bit WAV など)>...
import PackageDescription
let package = Package(
    name: "WhisperProbe",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/argmaxinc/WhisperKit", exact: "0.18.0")],
    targets: [.executableTarget(name: "WhisperProbe", dependencies: ["WhisperKit"])]
)
