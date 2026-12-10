import Foundation
import AVFoundation
import CoreML
import SwiftData
import UIKit
import WatchConnectivity
import Speech
import WhisperKit

/// 受信 -> 保存 -> 文字起こし(オンデバイス) の直列パイプライン。
@MainActor
final class Pipeline: NSObject, ObservableObject {
    @Published var modelStatus = "未ロード"
    @Published var busy = false
    /// 処理待ちの録音数 (処理中の 1 件は含まない)。
    @Published private(set) var pendingCount = 0
    /// 充電待ち (非充電・残量不足) で止まっている。「今すぐ文字起こし」を出す条件。
    @Published private(set) var waitingForPower = false
    /// 背景継続を始められなかったときの理由 (前面実行に切り替えたことを伝える)。
    @Published private(set) var continuedNote: String?
    /// 継続タスクの起動ハンドラを登録できたか (App.init が設定する)。
    var continuedRegistered = false

    private let context: ModelContext
    private let transcriber = Transcriber()
    /// 準備ができた文字起こしの仕組み (読み込み中の表示を出すかの判断に使う)。Whisper は読み込んだら解放しない。
    private var readyEngines: Set<TranscriptionEngine> = []
    private var modelLoaded: Bool { readyEngines.contains(Self.effectiveEngine) }
    /// 実際に使う仕組み。iOS 標準を選んでいても、端末が日本語に対応していなければ Whisper。
    nonisolated static var effectiveEngine: TranscriptionEngine {
        TranscriptionEngine.current == .apple && !AppleSpeech.unavailableOnDevice ? .apple : .whisper
    }
    /// 文字起こしに通信が要るか。Whisper は同梱のため要らない。iOS 標準は認識データを一度も入れていないときだけ要る。
    private var transcriptionNeedsNetwork: Bool {
        TranscriptionEngine.current == .apple && !AppleSpeech.installedOnce && !AppleSpeech.unavailableOnDevice
    }
    /// 前面に来たときの先読み (1 本だけ)。
    private var preloadTask: Task<Void, Never>?
    /// モデルの読み込み失敗の連続回数。上限で自動再試行を止め、通知のたびに読み込み直すのを防ぐ。
    private var modelLoadFailures = 0
    private static let maxModelLoadFailures = 3
    private var queue: [UUID] = [] { didSet { pendingCount = queue.count } }
    /// 利用者が「今すぐ」と押した時点の録音だけ、電力条件を緩める。drain が終わる、または継続タスクが失効したら必ず空にする。
    private var userRun = UserRunScope()
    /// 継続タスクの起動ハンドラが呼ばれたか (申請が黙って失敗していないかの確認に使う)。
    private var continuedStarted = false
    /// 継続タスクへ進捗 (音声の秒数) を報告する先。継続タスクが動いている間だけ持つ。
    private var progressSink: Progress?
    /// 自動で継続タスクを申請した時刻。起動ハンドラ待ちの間に二重申請しない (起動しないまま残らないよう期限を付ける)。
    private var continuedRequestedAt: Date?
    private var continuedRequested: Bool {
        continuedRequestedAt.map { Date().timeIntervalSince($0) < 30 } ?? false
    }
    /// 充電中に OS が起動した処理タスク (失効したら外す)。
    private var activeProcessing: TaskHandle?
    /// 自動要約の失敗回数 (録音ごと、アプリ起動中だけ保持) と、最後に自動要約を始めた時刻。
    private var autoSummaryFailures: [UUID: Int] = [:]
    private var lastAutoSummaryRun: Date?
    /// 見直し (端末内モデル) が混雑で止まった録音の要約。外部 API へ送り直さないよう、見直せるまで持っておく (アプリを終えたら消える)。
    private var awaitingReview: [UUID: (transcript: String, draft: Summarizer.Result)] = [:]
    private var runFinishedSeconds: Double = 0
    private var currentFileSeconds: Double = 0
    /// 実行中の drain。前面・通知・バックグラウンドのどこから呼んでも 1 本だけ動く。
    private var drainTask: Task<Void, Never>?
    /// 自動要約は文字起こしとは別に動かす (外部 API の待ちで文字起こしと「今すぐ文字起こし」を止めない)。
    private var summaryTask: Task<Void, Never>?
    private var summaryToken = UUID()
    /// アプリを開いて前面にあるあいだは、見ている利用者の操作とみなし、非充電でも文字起こしと要約を進める
    /// (残量 20% 以上・低電力モードでないとき)。背景に回ったら通常の電力判定 (充電中だけ) に戻る。
    private(set) var foregroundActive = false

    /// 前面に来たら、保留の文字起こしと要約の無い録音の処理を始める。
    func setForeground(_ active: Bool) {
        foregroundActive = active
        if active {
            RecorderEventStore.requestAuthorization()
            preloadModel()
        }
        guard active else {
            if queue.isEmpty { scheduleIfSummariesPending() }
            return
        }
        // 前回の電池不足などの注意は、開き直したら判定し直す
        if !userRun.isActive { continuedNote = nil }
        if !queue.isEmpty, canTranscribeNow(userInitiated: foregroundRun) {
            startDrain()
            continueInBackgroundIfCheap()
        } else if drainTask == nil {
            startSummaryBacklog()
        }
    }

    private var foregroundRun: Bool { foregroundActive && !ProcessInfo.processInfo.isLowPowerModeEnabled }

    /// アプリを開いたときに保留があれば、画面を閉じても文字起こしを続ける継続タスクを申請する。
    /// 省電力のため、充電中か、電池残量 50% 以上かつ低電力モードでないときだけ (「今すぐ」と違い 20% までは使わない)。
    /// 背景では通常の電力判定で 1 件ごとに確かめ、条件を外れたら止まる。
    /// アプリを開いている間に届いた録音も対象にするため、1 件ごとの文字起こしの前にも呼ぶ (申請は前面でしか通らない)。
    private func continueInBackgroundIfCheap() {
        guard continuedRegistered, !transcriptionNeedsNetwork, progressSink == nil, !continuedRequested, !userRun.isActive,
              !queue.isEmpty, UIApplication.shared.applicationState == .active else { return }
        guard canTranscribeNow(userInitiated: false) else {
            continuedNote = "電池残量が\(Int(PowerPolicy.minimumLevelOnBattery * 100))%未満のため、画面を閉じると文字起こしは止まります (充電すると再開)"
            return
        }
        if let reason = BackgroundTranscribe.submitContinued(pending: queue.count) {
            continuedNote = "背景で続けられないため、画面を閉じると文字起こしは止まります (\(reason))"
        } else {
            continuedRequestedAt = Date()
            continuedNote = nil
        }
    }

    /// 背景で文字起こしを進めてよい実行の枠 (継続タスク・充電中の処理タスク) があるか。
    /// 枠が無いまま背景で始めると数秒で凍結され、途中で止まったように見え、強制終了されると中断回数だけが増える。
    private var backgroundRunAllowed: Bool {
        UIApplication.shared.applicationState != .background || progressSink != nil || activeProcessing != nil
    }

    /// アプリに同梱した Whisper のモデル (large-v3 turbo、量子化済み)。アプリの更新でだけ入れ替える。
    /// 版は scripts/fetch-whisper-model.sh で固定し、ビルド前の確認で同梱されていることを確かめる。
    nonisolated static let modelName = "openai_whisper-large-v3-v20240930_626MB"
    nonisolated static var bundledModelRoot: URL? {
        Bundle.main.url(forResource: "Models", withExtension: nil)?.appending(path: "WhisperKit")
    }

    /// 以前の版が Documents に取得したモデル (約630MB) とトークナイザ。同梱のモデルを読み込めたら消す。
    nonisolated static func removeDownloadedModels() {
        let old = URL.documentsDirectory.appending(path: "huggingface")
        if FileManager.default.fileExists(atPath: old.path) { try? FileManager.default.removeItem(at: old) }
        UserDefaults.standard.removeObject(forKey: "modelFolderRelative")
    }

    /// 読み込み中・読み込めなかったときの表示 (読み込めたら「準備完了」に戻す対象)。
    private static let modelLoadingTexts: Set<String> = [
        "未ロード", "文字起こしモデルを読み込み中…", "文字起こしモデルを読み込めません (録音が届くと再試行)",
        "モデルの読み込み待ち", "モデルを読み込めません (再文字起こしで再試行)",
    ]

    /// 文字起こしの仕組みの準備ができた。Whisper を初めて読み込めたら古い取得先を消す。
    private func didLoadModel(_ engine: TranscriptionEngine) {
        guard !readyEngines.contains(engine) else { return }
        readyEngines.insert(engine)
        modelLoadFailures = 0
        if engine == .whisper { Task.detached(priority: .utility) { Pipeline.removeDownloadedModels() } }
    }

    /// 設定で文字起こしの仕組みを切り替えたとき。Whisper にしたら先読みし、iOS 標準にしたら Whisper を解放する
    /// (使わないモデルで約600MBのメモリを持ち続けないため)。
    func engineChanged() {
        modelLoadFailures = 0
        let whisper = Self.effectiveEngine == .whisper
        transcriber.setWhisperWanted(whisper)
        if whisper {
            preloadModel()
        } else {
            // 先読み中なら、読み終えたところで手放される (途中で止めると、選び直したときに 2 本目を読み込むため)
            readyEngines.remove(.whisper)
            if Self.modelLoadingTexts.contains(modelStatus) { modelStatus = "準備完了" }
        }
    }

    /// Whisper のモデルを先に読み込んでおく (読み込んだら解放しない)。前面に来たときだけ呼ぶ
    /// (Watch からの受信で背景のまま起こされるたびに読み込むと電力を使うため。背景では文字起こしの直前に読み込む)。
    /// iOS 標準の音声認識を選んでいるときは読み込まない。
    func preloadModel() {
        guard Self.effectiveEngine == .whisper, !modelLoaded, preloadTask == nil,
              modelLoadFailures < Self.maxModelLoadFailures else { return }
        if Self.modelLoadingTexts.contains(modelStatus) { modelStatus = "文字起こしモデルを読み込み中…" }
        let transcriber = transcriber
        preloadTask = Task { [weak self] in
            let ok = (try? await transcriber.loadModel()) != nil
            if ok { transcriber.releaseWhisper() }  // 選び続けていれば保持され、iOS 標準に切り替えていればここで手放される
            guard let self else { return }
            self.preloadTask = nil
            // 読み込み中に iOS 標準へ切り替えたら、準備済みにしない
            guard Self.effectiveEngine == .whisper else { return }
            if ok {
                self.didLoadModel(.whisper)
            } else {
                // 前面に来るたびに数分の読み込みを繰り返さない (新しい録音が届くと数え直す)
                self.modelLoadFailures += 1
            }
            if Self.modelLoadingTexts.contains(self.modelStatus) {
                self.modelStatus = ok ? "準備完了" : "文字起こしモデルを読み込めません (録音が届くと再試行)"
            }
        }
    }

    init(context: ModelContext) {
        self.context = context
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        requeueUnrecognizedOnce()
        enqueueUnfinished()
        observePowerState()
        pruneOldAudio()
    }

    /// 設定で選んだ日数より古い、文字起こし済みの録音の音声ファイルだけを消す (既定は消さない)。
    func pruneOldAudio(now: Date = Date()) {
        let days = RetentionPolicy.days
        guard days > 0 else { return }
        let desc = FetchDescriptor<Recording>(predicate: #Predicate { $0.statusRaw == "done" })
        let recs = (try? context.fetch(desc)) ?? []
        let items = recs.map { RetentionPolicy.Item(id: $0.id, startedAt: $0.startedAt, transcribed: !($0.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        let ids = Set(RetentionPolicy.audioToDelete(items, now: now, days: days))
        for rec in recs where ids.contains(rec.id) {
            try? FileManager.default.removeItem(at: rec.fileURL)
        }
    }

    // MARK: Power policy (省電力)

    /// 文字起こしは電力を最も使う処理。判定は PowerPolicy (単体テスト対象) に委ねる。
    private func currentCharge() -> PowerPolicy.Charge {
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = true
        switch device.batteryState {
        case .charging, .full: return .charging
        case .unplugged: return .unplugged
        default: return .unknown
        }
    }

    private var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    private func canTranscribeNow(userInitiated: Bool) -> Bool {
        let device = UIDevice.current
        let charge = currentCharge()
        return PowerPolicy.shouldTranscribe(
            charge: charge,
            level: device.batteryLevel,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            isSimulator: isSimulator,
            userInitiated: userInitiated)
    }

    /// 充電開始・電池残量・低電力モードの変化で、保留中の文字起こしを再開する。
    private func observePowerState() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let names: [Notification.Name] = [
            UIDevice.batteryStateDidChangeNotification,
            UIDevice.batteryLevelDidChangeNotification,
            .NSProcessInfoPowerStateDidChange,
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.startDrain() }
            }
        }
    }

    /// 小さい声の扱いを変える前に「言葉として認識できなかった」「無音と判定した」録音を、一度だけ文字起こし待ちに戻す
    /// (声を持ち上げてから Whisper へ渡し、無音の判定は周りの雑音との差でも行うようにしたため)。
    /// 新しい判定でも無音なら、Whisper を呼ばずにすぐ終わる。
    private func requeueUnrecognizedOnce() {
        let key = "requeuedQuietAfterRelativeGateV2"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        // 前の版 (V1) で戻した「認識できなかった」録音は、無音の判定の変更では結果が変わらないため戻さない
        let retriedUnrecognized = UserDefaults.standard.bool(forKey: "requeuedUnrecognizedAfterGainV1")
        let desc = FetchDescriptor<Recording>(predicate: #Predicate { $0.statusRaw == "done" && $0.summary == nil })
        guard let recs = try? context.fetch(desc) else { return }  // 読めなければ次の起動でやり直す
        for rec in recs {
            let msg = rec.errorMessage ?? ""
            guard (rec.transcript ?? "").isEmpty,
                  msg.hasPrefix("無音と判定したため") || (!retriedUnrecognized && msg.hasPrefix("音声を言葉として認識できませんでした")),
                  FileManager.default.fileExists(atPath: rec.fileURL.path) else { continue }
            rec.statusRaw = "pending"; rec.errorMessage = nil; rec.attempts = 0
        }
        guard (try? context.save()) != nil else { return }
        UserDefaults.standard.set(true, forKey: key)
    }

    /// 再起動後も、未完了(pending/transcribing)の録音をキューへ戻す。
    /// 試行回数が上限に達した録音は failed にして、起動のたびに落ちるループを断つ。
    private func enqueueUnfinished() {
        let desc = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.statusRaw == "pending" || $0.statusRaw == "transcribing" },
            sortBy: [SortDescriptor(\.startedAt)])
        for rec in (try? context.fetch(desc)) ?? [] {
            switch RetryPolicy.onRelaunch(attempts: rec.attempts) {
            case .fail:
                rec.statusRaw = "failed"
                rec.errorMessage = "処理が\(RetryPolicy.maxAttempts)回中断したため停止 (再文字起こしで再試行できます)"
            case .requeue:
                rec.statusRaw = "pending"
                enqueue(rec.id)
            }
        }
        try? context.save()
        // 保留が無くても、要約の無い文字起こしがあれば自動要約のために処理を始める
        if !queue.isEmpty || hasUnsummarized() { startDrain() }
    }

    private func hasUnsummarized() -> Bool {
        var d = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.statusRaw == "done" && $0.summary == nil && $0.transcript != nil && $0.transcript != "" })
        d.fetchLimit = 1
        return ((try? context.fetchCount(d)) ?? 0) > 0
    }

    private func enqueue(_ id: UUID) {
        if !queue.contains(id) { queue.append(id) }
    }

    // MARK: Receive

    fileprivate func ingest(tempURL: URL, startedAtEpoch: TimeInterval, duration: TimeInterval, battery: Double) {
        let startedAt = Date(timeIntervalSince1970: startedAtEpoch)
        let name = "\(Int(startedAt.timeIntervalSince1970)).m4a"

        // 同じチャンクの二重配信は破棄する (Recording の重複とファイル上書きを防ぐ)
        let dup = FetchDescriptor<Recording>(predicate: #Predicate { $0.fileName == name })
        if let existing = try? context.fetch(dup), !existing.isEmpty {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }

        let dest = AudioStore.directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        do { try FileManager.default.moveItem(at: tempURL, to: dest) } catch { return }
        let rec = Recording(startedAt: startedAt, duration: duration, batteryLevel: battery, fileName: name)
        context.insert(rec)
        try? context.save()
        RecorderEventStore.shared.chunkArrived(endingAt: startedAt.addingTimeInterval(max(0, duration)))
        enqueue(rec.id)
        modelLoadFailures = 0
        SyncTrigger.shared.request()
        startDrain()
    }

    // MARK: Transcribe

    nonisolated static func audioDuration(_ url: URL) -> TimeInterval {
        guard let f = try? AVAudioFile(forReading: url), f.fileFormat.sampleRate > 0 else { return 0 }
        return Double(f.length) / f.fileFormat.sampleRate
    }

    func retry(_ rec: Recording) {
        rec.statusRaw = "pending"; rec.errorMessage = nil; rec.attempts = 0
        modelLoadFailures = 0
        try? context.save()
        SyncTrigger.shared.request()
        enqueue(rec.id)
        startDrain()
    }

    /// 実行中の drain があればそれを返し、無ければ開始する。
    @discardableResult
    private func startDrain() -> Task<Void, Never> {
        if let running = drainTask { return running }
        // 文字起こしを優先する。文字起こす録音があるときだけ、走っている自動要約を止めて後で始め直す
        // (要約だけの drain で止めると、外部 API の結果を捨てて送り直すことになる)
        // 電池が足りず文字起こしできないときは止めない (前面への出入りや電池の通知のたびに要約を捨てない)
        if !queue.isEmpty, canTranscribeNow(userInitiated: userRun.isActive || foregroundRun) { stopSummaryBacklog() }
        let task = Task { @MainActor [self] in
            await runDrain()
            drainTask = nil
            if !Task.isCancelled { startSummaryBacklog() }
            // 次の通常の drain には明示操作の緩和を引き継がない (非充電のまま走り続けるのを防ぐ)
            userRun.clear()
            if queue.isEmpty { continuedNote = nil }
        }
        drainTask = task
        return task
    }

    /// 利用者の「今すぐ文字起こし」。画面を閉じても続くよう継続タスクを申請し、前面でもすぐ処理を始める。
    /// 申請できない (シミュレータ・即時実行不可・識別子未登録) ときは、理由を残して前面実行にとどめる。
    func startNow() {
        guard waitingForPower, !userRun.isActive, !queue.isEmpty else { return }
        // 残量が下限未満なら、申請もせず理由を示す (申請だけ通って即停止し、Live Activity が失敗表示になるのを避ける)
        guard canTranscribeNow(userInitiated: true) else {
            modelStatus = "電池残量が\(Int(PowerPolicy.minimumLevelUserInitiated * 100))%未満のため開始できません (\(queue.count)件保留)"
            return
        }
        userRun.begin(queue)
        runFinishedSeconds = 0
        continuedNote = nil
        continuedStarted = false
        if !continuedRegistered {
            continuedNote = "背景で続ける設定が無効なため、画面を開いたまま処理します"
        } else if transcriptionNeedsNetwork {
            // 認識データの取得中は進捗を報告できず、OS に停止とみなされて失効するため申請しない
            continuedNote = "初回は iOS 標準の音声認識データを取得するため、画面を開いたまま処理します"
        } else if let reason = BackgroundTranscribe.submitContinued(pending: queue.count) {
            continuedNote = "背景実行を開始できないため、画面を開いたまま処理します (\(reason))"
        } else {
            // 同期の申請は即時実行不可を返さない場合がある。起動ハンドラが来なければ、画面を閉じると止まると伝える
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.userRun.isActive, !self.continuedStarted, self.continuedNote == nil else { return }
                self.continuedNote = "背景実行が始まっていない可能性があります。完了まで画面を開いたままにしてください"
            }
        }
        startDrain()
    }

    /// 継続タスクの実行。新しい drain は作らず、前面で始めた共有 drain に乗る。
    /// 失効 (利用者が Live Activity で中止した場合を含む) では drain を取り消し、明示操作の緩和を落とし、
    /// 通常の背景処理を再申請する。
    func runContinued(_ handle: TaskHandle) {
        continuedStarted = true
        progressSink = handle.progress
        if !userRun.isActive { continuedNote = nil }  // 自動申請の注意は、背景で動き出したら要らない
        handle.progress?.totalUnitCount = max(1, Int64(runFinishedSeconds + pendingSeconds()))
        reportProgress()
        let task = startDrain()
        handle.setExpirationHandler { [weak self] in
            task.cancel()
            handle.markExpired()
            Task { @MainActor in
                self?.userRun.clear()
                BackgroundTranscribe.schedule(needsNetwork: self?.transcriptionNeedsNetwork ?? false)
            }
            // 推論が取り消しにすぐ応じない場合に備え、猶予後に必ず完了を通知する
            Task {
                try? await Task.sleep(for: .seconds(2))
                handle.complete(success: false)
            }
        }
        Task { @MainActor in
            await task.value
            // 文字起こしが済んだら、同じ継続タスクの中で要約も進める (画面を閉じていても続く)。
            // 進捗は 1 件ごとに送る (送らないと OS に止まったとみなされる)
            var summarized = true
            if !task.isCancelled, queue.isEmpty, progressSink === handle.progress, let sink = handle.progress {
                let base = sink.completedUnitCount
                summarized = await summarizeInTask(cancelledBy: handle) { done, total in
                    if done == 0 { handle.updateTitle("要約", subtitle: "\(total)件の録音を要約しています") }
                    sink.totalUnitCount = max(sink.totalUnitCount, base + Int64(total) * Self.summaryProgressUnits, 1)
                    sink.completedUnitCount = base + Int64(done) * Self.summaryProgressUnits
                }
            }
            // 後続の継続タスクが設定した進捗先を消さない
            if progressSink === handle.progress {
                progressSink = nil
                continuedRequestedAt = nil
            }
            let finished = !task.isCancelled && queue.isEmpty && summarized
            SyncTrigger.shared.request()  // 進捗を送れないため待たない
            handle.complete(success: finished)
            // 要約が途中で止まった・背景で要約できない分 (端末内モデルで非充電) は、前面か充電中に回す
            startSummaryBacklog()
            scheduleIfSummariesPending()
            // 中止・失効で止まった場合も、保留があれば通常の電力判定をやり直し、状態表示とボタンを更新する
            if !queue.isEmpty { startDrain() }
        }
    }

    /// 処理待ち (処理中を含む) の録音の合計秒数。継続タスクの進捗の分母。
    private func pendingSeconds() -> Double {
        let desc = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.statusRaw == "pending" || $0.statusRaw == "transcribing" })
        return ((try? context.fetch(desc)) ?? []).reduce(0) { $0 + max(0, $1.duration) }
    }

    private func reportProgress(windowIndex: Int = 0) {
        guard let sink = progressSink else { return }
        let done = ContinuedProgress.completedUnits(
            finishedSeconds: runFinishedSeconds, windowIndex: windowIndex, fileSeconds: currentFileSeconds)
        sink.totalUnitCount = max(sink.totalUnitCount, done, 1)
        sink.completedUnitCount = done
    }

    /// OS が外部電源接続中に起動するバックグラウンド実行。
    /// 前面で既に動いている drain があれば、それの終了を待つ (即完了して OS にサスペンドされるのを防ぐ)。
    /// 時間切れでは drain を取り消し、中断した録音を pending に戻す後始末を待ってから完了を通知する。
    func runBackground(_ handle: TaskHandle) {
        activeProcessing = handle
        let task = startDrain()
        handle.setExpirationHandler { [weak self] in
            // 継続タスクが実際に同じ drain を進めている間だけ、処理タスクの失効で取り消さない
            // (「今すぐ」を押しても継続タスクが始まっていなければ、失効時に取り消して pending に戻す)
            handle.markExpired()
            Task { @MainActor in
                if self?.activeProcessing === handle { self?.activeProcessing = nil }
                if self?.progressSink == nil { task.cancel() }
                BackgroundTranscribe.schedule(needsNetwork: self?.transcriptionNeedsNetwork ?? false)
            }
            // 推論がキャンセルにすぐ応じない場合に備え、猶予後に必ず完了を通知する
            Task {
                try? await Task.sleep(for: .seconds(2))
                handle.complete(success: false)
            }
        }
        Task { @MainActor in
            await task.value
            // 充電中の処理タスクでは、文字起こしの後に要約もまとめて行う (端末内モデルも使える)
            var summarized = true
            if !task.isCancelled, queue.isEmpty, activeProcessing === handle {
                summarized = await summarizeInTask(cancelledBy: handle)
            }
            if activeProcessing === handle { activeProcessing = nil }
            if !handle.isExpired { await SyncTrigger.shared.syncNow(expiring: handle) }
            handle.complete(success: !task.isCancelled && summarized)
            if !summarized { scheduleIfSummariesPending() }
        }
    }

    private func runDrain() async {
        busy = true
        waitingForPower = false
        defer { busy = false }
        // 実行中にアプリが停止しても夜間の充電時に OS が再開できるよう、保留があるあいだ常に申請しておく
        if !queue.isEmpty { BackgroundTranscribe.schedule(needsNetwork: transcriptionNeedsNetwork) }
        while !queue.isEmpty, !Task.isCancelled {
            if modelLoadFailures >= Self.maxModelLoadFailures { return }
            let forced = userRun.covers(queue.first) || foregroundRun
            guard canTranscribeNow(userInitiated: forced) else {
                waitingForPower = true
                modelStatus = forced
                    ? "電池残量が\(Int(PowerPolicy.minimumLevelUserInitiated * 100))%未満のため停止 (\(queue.count)件保留)"
                    : "充電待ち (\(queue.count)件保留)"
                BackgroundTranscribe.schedule(needsNetwork: transcriptionNeedsNetwork)
                // 文字起こしは充電待ちでも、済んだ分の要約は外部 API なら進められる (drain の後に別のタスクで行う)
                return
            }
            // Watch からの受信などで背景のまま起こされたときは始めない (凍結されて途中で止まるため)。
            // 次にアプリを開いたとき、または充電中に OS が処理タスクを起動したときに続ける
            guard backgroundRunAllowed else {
                modelStatus = "画面を開くと再開 (\(queue.count)件保留・充電中は自動で処理)"
                BackgroundTranscribe.schedule(needsNetwork: transcriptionNeedsNetwork)
                return
            }
            continueInBackgroundIfCheap()
            // 継続タスクの進捗の分母は、新しく届いた録音も含めて取り直す
            if let sink = progressSink {
                sink.totalUnitCount = max(1, Int64(runFinishedSeconds + pendingSeconds()))
            }
            let id = queue.removeFirst()
            defer { userRun.finish(id) }
            let desc = FetchDescriptor<Recording>(predicate: #Predicate { $0.id == id })
            // pending 以外 (完了済み・処理中・失敗確定) は二重処理しない
            guard let rec = try? context.fetch(desc).first, rec.statusRaw == "pending" else { continue }
            rec.statusRaw = "transcribing"
            rec.attempts += 1
            try? context.save()
            do {
                currentFileSeconds = rec.duration > 0 ? rec.duration : Self.audioDuration(rec.fileURL)
                let minutes = max(1, Int((currentFileSeconds / 60).rounded(.up)))
                let left = queue.count
                // 読み込み中は経過時間を出す (止まって見えないように。アプリの更新直後は端末向けの準備で数分かかる)
                let loading = modelLoaded ? nil : Task { @MainActor [weak self] in
                    let start = Date()
                    while !Task.isCancelled {
                        let m = Int(Date().timeIntervalSince(start) / 60)
                        let base = Self.effectiveEngine == .apple ? "iOS 標準の音声認識を準備中"
                            : "文字起こしモデルを読み込み中 (アプリの更新後は端末向けの準備で数分かかる)"
                        self?.modelStatus = base + (m > 0 ? " \(m)分経過・画面を開いたままにしてください" : "…")
                        try? await Task.sleep(for: .seconds(20))
                    }
                }
                defer { loading?.cancel() }
                if modelLoaded { modelStatus = "文字起こし中 (\(minutes)分の録音・残り\(left)件)" }
                reportProgress()
                // 進捗の更新は軽く保つ (ウィンドウが変わったときだけ MainActor へ戻す)
                let result = try await transcriber.transcribe(audioPath: rec.fileURL.path, onReady: { [weak self] in
                    Task { @MainActor in
                        loading?.cancel()
                        self?.modelStatus = "文字起こし中 (\(minutes)分の録音・残り\(left)件)"
                    }
                }) { [weak self] window in
                    Task { @MainActor in
                        self?.reportProgress(windowIndex: window)
                        // 30 秒ごとの区切りで進み具合を出す
                        guard let self, self.modelStatus.hasPrefix("文字起こし中") else { return }
                        self.modelStatus = "文字起こし中 \(min(minutes, window / 2 + 1)) / \(minutes)分 (残り\(left)件)"
                    }
                }
                loading?.cancel()
                if let used = result.engine { didLoadModel(used) }
                modelStatus = "準備完了"
                var text = result.text
                var raw: String?
                var proofreadDone = false
                if !text.isEmpty, canProofreadNow {
                    modelStatus = "文字起こしを校正中…"
                    let fileEnd = Int.max / 64  // 進捗は録音の終わりまで (校正中も継続タスクへ更新を送る)
                    // 校正は必須ではない。時間切れで取り消されたら、終わった文字起こしを捨てずに保存し、校正は後で行う
                    if let proofread = try? await Proofreader.proofread(text, onChunk: { [weak self] in
                        Task { @MainActor in self?.reportProgress(windowIndex: fileEnd) }
                    }) {
                        proofreadDone = true
                        if proofread != text {
                            raw = text
                            text = proofread
                        }
                    }
                    modelStatus = "準備完了"
                }
                rec.transcript = text
                rec.rawTranscript = raw
                FeedbackStore.saveSegments(result.pieces, for: rec.id)
                rec.needsProofread = !text.isEmpty && !proofreadDone
                // 文字が残らなかった理由を見えるようにする (文字起こしに成功した見た目にしない)
                rec.errorMessage = result.text.isEmpty ? result.emptyReason : nil
                rec.summary = nil  // 文字起こし直したら古い要約は使わない (振り返りで再利用されるため)
                rec.statusRaw = "done"
                runFinishedSeconds += currentFileSeconds
                currentFileSeconds = 0
                reportProgress()
            } catch is ModelLoadError where Task.isCancelled {
                // 時間切れ中の読み込みの中断は失敗ではない
                rec.statusRaw = "pending"
                rec.attempts -= 1
                queue.insert(rec.id, at: 0)
            } catch is ModelLoadError {
                // モデルを読み込めない (主にメモリ不足)。録音の失敗ではないので、全件を failed にせず保留に戻す
                rec.statusRaw = "pending"
                rec.attempts -= 1
                queue.insert(rec.id, at: 0)
                modelLoadFailures += 1
                try? context.save()
                if modelLoadFailures >= Self.maxModelLoadFailures {
                    // 恒久的な失敗で再試行を続けない。手動の再文字起こしかアプリ再起動で再開
                    modelStatus = "モデルを読み込めません (再文字起こしで再試行)"
                } else {
                    modelStatus = "モデルの読み込み待ち"
                    BackgroundTranscribe.schedule(needsNetwork: transcriptionNeedsNetwork)
                }
                return
            } catch {
                if Task.isCancelled {
                    // 時間切れによる中断は失敗ではない。試行回数を戻して先頭へ戻す
                    rec.statusRaw = "pending"
                    rec.attempts -= 1
                    queue.insert(rec.id, at: 0)
                } else {
                    rec.statusRaw = "failed"
                    rec.errorMessage = error.localizedDescription
                }
            }
            try? context.save()
            SyncTrigger.shared.request()
        }
        if !Task.isCancelled { await proofreadBacklog() }
    }

    /// 前面にいるときだけ始める。背景では、継続タスク・充電中の処理タスクが完了を伝える前に `summarizeInTask` で行う
    /// (完了を伝えた後の通信は途中で止められ、失敗として数えられて自動要約の対象から外れてしまうため)。
    func startSummaryBacklog() {
        guard summaryTask == nil, drainTask == nil, progressSink == nil, UIApplication.shared.applicationState == .active else { return }
        let token = UUID()
        summaryToken = token
        summaryTask = Task { @MainActor [self] in
            await summarizeBacklog()
            if summaryToken == token { summaryTask = nil }
        }
    }

    /// 止めた分は間隔を待たずに、次の drain の後で始め直せるようにする。
    private func stopSummaryBacklog() {
        guard let t = summaryTask else { return }
        t.cancel()
        if modelStatus.hasPrefix("要約を作成中") { modelStatus = "準備完了" }
        summaryTask = nil
        summaryToken = UUID()
        lastAutoSummaryRun = nil
    }

    /// 校正してよい状態か (外部電源につながっていて、端末内モデルが使える)。
    private var canProofreadNow: Bool {
        PowerPolicy.shouldProofread(charge: currentCharge(), isSimulator: isSimulator) && OnDeviceSummarizer.isAvailable
    }

    /// 1 回の処理で後から校正する録音の上限。
    static let proofreadBacklogLimit = 10

    /// 電池で処理した・時間切れで中断した録音を、充電中に校正する。要約より先に行い、要約は校正後の文から作る。
    /// 校正を待つ間に要約された録音は、校正しない (要約と文字起こしをずらさない)。
    /// 継続タスク (利用者の「今すぐ」) の中では行わない (進捗が動かず、OS に止められるおそれがあるため)。
    private func proofreadBacklog() async {
        guard progressSink == nil, canProofreadNow else { return }
        var d = FetchDescriptor<Recording>(
            // 要約済みの録音は対象外 (校正で文が変わると要約の根拠とずれる。要約には利用者の TODO の完了・編集が入っているため消さない)
            predicate: #Predicate { $0.needsProofread && $0.statusRaw == "done" && $0.summary == nil },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        d.fetchLimit = Self.proofreadBacklogLimit
        guard let recs = try? context.fetch(d), !recs.isEmpty else { return }
        defer { if modelStatus.hasPrefix("文字起こしを校正中") { modelStatus = "準備完了" } }
        for (i, rec) in recs.enumerated() {
            guard !Task.isCancelled, canProofreadNow else { return }
            guard rec.isAlive else { continue }
            guard let t = rec.transcript, !t.isEmpty else { rec.needsProofread = false; continue }
            modelStatus = "文字起こしを校正中 \(i + 1) / \(recs.count)"
            guard let fixed = try? await Proofreader.proofread(t) else { return }  // 取り消し・一時的な失敗: 校正待ちのまま次の機会に回す
            // 待つ間に削除・文字起こし直しされた録音には上書きしない
            guard rec.isAlive, rec.transcript == t, rec.summary == nil else { continue }
            if fixed != t {
                rec.rawTranscript = t
                rec.transcript = fixed
            }
            rec.needsProofread = false
            try? context.save()
            SyncTrigger.shared.request()
        }
    }

    /// 1 回の処理で自動要約する録音の上限 (外部 API の呼び出し回数と時間を抑える)。
    static let autoSummaryLimit = 20

    /// 自動要約に続けて失敗した録音は、アプリを再起動するまで自動では試さない (外部 API への再送を繰り返さない)。
    static let autoSummaryMaxFailures = 2
    /// 電源の通知のたびに走らないよう、自動要約の開始に間隔を空ける。
    static let autoSummaryInterval: TimeInterval = 120

    /// 文字起こし済みで要約の無い録音を、新しい順に要約して保存する (最初の画面とやることの一覧に使う)。
    /// 外部 API は利用者が送信を許可したときだけ (Summarizer が経路を決める)。端末内モデルは電力を使うため、充電中か、アプリを開いているあいだ (残量 20% 以上) だけ。
    /// 画面を閉じても続く継続タスクの中では行わない (進捗を送れず、OS に止められるのを避ける)。
    /// - Parameters:
    ///   - fromTask: 背景タスクの中から呼ぶ。開始の間隔を空けない (OS が起こした機会を逃さない)。
    ///   - progress: (済んだ件数, 対象の件数)。継続タスクへ進捗を送るために使う。
    private func summarizeBacklog(fromTask: Bool = false, progress: ((Int, Int) -> Void)? = nil) async {
        guard fromTask || progressSink == nil else { return }
        if !fromTask, let last = lastAutoSummaryRun, Date().timeIntervalSince(last) < Self.autoSummaryInterval { return }
        guard let firstRoute = try? Summarizer.currentRoute(), autoSummaryPowerOK(firstRoute) else { return }
        if !fromTask { lastAutoSummaryRun = Date() }  // 背景で済ませた直後に開いても、前面の要約を間隔で飛ばさない
        var d = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.statusRaw == "done" && $0.summary == nil && $0.transcript != nil && $0.transcript != "" },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)])
        d.fetchLimit = Self.autoSummaryLimit
        guard let recs = try? context.fetch(d) else { return }
        let targets = recs.filter { (autoSummaryFailures[$0.id] ?? 0) < Self.autoSummaryMaxFailures }
        guard !targets.isEmpty else { return }
        progress?(0, targets.count)
        defer { progress?(targets.count, targets.count) }
        // 中断・取り消しでも「要約を作成中」の表示を残さない (「充電待ち」などの表示に戻す)
        let statusBefore = modelStatus
        // 取り消された古い要約は表示に触れない (文字起こしの表示を上書きしない)
        defer { if !Task.isCancelled, modelStatus.hasPrefix("要約を作成中") { modelStatus = statusBefore } }
        defer { SyncTrigger.shared.request() }
        // 削除・要約済み・対象外になった録音の持ち越しは捨てる (文字起こしをメモリに残さない)
        let ids = Set(targets.map(\.id))
        awaitingReview = awaitingReview.filter { ids.contains($0.key) }
        var consecutiveFailures = 0, consecutiveBusy = 0
        for (i, rec) in targets.enumerated() {
            if i > 0 { progress?(i, targets.count) }
            if Task.isCancelled || !rec.isAlive { continue }
            // 端末内モデルが混み続けるときは、残りを次の機会に回す
            if consecutiveBusy >= 3 { return }
            // 許可の取り消し・送信先の切り替え・充電の抜き差しを 1 件ごとに反映する
            guard let route = try? Summarizer.currentRoute(), route == firstRoute, autoSummaryPowerOK(route) else { return }
            guard let t = rec.transcript, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard !Task.isCancelled else { return }
            modelStatus = "要約を作成中 \(i + 1) / \(targets.count)"
            do {
                let draft: Summarizer.Result
                if let held = awaitingReview[rec.id], held.transcript == t {
                    draft = held.draft
                } else {
                    // 雑音や断片だけの録音は要約しない (外部 API へも送らない)。判定できなければ要約する
                    if try await SummaryReviewer.isMeaningful(t) == false {
                        if rec.isAlive, rec.transcript == t, rec.summary == nil {
                            rec.summary = SummaryReviewGuard.notMeaningfulSummary  // 要約はしていないため「で要約」の注記は付けない
                            try? context.save()
                        }
                        continue
                    }
                    draft = try await Summarizer.summarize(rec.summaryInput ?? t, route: route)
                }
                // 表示する前に端末内モデルで見直す。混雑で見直せなければ、要約を持ったまま次の機会に回す
                let result: Summarizer.Result
                do {
                    result = try await Summarizer.review(draft)
                } catch is SummaryReviewer.Busy {
                    awaitingReview[rec.id] = (t, draft)
                    consecutiveBusy += 1
                    continue
                }
                awaitingReview[rec.id] = nil
                consecutiveFailures = 0
                consecutiveBusy = 0
                // 待つ間に削除・文字起こし直し・手動要約された録音には上書きしない
                if rec.isAlive, rec.transcript == t, rec.summary == nil {
                    rec.summary = result.labeled
                    try? context.save()
                }
            } catch is SummaryReviewer.Busy {
                consecutiveBusy += 1  // 意味の判定が混雑で止まった。この録音は外部 API へ送らずに次の機会に回す
            } catch {
                if Task.isCancelled { return }
                autoSummaryFailures[rec.id, default: 0] += 1
                consecutiveFailures += 1
                // 続けて失敗するのは通信断・キー無効などの共通の原因が多い。残りは次回に回す
                if consecutiveFailures >= 2 { return }
            }
        }
    }

    /// 継続タスクの進捗で、要約 1 件を何単位に数えるか (文字起こしは音声 1 秒が 1 単位)。
    static let summaryProgressUnits: Int64 = 60

    /// 背景タスクの中で要約を行い、終わるまで待つ。前面で動いていた要約は止めて引き継ぐ
    /// (待つだけだと進捗を送れず、時間切れでも止められないため。二重には要約しない)。
    /// 電力の条件は前面と同じ (`autoSummaryPowerOK`): 端末内モデルは充電中だけ、外部 API は電源を問わない。
    /// - Returns: 失効せずに最後まで進んだか。
    private func summarizeInTask(cancelledBy handle: TaskHandle, progress: ((Int, Int) -> Void)? = nil) async -> Bool {
        stopSummaryBacklog()
        let token = UUID()
        summaryToken = token
        let task = Task { @MainActor [self] in await summarizeBacklog(fromTask: true, progress: progress) }
        summaryTask = task
        handle.onExpire { task.cancel() }
        await task.value
        if summaryToken == token { summaryTask = nil }
        return !handle.isExpired && !task.isCancelled
    }

    /// 要約の無い録音が残っていれば、充電中に OS が起こす処理タスクを申請しておく。
    private func scheduleIfSummariesPending() {
        // 文字起こしが残っているあいだは drain の申請 (通信の要否) を上書きしない
        guard queue.isEmpty, let route = try? Summarizer.currentRoute() else { return }
        var d = FetchDescriptor<Recording>(
            predicate: #Predicate { $0.statusRaw == "done" && $0.summary == nil && $0.transcript != nil && $0.transcript != "" })
        d.fetchLimit = 1
        guard let n = try? context.fetchCount(d), n > 0 else { return }
        BackgroundTranscribe.schedule(needsNetwork: route == .remote)
    }

    /// 端末内モデルは充電中か、アプリを開いているあいだ (残量 20% 以上・低電力モードでない) だけ。外部 API は端末の負荷が小さいので電源を問わない (送信の許可は経路の判定で確認済み)。
    private func autoSummaryPowerOK(_ route: SummaryRoute) -> Bool {
        route == .remote || PowerPolicy.shouldProofread(charge: currentCharge(), isSimulator: isSimulator)
            || (foregroundRun && canTranscribeNow(userInitiated: true))
    }
}

extension Pipeline: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {}
    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    /// Watch の録音の状態の変化 (始めた・止まった・終了されていた)。届くまで OS が持ち続ける。
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let event = RecorderEvent(userInfo: userInfo) else { return }
        Task { @MainActor in RecorderEventStore.shared.append(event) }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // file.fileURL はコールバック後に消える → 同期的に退避
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        try? FileManager.default.copyItem(at: file.fileURL, to: tmp)
        // [String: Any] は Sendable でないため、ここで Sendable なプリミティブへ取り出す
        let meta = file.metadata ?? [:]
        let startedAtEpoch = meta[TransferKey.startedAt] as? TimeInterval ?? Date().timeIntervalSince1970
        let duration = meta[TransferKey.duration] as? TimeInterval ?? 0
        let battery = Double(meta[TransferKey.batteryLevel] as? Float ?? -1)
        Task { @MainActor in
            self.ingest(tempURL: tmp, startedAtEpoch: startedAtEpoch, duration: duration, battery: battery)
        }
    }
}

/// WhisperKit(非Sendable)を保持し、MainActorとの間では Sendable な値(パス/文字列)のみを受け渡す。
/// 文字起こしは Pipeline の drainTask が直列化する。モデルの読み込みだけは前面の先読みと重なりうるため、
/// 1 本の読み込みを皆で待つ (二重に読み込むとメモリが倍になり、OS に終了される)。
final class Transcriber: @unchecked Sendable {
    /// 読み込んだモデル。Task の結果として受け渡すための入れ物 (WhisperKit は Sendable でない)。
    private final class Loaded: @unchecked Sendable {
        let kit: WhisperKit
        init(_ kit: WhisperKit) { self.kit = kit }
    }
    private let lock = NSLock()
    /// 読み込み中または読み込み済みのモデル。読み込めたら解放しない (失敗したときだけ外して再試行できるようにする)。
    private var loading: Task<Loaded, Error>?
    /// Whisper を選んでいるか。外れても、読み込み中・文字起こし中の間は手放さず、使い終わったときに手放す
    /// (途中で手放すと、選び直したときに 2 本目を読み込み、メモリが倍になる)。
    private var whisperWanted = Pipeline.effectiveEngine == .whisper
    /// 読み込み・文字起こしで Whisper を使っている数。
    private var whisperUsers = 0

    /// メル計算は既定で GPU を使うが、背景では GPU を使えない (専用 entitlement が必要で、非対応の端末もある)。
    /// 計算が軽いメルだけ CPU に固定し、重いエンコーダ・デコーダは既定 (ANE) のままにする。
    private static let computeOptions = ModelComputeOptions(melCompute: .cpuOnly)

    struct Output: Sendable {
        let text: String
        let level: AudioLevel?
        /// 無音と判定して Whisper を呼ばなかった。
        let skippedSilent: Bool
        /// 実際に使った仕組み (iOS 標準を選んでいても、使えない端末では Whisper になる)。無音で飛ばしたときは nil。
        var engine: TranscriptionEngine?
        /// 認識結果の区切りと区間ごとの元の音量 (改善用データ。声の種類の印を付ける単位)。
        var pieces: [Feedback.Piece] = []

        var emptyReason: String {
            let db = level.map { " (最大音量 \(Int($0.peakDBFS)) dBFS)" } ?? ""
            return skippedSilent ? "無音と判定したため文字起こししていません\(db)" : "音声を言葉として認識できませんでした\(db)"
        }
    }

    /// 同梱のモデルを読み込む (読み込み済みならそれを返す)。通信はしない。
    /// 失敗は ModelLoadError にまとめる (録音そのものの失敗と区別して、保留に戻すため)。
    @concurrent
    /// 返したモデルを使い終えたら、必ず releaseWhisper() を呼ぶ (失敗して投げたときは呼ばない)。
    func loadModel() async throws -> WhisperKit {
        let task = lock.withLock { () -> Task<Loaded, Error> in
            whisperUsers += 1
            if let loading { return loading }
            let t = Task.detached(priority: .userInitiated) { try await Self.loadBundled() }
            loading = t
            return t
        }
        do {
            return try await task.value.kit
        } catch {
            lock.withLock {
                if loading == task { loading = nil }
                whisperUsers -= 1
            }
            throw (error as? ModelLoadError) ?? ModelLoadError(underlying: error.localizedDescription)
        }
    }

    private static func loadBundled() async throws -> Loaded {
        guard let root = Pipeline.bundledModelRoot else {
            throw ModelLoadError(underlying: "アプリにモデルが入っていません")
        }
        // トークナイザも同梱のもの (root/huggingface/models/openai/whisper-large-v3) を使う。
        // tokenizerFolder を渡さないと Documents の古い取得先を探し、無ければ通信して取得するため
        let kit = try await WhisperKit(WhisperKitConfig(
            modelFolder: root.appending(path: Pipeline.modelName).path,
            tokenizerFolder: root.appending(path: "huggingface"),
            computeOptions: computeOptions, load: false, download: false))
        try await kit.loadModels()
        return Loaded(kit)
    }

    /// 読み込んだ Whisper を使い終えた。選んでいなければ、ここで手放す。
    func releaseWhisper() {
        lock.withLock {
            whisperUsers -= 1
            releaseIfUnwanted()
        }
    }

    /// 設定で選んだ仕組みを伝える。iOS 標準にしたら、使っていない Whisper を手放す (約600MBのメモリを空ける)。
    func setWhisperWanted(_ wanted: Bool) {
        lock.withLock {
            whisperWanted = wanted
            releaseIfUnwanted()
        }
    }

    /// lock の中で呼ぶ。
    private func releaseIfUnwanted() {
        if !whisperWanted, whisperUsers == 0 { loading = nil }
    }

    /// - Parameter onWindow: 30 秒ウィンドウが進むたびに、処理中のウィンドウ番号 (0 始まり) を渡す。
    @concurrent
    /// - Parameter onReady: モデルの準備ができ、文字起こしを始めるときに呼ぶ (無音で飛ばしたときは呼ばない)。
    func transcribe(audioPath: String, onReady: (@Sendable () -> Void)? = nil,
                    onWindow: (@Sendable (Int) -> Void)? = nil) async throws -> Output {
        // 無音ならモデルを読み込まずに終える (Whisper は無音から定型文を作るうえ、電力も使う)
        let level = AudioLevel.measure(URL(fileURLWithPath: audioPath))
        if let level, level.isSilent { return Output(text: "", level: level, skippedSilent: true) }
        // 小さい声を持ち上げた音声を、選んだ仕組みに渡す (無音の判定は上で元の音量で済ませている)
        // 区間ごとの元の音量を後で測れるよう、持ち上げる倍率を先に求める (元の音声を持ち続けるとメモリが倍になる)
        let (samples, gain): ([Float], Float) = try {
            let raw = try AudioProcessor.loadAudioAsFloatArray(fromPath: audioPath)
            return (AudioGain.normalized(raw), AudioGain.gain(for: raw))
        }()
        if Pipeline.effectiveEngine == .apple {
            do {
                // 認識データの確認・取得 (初回だけ通信) を済ませてから「文字起こし中」にする
                let module: SpeechTranscriber
                do {
                    module = try await AppleSpeech.makeTranscriber()
                } catch let e as AppleSpeech.Unavailable {
                    // 端末が日本語に対応していない。以後は通信を要求しない (下で Whisper に切り替える)
                    UserDefaults.standard.set(true, forKey: AppleSpeech.unavailableKey)
                    setWhisperWanted(true)  // 以後は Whisper を使い続けるので、使い終えても手放さない
                    throw e
                }
                onReady?()
                let pieces = try await AppleSpeech.transcribe(samples: samples, module: module) { seconds in
                    onWindow?(Int(seconds / 30))
                }
                let segments = pieces.map { TranscriptCleaner.Segment(text: $0.text) }
                return Output(text: TranscriptCleaner.clean(segments), level: level, skippedSilent: false,
                              engine: .apple, pieces: Feedback.withLevels(pieces, samples: samples, gain: gain))
            } catch is AppleSpeech.Unavailable {
                // 日本語に対応していない端末・音声を渡せないときは、同梱の Whisper で続ける
            }
        }
        let w = try await loadModel()
        defer { releaseWhisper() }
        // 読み込みは共有のため取り消しで止めない (読み込み終えたモデルは次に使う)。待つ間に取り消されたら推論は始めない
        try Task.checkCancellation()
        // chunkingStrategy: .vad は無音を捨てず、長尺音声を無音境界で分割するだけ (公式README)。
        // 推論量は減らず並列度が上がるため使わない。
        onReady?()
        var lastWindow = -1
        let results: [TranscriptionResult] = try await w.transcribe(
            audioArray: samples,
            // 書き方の手本 (promptTokens) は渡さない。同梱のモデルと WhisperKit 0.18.0 では、手本を付けると
            // 普通の声でも結果が空になる (2026-12-05、Mac で同じモデルを使って確認。手本なしなら句読点付きで出る)。
            // 原因の見立て: 手本があると先読みの記憶 (prefill cache) が使われず、最初の語の確からしさの判定
            // (firstTokenLogProbThreshold、既定 -1.5) が手本の先頭で行われて区間がすぐ終わる (TextDecoder.swift)。
            // 確認は scripts/whisper-probe で行う
            decodeOptions: DecodingOptions(language: "ja", skipSpecialTokens: true)
        ) { progress in
            if progress.windowId != lastWindow {
                lastWindow = progress.windowId
                onWindow?(progress.windowId)
            }
            return nil  // 続行 (取り消しは Task の取り消しで効く)
        }
        let raw = results.flatMap(\.segments)
        let segments = raw.map { TranscriptCleaner.Segment(text: $0.text) }
        let pieces = raw.map {
            Feedback.Piece(text: TranscriptCleaner.clean([TranscriptCleaner.Segment(text: $0.text)]),
                           start: Double($0.start), end: Double($0.end))
        }.filter { !$0.text.isEmpty }
        return Output(text: TranscriptCleaner.clean(segments), level: level, skippedSilent: false,
                      engine: .whisper, pieces: Feedback.withLevels(pieces, samples: samples, gain: gain))
    }
}

/// 同梱モデルの読み込みに失敗した。録音そのものの失敗とは区別して、保留として扱う。
struct ModelLoadError: Error, LocalizedError {
    let underlying: String
    var errorDescription: String? { "モデルを読み込めません: \(underlying)" }
}
