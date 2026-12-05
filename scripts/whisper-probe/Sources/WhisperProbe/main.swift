import Foundation
import WhisperKit

// アプリ (iOS/Pipeline.swift の Transcriber) と同じ読み込み方・同じ設定で文字起こしする。
// 通信を遮断して確かめるときは: sandbox-exec -f nonet.sb .build/release/WhisperProbe ...
guard CommandLine.arguments.count >= 3 else {
    print("使い方: WhisperProbe <Models/WhisperKit> <音声ファイル>...")
    exit(2)
}
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let kit = try await WhisperKit(WhisperKitConfig(
    modelFolder: root.appending(path: "openai_whisper-large-v3-v20240930_626MB").path,
    tokenizerFolder: root.appending(path: "huggingface"),
    computeOptions: ModelComputeOptions(melCompute: .cpuOnly), load: false, download: false))
try await kit.loadModels()
var empty = 0
for path in CommandLine.arguments.dropFirst(2) {
    let results = try await kit.transcribe(audioPath: path,
                                           decodeOptions: DecodingOptions(language: "ja", skipSpecialTokens: true))
    let text = results.map(\.text).joined()
    if text.isEmpty { empty += 1 }
    print("\((path as NSString).lastPathComponent)\t\(text)")
}
// 声の入った音声で空が返ったら失敗にする (設定の変更で認識できなくなったことに気づくため)。無音のファイルは渡さない
exit(empty == 0 ? 0 : 1)
