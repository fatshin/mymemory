import AVFoundation
import SwiftData
import SwiftUI

/// 「要約がおかしい」と記録する画面。その時点の要約・文字起こし・指示を残し、あとで Mac で直すための例にする。
struct FeedbackFlagSheet: View {
    let rec: Recording
    @State private var note = ""
    @State private var flagged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("どこがおかしいか (任意)", text: $note, axis: .vertical).lineLimit(2...6)
                } footer: {
                    Text("例: テレビの話が自分の予定になっている、意味が通らない、TODO が違う。この時点の要約と文字起こしも一緒に残します (端末内だけ。書き出したときだけ外へ出ます)。")
                }
                if flagged {
                    Section {
                        Button("記録を取り消す", role: .destructive) {
                            var c = FeedbackStore.loadCase(rec.id) ?? Feedback.Case(recordingID: rec.id, startedAt: rec.startedAt)
                            c.flaggedAt = nil
                            c.note = ""
                            c.summaryAtFlag = nil
                            c.transcriptAtFlag = nil
                            c.summaryPrompt = nil
                            c.summaryExtra = nil
                            FeedbackStore.saveCase(c)
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("要約がおかしい")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("記録") { save() }.bold() }
            }
            .onAppear {
                let c = FeedbackStore.loadCase(rec.id)
                note = c?.note ?? ""
                flagged = c?.flaggedAt != nil
            }
        }
    }

    private func save() {
        var c = FeedbackStore.loadCase(rec.id) ?? Feedback.Case(recordingID: rec.id, startedAt: rec.startedAt)
        c.flaggedAt = Date()
        c.note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        c.summaryAtFlag = rec.summary
        c.transcriptAtFlag = rec.transcript
        c.summaryPrompt = SummaryPrompt.base.isCustomized ? SummaryPrompt.base.current : nil
        c.summaryExtra = SummaryPrompt.custom.isEmpty ? nil : SummaryPrompt.custom
        FeedbackStore.saveCase(c)
        dismiss()
    }
}

/// 文字起こしの区切りごとに、声の種類 (自分・他人・動画・雑音) の印を付ける画面。
/// 印と区間の音量が、声の切り分けのしきい値を決める正解データになる。
struct VoiceLabelView: View {
    let rec: Recording
    @State private var pieces: [Feedback.Piece] = []
    @State private var record: Feedback.Case?
    @State private var player: AudioSnippetPlayer?

    var body: some View {
        List {
            if pieces.isEmpty {
                Section {
                    Text("この録音には区切りの情報がありません。メニューの「再文字起こし」をすると、区切りと音量が記録され、印を付けられるようになります。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(Array(pieces.enumerated()), id: \.offset) { i, p in
                        row(i, p)
                    }
                } footer: {
                    Text("文を押すと種類を選べます。再生ボタンでその区間を聞けます。再文字起こしすると区切りが変わるため、印は消えます。")
                }
            }
        }
        .navigationTitle("声の種類の印")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pieces = FeedbackStore.segments(for: rec.id)
            record = FeedbackStore.loadCase(rec.id)
            if FileManager.default.fileExists(atPath: rec.fileURL.path) { player = AudioSnippetPlayer(url: rec.fileURL) }
        }
        .onDisappear { player?.stop() }
    }

    private func row(_ i: Int, _ p: Feedback.Piece) -> some View {
        let current = record?.voice(at: i)
        return HStack(alignment: .top, spacing: 10) {
            if let player {
                Button { player.play(from: p.start, to: p.end) } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("この区間を再生")
            }
            Menu {
                ForEach(Feedback.Voice.allCases, id: \.self) { v in
                    Button { set(v, at: i) } label: {
                        if current == v { Label(v.label, systemImage: "checkmark") } else { Text(v.label) }
                    }
                }
                if current != nil { Button("印を外す", role: .destructive) { set(nil, at: i) } }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.text).font(.callout).foregroundStyle(.primary).multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        Text(timeLabel(p.start))
                        if let db = p.rmsDB { Text("\(Int(db.rounded())) dB") }
                        if let current { Text(current.label).bold().foregroundStyle(Theme.accentText) }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func set(_ v: Feedback.Voice?, at i: Int) {
        // 開いている間に再文字起こしで区切りが変わっていたら、古い番号で印を付けない
        let latest = FeedbackStore.segments(for: rec.id)
        guard latest == pieces else {
            pieces = latest
            record = FeedbackStore.loadCase(rec.id)
            return
        }
        var c = FeedbackStore.loadCase(rec.id) ?? Feedback.Case(recordingID: rec.id, startedAt: rec.startedAt)
        c.setVoice(v, at: i)
        FeedbackStore.saveCase(c)
        record = c
    }

    private func timeLabel(_ s: Double) -> String {
        let t = Int(s)
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// 録音の一部だけを再生する (印を付けるときに聞き直すため)。
@MainActor
final class AudioSnippetPlayer {
    private let player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    init(url: URL) {
        player = try? AVAudioPlayer(contentsOf: url)
        player?.prepareToPlay()
    }

    func play(from start: Double, to end: Double) {
        guard let player else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        stopTask?.cancel()
        player.currentTime = max(0, start - 0.2)
        player.play()
        let length = max(0.5, end - start + 0.4)
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(length))
            if !Task.isCancelled { self?.player?.pause() }
        }
    }

    func stop() {
        stopTask?.cancel()
        player?.stop()
        // 他のアプリの音を止めたままにしない
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// 改善用データを 1 つの zip にまとめて共有する画面。
struct FeedbackExportView: View {
    @Query(sort: \Recording.startedAt, order: .reverse) private var recordings: [Recording]
    @State private var includeAudio = true
    @State private var exported: URL?
    @State private var working = false
    @State private var error: String?

    private var targets: [Recording] {
        let ids = FeedbackStore.caseIDs
        return recordings.filter { ids.contains($0.id) }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("記録のある録音", value: "\(targets.count)件")
                LabeledContent("振り返りを直した記録", value: FeedbackStore.hasReflectionEdits ? "あり" : "なし")
                Toggle("音声ファイルも入れる", isOn: $includeAudio)
                    .onChange(of: includeAudio) { exported = nil }
            } footer: {
                Text("音声を入れると、Mac で区間ごとの音量を測り直せます。ファイルは大きくなります。要約の指示、決定事項・TODO の一覧を直した記録 (全録音分)、Watch の録音が止まった記録、直近 30 日の全録音の時刻と長さ (中身は含まない) も入ります。会話の内容が含まれるため、自分の Mac など信頼できる場所にだけ送ってください。")
            }
            Section {
                if let exported {
                    ShareLink(item: exported) { Label("共有 (AirDrop など)", systemImage: "square.and.arrow.up") }
                } else {
                    Button(working ? "まとめています…" : "書き出しファイルを作る") { Task { await build() } }
                        .disabled(working)  // 記録が無くても、録音できていない時間帯と無音の一覧は書き出せる
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("改善用データ")
        .navigationBarTitleDisplayMode(.inline)
        // 会話の内容と音声を含むため、画面を離れたら一時ファイルを消す
        .onDisappear {
            if let exported { try? FileManager.default.removeItem(at: exported) }
            exported = nil
        }
    }

    private func build() async {
        working = true; error = nil
        defer { working = false }
        let items = targets.map {
            FeedbackStore.ExportItem(id: $0.id, startedAt: $0.startedAt, duration: $0.duration,
                                     transcript: $0.transcript, rawTranscript: $0.rawTranscript,
                                     summary: $0.summary, audio: $0.fileURL)
        }
        var extra = Self.contextFiles()
        // 無音・認識できなかった録音の一覧 (音量の分布で、無音の判定の下限と着け方の問題を見分ける)。中身は含めない
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        let silent: [[String: Any]] = recordings.filter {
            let m = $0.errorMessage ?? ""
            return $0.startedAt > cutoff && (m.hasPrefix("無音と判定") || m.hasPrefix("音声を言葉として認識できません"))
        }.map {
            ["id": $0.id.uuidString, "startedAt": ISO8601DateFormatter().string(from: $0.startedAt),
             "duration": $0.duration, "message": $0.errorMessage ?? ""]
        }
        extra["silent-recordings.json"] = try? JSONSerialization.data(withJSONObject: silent, options: [.prettyPrinted])
        // 届いた録音の区間 (録音できていない時間帯を Mac でも求められるように)。中身は含めない
        let spans: [[String: Any]] = recordings.filter { $0.startedAt > cutoff }.map {
            ["startedAt": ISO8601DateFormatter().string(from: $0.startedAt), "duration": $0.duration]
        }
        extra["recording-spans.json"] = try? JSONSerialization.data(withJSONObject: spans, options: [.prettyPrinted])
        let audio = includeAudio
        do {
            exported = try await Task.detached(priority: .userInitiated) {
                try FeedbackStore.export(items, includeAudio: audio, extra: extra)
            }.value
        } catch {
            self.error = "書き出せませんでした: \(error.localizedDescription)"
        }
    }

    /// 書き出し時点の指示・台帳・アプリの版。Mac で同じ条件を再現するために入れる。
    private static func contextFiles() -> [String: Data] {
        let info = Bundle.main.infoDictionary ?? [:]
        let manifest: [String: Any] = [
            "app_version": info["CFBundleShortVersionString"] as? String ?? "",
            "build": info["CFBundleVersion"] as? String ?? "",
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "transcription_engine": TranscriptionEngine.current.rawValue,
            "whisper_model": Pipeline.modelName,
            "summary_prompt": SummaryPrompt.base.current,
            "summary_prompt_customized": SummaryPrompt.base.isCustomized,
            "summary_extra": SummaryPrompt.custom,
            "reflection_prompt": SummaryPrompt.reflectionBase.current,
            "near_voice_margin_db": Feedback.nearMarginDB,
            "near_voice_floor_db": Feedback.nearFloorDB,
            "min_spread_db": Feedback.minSpreadDB,
        ]
        var out: [String: Data] = [:]
        out["manifest.json"] = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        out["todo-ledger.json"] = try? JSONEncoder().encode(TodoLedgerStore.shared.ledger)
        out["recorder-events.json"] = RecorderEventStore.shared.exportData
        return out
    }
}
