import Foundation

enum SyncError: Error, Equatable, LocalizedError {
    case otherWriter
    case unreadableIndex
    case emptyStore
    case cancelled

    var errorDescription: String? {
        switch self {
        case .otherWriter: return "別の端末、または以前のインストールがこのフォルダへ書き出しています。引き継ぐ場合はフォルダを選び直してください"
        case .unreadableIndex: return "同期先の index.json をまだ読めません。iCloud の取得後にもう一度お試しください"
        case .emptyStore: return "録音を 1 件も読めなかったため、書き出しを中止しました"
        case .cancelled: return "書き出しを中断しました。次の機会に続けます"
        }
    }
}

struct SyncReport: Equatable {
    var recordings = 0
    var written = 0
    var removed = 0
    /// 他者のファイルがある・読めないために触れなかった件数。
    var skipped = 0
    var failed = 0
    var firstError: String?
}

enum SyncFolderState: Equatable {
    case free
    case otherWriter(exportID: String)
    case unreadable
}

/// 望ましいファイル一式と目録の差分を同期先へ反映する (一方向)。呼び出し側のスレッドで最後まで同期的に動く。
struct SyncEngine {
    let root: URL
    let owner: SyncOwner
    /// 利用者がフォルダの引き継ぎを選んだ。
    let allowTakeover: Bool
    let ledger: TodoLedger
    let timeZone: TimeZone
    /// 保存済みの振り返り (その日の録音の日時を渡す)。
    let reflection: (Date) -> String?
    let now: () -> Date
    let isCancelled: () -> Bool
    var cancellation = SyncCancellation()

    private var writer: MirrorWriter { MirrorWriter(root: root, exportID: owner.exportID, cancellation: cancellation) }

    static func inspect(_ root: URL, owner: SyncOwner) -> SyncFolderState {
        let path = SyncDocuments.indexPath
        let mirror = MirrorWriter(root: root, exportID: owner.exportID)
        let data: Data
        switch mirror.contents(at: mirror.url(path), path: path) {
        case .absent: return .free
        case .unreadable: return .unreadable
        case .data(let found): data = found
        }
        // このアプリのものでない index.json は上書きしないだけで、フォルダは使える
        guard let exportID = SyncDocuments.owner(of: data, path: path) else { return .free }
        return exportID == owner.exportID && SyncDocuments.writer(ofIndex: data) == owner.writerID
            ? .free : .otherWriter(exportID: exportID)
    }

    /// - Parameters:
    ///   - deleted: 利用者が削除した録音と開始日時。ファイルを消すのはこの id だけ。
    ///   - page: offset から始まる録音の束 (古い順)。空で終わり。投げたら以後の更新をしない。
    func run(manifest: inout SyncManifest, deleted: [UUID: Date],
             page: (Int) throws -> [SyncRecording]) throws -> SyncReport {
        try checkCancelled()
        switch Self.inspect(root, owner: owner) {
        case .unreadable: throw SyncError.unreadableIndex
        case .otherWriter where !allowTakeover: throw SyncError.otherWriter
        default: break
        }
        var report = SyncReport()
        let entries = try writeRecordings(manifest: &manifest, report: &report, deleted: deleted, page: page)
        let known = Set(manifest.files.values.compactMap(\.recordingID))
        if entries.isEmpty, !known.subtracting(deleted.keys).isEmpty { throw SyncError.emptyStore }

        try removeDeleted(manifest: &manifest, report: &report, entries: entries, deleted: deleted)
        try put(SyncDocuments.readmePath, manifest: &manifest, report: &report) { _ in
            Data(SyncDocuments.readme(owner: owner).utf8)
        }

        var days: [SyncIndexDay] = []
        for (day, list) in Dictionary(grouping: entries, by: \.day).sorted(by: { $0.key < $1.key }) {
            let path = SyncDocuments.dayPath(day)
            let text = list.map(\.startedAt).min().flatMap(reflection)
            let present = try put(path, day: day, manifest: &manifest, report: &report) { stamp in
                Data(SyncDocuments.day(day, reflection: text, entries: list, ledger: ledger, owner: owner, updatedAt: stamp).utf8)
            }
            if present, let e = manifest.files[path] {
                days.append(SyncIndexDay(date: day, path: path, updatedAt: e.updatedAt, sha256: e.sha256))
            }
        }

        let todosPresent = try put(SyncDocuments.todosPath, manifest: &manifest, report: &report) { _ in
            SyncDocuments.todos(entries: entries, ledger: ledger, owner: owner, timeZone: timeZone)
        }
        let todos = todosPresent ? manifest.files[SyncDocuments.todosPath].map {
            SyncIndexFile(path: SyncDocuments.todosPath, sha256: $0.sha256)
        } : nil

        let recordings = entries.sorted { $0.startedAt < $1.startedAt }.compactMap { d -> SyncIndexRecording? in
            guard let e = manifest.files[d.path], e.recordingID == d.id else { return nil }
            return SyncIndexRecording(
                id: d.id.uuidString, path: d.path, day: d.day,
                startedAt: SyncDocuments.timestamp(d.startedAt, timeZone: timeZone),
                durationSec: max(0, Int(d.duration.rounded())), status: d.status,
                hasTranscript: d.hasTranscript, hasSummary: !(d.summary ?? "").isEmpty,
                needsProofread: d.needsProofread, updatedAt: e.updatedAt, sha256: e.sha256)
        }
        try put(SyncDocuments.indexPath, manifest: &manifest, report: &report, takingOver: allowTakeover) { stamp in
            SyncDocuments.index(recordings: recordings, days: days, todos: todos, owner: owner, generatedAt: stamp)
        }
        report.recordings = recordings.count
        return report
    }

    /// 目録に載り、自分の印があるファイルをすべて消す。戻り値は消した件数。
    static func erase(root: URL, owner: SyncOwner, manifest: inout SyncManifest,
                      cancellation: SyncCancellation = SyncCancellation()) -> Int {
        let mirror = MirrorWriter(root: root, exportID: owner.exportID, cancellation: cancellation)
        var removed = 0
        for path in manifest.files.keys.sorted() {
            let existed = mirror.exists(path)
            guard let outcome = try? mirror.remove(path), outcome != .unreadable else { continue }
            if existed, outcome == .done { removed += 1 }
            manifest.files[path] = nil
        }
        return removed
    }

    // MARK: - 内部

    private func checkCancelled() throws {
        if isCancelled() || cancellation.isCancelled { throw SyncError.cancelled }
    }

    private func writeRecordings(manifest: inout SyncManifest, report: inout SyncReport, deleted: [UUID: Date],
                                 page: (Int) throws -> [SyncRecording]) throws -> [SyncDigest] {
        // 一度決めたパスは持ち続ける (端末の時差が変わっても二重にしない)
        var paths: [UUID: String] = [:]
        for (path, entry) in manifest.files { if let id = entry.recordingID { paths[id] = path } }
        var taken = Set(paths.values)
        var seen = Set<UUID>()
        var entries: [SyncDigest] = []
        var offset = 0
        while true {
            try checkCancelled()
            let batch = try page(offset)
            if batch.isEmpty { return entries }
            offset += batch.count
            for r in batch where deleted[r.id] == nil && seen.insert(r.id).inserted {
                try checkCancelled()
                var path = paths[r.id] ?? SyncDocuments.recordingPath(id: r.id, startedAt: r.startedAt, timeZone: timeZone)
                if paths[r.id] == nil, taken.contains(path) {
                    path = SyncDocuments.recordingPath(id: r.id, startedAt: r.startedAt, timeZone: timeZone, fullID: true)
                }
                taken.insert(path)
                let day = String(path.split(separator: "/").dropFirst().first ?? "")
                let summary = r.summary.map { ledger.overlay(summary: $0, startedAt: r.startedAt, recording: r.id) }
                try put(path, recordingID: r.id, day: day, manifest: &manifest, report: &report) { stamp in
                    Data(SyncDocuments.recording(r, summary: summary, owner: owner, updatedAt: stamp, timeZone: timeZone).utf8)
                }
                entries.append(SyncDigest(r, path: path, day: day))
            }
        }
    }

    private func removeDeleted(manifest: inout SyncManifest, report: inout SyncReport,
                               entries: [SyncDigest], deleted: [UUID: Date]) throws {
        let gone = manifest.files.filter { $0.value.recordingID.map { deleted[$0] != nil } ?? false }.keys.sorted()
        for path in gone { try delete(path, manifest: &manifest, report: &report) }
        // 目録を失った後でも消せるよう、開始日時から決まるパスも調べる (フォルダの切り替え、書いた直後の強制終了)
        let livePaths = Set(entries.map(\.path))
        for (id, startedAt) in deleted {
            for fullID in [false, true] {
                let path = SyncDocuments.recordingPath(id: id, startedAt: startedAt, timeZone: timeZone, fullID: fullID)
                let ownedByOther = manifest.files[path] != nil || livePaths.contains(path)
                if !ownedByOther, writer.exists(path) { try delete(path, manifest: &manifest, report: &report) }
            }
        }
        // 録音が 1 件も残っていない日の日次ファイルを消す
        let live = Set(entries.map(\.day)).union(manifest.files.values.filter { $0.recordingID != nil }.compactMap(\.day))
        let listed = manifest.files.filter { $0.key.hasPrefix("days/") }.compactMap(\.value.day)
        let deletedDays = deleted.values.map { SyncDocuments.dayString($0, timeZone: timeZone) }
        for day in Set(listed + deletedDays).subtracting(live).sorted() where writer.exists(SyncDocuments.dayPath(day)) {
            try delete(SyncDocuments.dayPath(day), manifest: &manifest, report: &report)
        }
    }

    private func delete(_ path: String, manifest: inout SyncManifest, report: inout SyncReport) throws {
        try checkCancelled()
        do {
            switch try writer.remove(path) {
            case .done:
                manifest.files[path] = nil
                report.removed += 1
            case .foreign:
                manifest.files[path] = nil
                report.skipped += 1
            case .unreadable:
                report.skipped += 1  // 目録に残して次回やり直す
            }
        } catch {
            try checkCancelled()
            report.failed += 1
            report.firstError = report.firstError ?? error.localizedDescription
        }
    }

    /// 内容が変わったか、ファイルが無いときだけ書く。戻り値は同期先に自分のファイルがあるか。
    @discardableResult
    private func put(_ path: String, recordingID: UUID? = nil, day: String? = nil,
                     manifest: inout SyncManifest, report: inout SyncReport, takingOver: Bool = false,
                     content: (String) -> Data) throws -> Bool {
        try checkCancelled()
        let hash = SyncDocuments.sha256(content(""))
        if !takingOver, manifest.files[path]?.contentHash == hash, writer.exists(path) { return true }
        let stamp = SyncDocuments.timestamp(now(), timeZone: timeZone)
        let data = content(stamp)
        do {
            switch try writer.write(data, to: path) {
            case .done:
                manifest.files[path] = SyncManifest.Entry(contentHash: hash, sha256: SyncDocuments.sha256(data),
                                                          updatedAt: stamp, recordingID: recordingID, day: day)
                report.written += 1
                return true
            case .foreign:
                manifest.files[path] = nil
                report.skipped += 1
            case .unreadable:
                report.skipped += 1
            }
        } catch {
            try checkCancelled()
            report.failed += 1
            report.firstError = report.firstError ?? error.localizedDescription
        }
        return false
    }
}
