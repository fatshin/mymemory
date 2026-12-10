import Foundation
import SwiftData
import UIKit

/// 直近の書き出しの結果 (設定画面に出す)。
struct SyncStatus: Codable, Equatable {
    var folderName: String?
    var lastSync: Date?
    var recordings = 0
    var skipped = 0
    var failed = 0
    var message: String?
    /// 消去して停止の途中 (消せないファイルが残っている)。
    var erasing: Bool?
}

/// 利用者が選んだフォルダへの書き出し。ファイル操作はすべて専用の直列キューで行う
/// (調整付きアクセスは待たされるため、Swift の協調スレッドを塞がない)。
final class ExportSync: @unchecked Sendable {
    static let shared = ExportSync()

    private enum Key {
        static let bookmark = "sync.bookmark.v1"
        static let exportID = "sync.exportID"
        static let deleted = "sync.deleted.v1"
        static let takeover = "sync.takeover"
        static let erasing = "sync.erasing"
        static let status = "sync.status.v1"
    }

    static let pageSize = 200

    /// フォルダを選んだ直後の確認結果。
    struct Candidate: Sendable {
        let url: URL
        let state: SyncFolderState
    }

    private let queue = DispatchQueue(label: "com.fatshin.mymemory.export-sync", qos: .utility)
    private let lock = NSLock()
    private var container: ModelContainer?
    private var running: SyncCancellation?
    private let defaults = UserDefaults.standard

    /// アプリの起動時に 1 回だけ呼ぶ。
    /// 削除が保存される前に終了すると録音は残るため、残っている録音の削除の記録はここで外す
    /// (この時点には未保存の削除が無い)。
    func configure(container: ModelContainer) {
        lock.withLock { self.container = container }
        let context = ModelContext(container)
        let survivors = deletedRecordings.keys.filter { id in
            let d = FetchDescriptor<Recording>(predicate: #Predicate { $0.id == id })
            return ((try? context.fetchCount(d)) ?? 0) > 0
        }
        guard !survivors.isEmpty else { return }
        lock.withLock {
            var raw = defaults.dictionary(forKey: Key.deleted) as? [String: Double] ?? [:]
            for id in survivors { raw[id.uuidString] = nil }
            defaults.set(raw, forKey: Key.deleted)
        }
    }

    var isEnabled: Bool { defaults.data(forKey: Key.bookmark) != nil }

    var status: SyncStatus {
        defaults.data(forKey: Key.status).flatMap { try? JSONDecoder().decode(SyncStatus.self, from: $0) } ?? SyncStatus()
    }

    private func save(_ status: SyncStatus) {
        if let data = try? JSONEncoder().encode(status) { defaults.set(data, forKey: Key.status) }
    }

    // MARK: - 削除の記録

    /// 削除した録音の id と開始日時。フォルダを選び直した後や目録を失った後にも消せるよう、持ち続ける (1 件数十バイト)。
    private var deletedRecordings: [UUID: Date] {
        let raw = defaults.dictionary(forKey: Key.deleted) as? [String: Double] ?? [:]
        return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            UUID(uuidString: key).map { ($0, Date(timeIntervalSince1970: value)) }
        })
    }

    /// 利用者が録音を削除する前に呼ぶ。書き出しが無効でも残し、有効にしたときに反映する。
    func recordDeletion(_ id: UUID, startedAt: Date) {
        lock.withLock {
            var raw = defaults.dictionary(forKey: Key.deleted) as? [String: Double] ?? [:]
            raw[id.uuidString] = startedAt.timeIntervalSince1970
            defaults.set(raw, forKey: Key.deleted)
        }
    }

    // MARK: - 端末内の控え

    private static var supportDirectory: URL {
        let d = URL.applicationSupportDirectory.appendingPathComponent("Sync", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: d, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        return d
    }

    private static var manifestURL: URL { supportDirectory.appendingPathComponent("manifest.json") }

    private func loadManifest() -> SyncManifest {
        (try? Data(contentsOf: Self.manifestURL)).flatMap { try? JSONDecoder().decode(SyncManifest.self, from: $0) } ?? SyncManifest()
    }

    private func save(_ manifest: SyncManifest) {
        if let data = try? JSONEncoder().encode(manifest) { try? data.write(to: Self.manifestURL, options: .atomic) }
    }

    private var owner: SyncOwner {
        let exportID = defaults.string(forKey: Key.exportID) ?? {
            let new = UUID().uuidString
            defaults.set(new, forKey: Key.exportID)
            return new
        }()
        return SyncOwner(exportID: exportID, writerID: writerID)
    }

    /// インストールごとの値。バックアップに含めず、復元した別の端末が同じ値で書かないようにする。
    private var writerID: String {
        var url = Self.supportDirectory.appendingPathComponent("writer-id")
        if let id = try? String(contentsOf: url, encoding: .utf8), !id.isEmpty { return id }
        let new = UUID().uuidString
        try? Data(new.utf8).write(to: url, options: .atomic)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return new
    }

    private static func folderKey(_ url: URL) -> String {
        SyncDocuments.sha256(Data(url.resolvingSymlinksInPath().standardizedFileURL.path.utf8))
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - フォルダの選択と停止

    /// 選んだフォルダがほかの端末の書き出し先でないかを調べる。
    func inspect(_ url: URL) async -> Candidate? {
        await onQueue { [self] in
            guard url.startAccessingSecurityScopedResource() else { return nil }
            defer { url.stopAccessingSecurityScopedResource() }
            return Candidate(url: url, state: SyncEngine.inspect(url, owner: owner))
        }
    }

    /// 書き出し先にする。takeover は利用者が引き継ぎを選んだときだけ true。
    /// - Returns: 利用者に伝えること (失敗した理由など)。無ければ nil。
    func activate(_ candidate: Candidate, takeover: Bool) async -> String? {
        await onQueue { [self] in
            let url = candidate.url
            guard url.startAccessingSecurityScopedResource() else { return "フォルダを開けません。もう一度選んでください" }
            defer { url.stopAccessingSecurityScopedResource() }
            // iOS のブックマークはオプションなしで作る (security scope の指定は macOS 専用)
            guard let bookmark = try? url.bookmarkData() else { return "フォルダの許可を保存できません" }
            switch candidate.state {
            case .free:
                defaults.removeObject(forKey: Key.takeover)
            case .otherWriter(let exportID):
                guard takeover else { return SyncError.otherWriter.errorDescription }
                defaults.set(exportID, forKey: Key.exportID)
                defaults.set(true, forKey: Key.takeover)
            case .unreadable:
                return SyncError.unreadableIndex.errorDescription
            }
            let key = Self.folderKey(url)
            var manifest = loadManifest()
            var note: String?
            if defaults.bool(forKey: Key.erasing), manifest.folderKey != key, !manifest.files.isEmpty {
                note = "前のフォルダに、消去できなかったファイルが\(manifest.files.count)件残っています"
            }
            if manifest.folderKey != key {
                manifest = SyncManifest(folderKey: key)
                save(manifest)
            }
            defaults.removeObject(forKey: Key.erasing)
            defaults.set(bookmark, forKey: Key.bookmark)
            save(SyncStatus(folderName: url.lastPathComponent))
            return note
        }
    }

    /// 書き出しをやめる。erase なら、このアプリが書いたファイルを先に消す。
    /// - Returns: 利用者に伝えること。
    func stop(erase: Bool) async -> String? {
        lock.withLock { running }?.cancel()
        return await onQueue { [self] in
            guard erase else {
                forgetFolder()
                return nil
            }
            defaults.set(true, forKey: Key.erasing)
            guard let result = withFolder({ eraseFiles($0, cancellation: SyncCancellation()) }) else {
                forgetFolder()
                return "フォルダを開けないため消去できませんでした。同期は停止しました"
            }
            return result
        }
    }

    /// 消せないファイル (iCloud から未取得など) が残る間は許可を持ち続け、次の機会に消去をやり直す。
    private func eraseFiles(_ root: URL, cancellation: SyncCancellation) -> String {
        var manifest = loadManifest()
        let removed = SyncEngine.erase(root: root, owner: owner, manifest: &manifest, cancellation: cancellation)
        save(manifest)
        guard !manifest.files.isEmpty else {
            forgetFolder()
            return "\(removed)件のファイルを消去して停止しました"
        }
        let note = "\(manifest.files.count)件はまだ消せていません。取得できしだい消去します (書き出しは止めています)"
        var status = self.status
        status.message = note
        status.erasing = true
        save(status)
        return note
    }

    private func forgetFolder() {
        for key in [Key.bookmark, Key.takeover, Key.erasing] { defaults.removeObject(forKey: key) }
        save(SyncStatus())
    }

    /// 保存した許可でフォルダを開いて使う。開けなければ nil。
    private func withFolder<T>(_ body: (URL) -> T) -> T? {
        guard let bookmark = defaults.data(forKey: Key.bookmark) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource() else { return nil }
        defer { url.stopAccessingSecurityScopedResource() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        if stale, let new = try? url.bookmarkData() { defaults.set(new, forKey: Key.bookmark) }
        return body(url)
    }

    // MARK: - 書き出し

    /// 全体の照合を 1 回行う。cancellation.cancel() でファイルの区切りと調整の待ちから抜ける。
    func sync(_ cancellation: SyncCancellation) async {
        await onQueue { [self] in
            guard isEnabled, !cancellation.isCancelled else { return }
            lock.withLock { running = cancellation }
            defer { lock.withLock { running = nil } }
            let opened: Void? = withFolder { root in
                if defaults.bool(forKey: Key.erasing) {
                    _ = eraseFiles(root, cancellation: cancellation)
                } else {
                    reconcile(root, cancellation: cancellation)
                }
            }
            if opened == nil {
                var status = self.status
                status.message = "同期先フォルダを開けません。フォルダを選び直してください"
                save(status)
            }
        }
    }

    private func reconcile(_ root: URL, cancellation: SyncCancellation) {
        guard let container = lock.withLock({ self.container }) else { return }
        var ledger = defaults.data(forKey: TodoLedgerStore.defaultsKey)
            .flatMap { try? JSONDecoder().decode(TodoLedger.self, from: $0) } ?? TodoLedger()
        ledger.purge()  // 画面 (TodoLedgerStore) と同じく、期限切れの記録は効かせない
        let deleted = deletedRecordings
        var engine = SyncEngine(root: root, owner: owner, allowTakeover: defaults.bool(forKey: Key.takeover),
                                ledger: ledger, timeZone: .current,
                                reflection: { ReflectionStore.load($0)?.text },
                                now: { Date() }, isCancelled: { cancellation.isCancelled })
        engine.cancellation = cancellation
        var manifest = loadManifest()
        var status = self.status
        do {
            let report = try engine.run(manifest: &manifest, deleted: deleted) { offset in
                try Self.page(container, offset: offset)
            }
            status.lastSync = Date()
            status.recordings = report.recordings
            status.skipped = report.skipped
            status.failed = report.failed
            status.message = report.firstError
            // index.json を自分の id で書けるまで、引き継ぎの指示を持ち続ける
            if SyncEngine.inspect(root, owner: owner) == .free { defaults.removeObject(forKey: Key.takeover) }
        } catch {
            status.message = error.localizedDescription
        }
        save(manifest)  // 中断しても、書けた分の目録は残す
        save(status)
    }

    /// 古い順に pageSize 件を値へ写す。文脈は束ごとに作り直し、文字起こしをためない。
    private static func page(_ container: ModelContainer, offset: Int) throws -> [SyncRecording] {
        try autoreleasepool {
            let context = ModelContext(container)
            var d = FetchDescriptor<Recording>(sortBy: [SortDescriptor(\.startedAt), SortDescriptor(\.fileName)])
            d.fetchOffset = offset
            d.fetchLimit = pageSize
            return try context.fetch(d).map {
                SyncRecording(id: $0.id, startedAt: $0.startedAt, duration: $0.duration, statusRaw: $0.statusRaw,
                              transcript: $0.transcript, summary: $0.summary, needsProofread: $0.needsProofread)
            }
        }
    }
}

/// 画面と処理の側から書き出しを頼む窓口。続けて起きる変化は 2 秒まとめる。
@MainActor
final class SyncTrigger: ObservableObject {
    static let shared = SyncTrigger()

    @Published private(set) var status = ExportSync.shared.status
    @Published private(set) var enabled = ExportSync.shared.isEnabled
    @Published private(set) var syncing = false
    private var runs = 0

    private var pending: Task<Void, Never>?

    func reload() {
        status = ExportSync.shared.status
        enabled = ExportSync.shared.isEnabled
    }

    func request() {
        guard ExportSync.shared.isEnabled else { return }
        pending?.cancel()
        // 背景で受信した直後に停止されないよう、まとめる 2 秒の間も実行時間をもらう
        let waiting = BackgroundTime("export-sync-wait")
        pending = Task {
            defer { waiting.end() }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            pending = nil  // 走り出した回は、次の要求で取り消さない
            await syncNow()
        }
    }

    /// すぐに 1 回書き出して終わるまで待つ。背景に回っても書き終えられるよう実行時間をもらう。
    /// - Parameter handle: 背景の処理タスクの中で呼ぶときは、期限切れで中断する。
    func syncNow(expiring handle: TaskHandle? = nil) async {
        guard ExportSync.shared.isEnabled else { return }
        let cancellation = SyncCancellation()
        handle?.onExpire { cancellation.cancel() }
        let background = BackgroundTime("export-sync") { cancellation.cancel() }
        defer { background.end() }
        runs += 1
        syncing = true
        await ExportSync.shared.sync(cancellation)
        runs -= 1
        syncing = runs > 0
        reload()
    }
}

/// 背景で続けるための実行時間。期限が来たら必ず返す (返さないとアプリが終了させられる)。
@MainActor
private final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String, onExpire: @escaping @Sendable () -> Void = {}) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpire()
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
