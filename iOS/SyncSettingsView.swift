import SwiftUI
import UniformTypeIdentifiers

/// 設定の「PC との連携」。既定はオフで、利用者がフォルダを選んだときだけ書き出す。
struct SyncSettingsSection: View {
    @ObservedObject private var sync = SyncTrigger.shared
    @State private var picking = false
    @State private var takeover: ExportSync.Candidate?
    @State private var confirmingStop = false
    @State private var message: String?
    @State private var working = false

    var body: some View {
        Section {
            if sync.enabled {
                LabeledContent("同期先", value: sync.status.folderName ?? "-")
                LabeledContent("最終同期") {
                    if let last = sync.status.lastSync {
                        Text(last, format: .dateTime.month().day().hour().minute())
                    } else {
                        Text("まだありません")
                    }
                }
                LabeledContent("同期済みの録音", value: "\(sync.status.recordings)件")
                if sync.status.skipped > 0 {
                    Text("同じ名前のほかのファイルがあるか、読めないため、\(sync.status.skipped)件は書き出していません")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if sync.status.failed > 0 {
                    Text("\(sync.status.failed)件の書き込みに失敗しました").font(.footnote).foregroundStyle(.orange)
                }
                if let note = sync.status.message {
                    Label(note, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                }
                Button(sync.syncing ? "処理中…" : sync.status.erasing == true ? "消去をやり直す" : "今すぐ同期") {
                    Task { await sync.syncNow() }
                }
                    .disabled(sync.syncing)
            }
            Button(sync.enabled ? "同期先フォルダを選び直す" : "同期先フォルダを選ぶ") { picking = true }
                .disabled(working)
                .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                    if case .success(let url) = result { choose(url) }
                }
                .alert("以前の書き出しを引き継ぎますか", isPresented: Binding(get: { takeover != nil }, set: { if !$0 { takeover = nil } }),
                       presenting: takeover) { candidate in
                    Button("引き継ぐ") { activate(candidate, takeover: true) }
                    Button("キャンセル", role: .cancel) {}
                } message: { _ in
                    Text("このフォルダは、別の端末か以前のインストールが書き出し先にしていました。元の端末がもう書き出していない場合だけ引き継いでください。過去の録音のファイルは残りますが、索引、日ごとのまとめ、TODO はこの端末の内容で書き直します。")
                }
                .onAppear { sync.reload() }
            if sync.enabled {
                Button("同期をやめる", role: .destructive) { confirmingStop = true }
                    .disabled(working)
                    .confirmationDialog("同期をやめます", isPresented: $confirmingStop, titleVisibility: .visible) {
                        Button("書き出したファイルは残す") { stop(erase: false) }
                        Button("書き出したファイルを消去する", role: .destructive) { stop(erase: true) }
                    }
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("PC との連携 (任意・既定はオフ)")
        } footer: {
            Text("選んだフォルダに、文字起こし、要約、決定事項・TODO を書き出します (一方向。音声と API キーは含みません)。iCloud Drive を選ぶと、Apple のサーバーと同じアカウントの端末にも置かれます。共有フォルダを選ぶと、共有した相手にも見えます。アプリを削除してもファイルは残ります。おすすめは iCloud Drive に「MyMemory」フォルダを作って選ぶ方法です。Mac では ~/Library/Mobile Documents/com~apple~CloudDocs/MyMemory/ で読めます。")
        }
    }

    private func choose(_ url: URL) {
        working = true
        message = nil
        Task {
            defer { working = false }
            guard let candidate = await ExportSync.shared.inspect(url) else {
                message = "フォルダを開けません。別のフォルダを選んでください"
                return
            }
            if case .otherWriter = candidate.state {
                takeover = candidate
            } else {
                await apply(candidate, takeover: false)
            }
        }
    }

    private func activate(_ candidate: ExportSync.Candidate, takeover: Bool) {
        working = true
        Task {
            await apply(candidate, takeover: takeover)
            working = false
        }
    }

    private func apply(_ candidate: ExportSync.Candidate, takeover: Bool) async {
        message = await ExportSync.shared.activate(candidate, takeover: takeover)
        sync.reload()
        Task { await sync.syncNow() }  // 最初の書き出しは長いので、画面の操作は待たせない
    }

    private func stop(erase: Bool) {
        working = true
        Task {
            let note = await ExportSync.shared.stop(erase: erase)
            sync.reload()
            message = sync.enabled ? nil : note  // 消去待ちの間は状態の欄に同じ文が出る
            working = false
        }
    }
}
