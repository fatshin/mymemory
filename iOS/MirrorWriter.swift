import Foundation

/// 前回書いたファイルの目録。再書き込みの省略と、消してよいファイルの特定に使う。
struct SyncManifest: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// 時刻の欄を空にした内容のハッシュ (内容が変わったかの判定)。
        var contentHash: String
        /// ディスクに書いたバイト列のハッシュ (索引に載せる)。
        var sha256: String
        var updatedAt: String
        var recordingID: UUID?
        var day: String?
    }

    /// どのフォルダの目録か。
    var folderKey = ""
    var files: [String: Entry] = [:]
}

/// 実行中の書き出しを外から止める。待ちに入った調整付きアクセスも取り消す。
final class SyncCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var current: NSFileCoordinator?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let coordinator = lock.withLock { () -> NSFileCoordinator? in
            cancelled = true
            return current
        }
        coordinator?.cancel()
    }

    func makeCoordinator() -> NSFileCoordinator {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        let already = lock.withLock { () -> Bool in
            current = coordinator
            return cancelled
        }
        if already { coordinator.cancel() }  // 取り消しの後に作った分も待たせない
        return coordinator
    }
}

/// 同期先のファイル 1 つずつの操作。確認と書き込みは 1 回の調整付きアクセスの中で行う。
struct MirrorWriter {
    enum Outcome: Equatable {
        case done
        /// このアプリのものではないファイルがある、または同期先の外を指している。
        case foreign
        /// 中身を確かめられない (iCloud から未取得など)。
        case unreadable
    }

    let root: URL
    let exportID: String
    var cancellation = SyncCancellation()

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func exists(_ path: String) -> Bool {
        let file = url(path)
        let placeholder = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: file.path) || FileManager.default.fileExists(atPath: placeholder.path)
    }

    /// 途中のフォルダがリンクで同期先の外を指していないか。
    private func isInside(_ file: URL) -> Bool {
        var parent = file.deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: parent.path), parent.pathComponents.count > 1 {
            parent = parent.deletingLastPathComponent()
        }
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolved = parent.resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == base || resolved.hasPrefix(base + "/")
    }

    enum Contents {
        case absent
        case unreadable
        case data(Data)
    }

    /// 今ある中身。iCloud から未取得のものは待たされないように読まず、取得を頼むだけにする。
    func contents(at file: URL, path: String) -> Contents {
        guard exists(path) else { return .absent }
        var fresh = file
        fresh.removeAllCachedResourceValues()
        // iCloud の外のフォルダでは値が無いので、手元にあるとみなす
        let status = try? fresh.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        if status == .notDownloaded || !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            return .unreadable
        }
        guard let data = try? Data(contentsOf: file) else { return .unreadable }
        return .data(data)
    }

    /// 触れてはいけない理由。無いか、自分が書いたファイルなら nil。
    private func refusal(_ file: URL, path: String) -> Outcome? {
        switch contents(at: file, path: path) {
        case .absent: return nil
        case .unreadable: return .unreadable
        case .data(let data): return SyncDocuments.owner(of: data, path: path) == exportID ? nil : .foreign
        }
    }

    private func coordinate(_ file: URL, options: NSFileCoordinator.WritingOptions,
                            _ body: (URL) throws -> Outcome) throws -> Outcome {
        var coordinationError: NSError?
        var result: Result<Outcome, Error> = .failure(CocoaError(.userCancelled))
        cancellation.makeCoordinator().coordinate(writingItemAt: file, options: options, error: &coordinationError) { actual in
            result = Result { try body(actual) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    /// 無いか、自分が書いたファイルのときだけ、原子的に置き換える。
    func write(_ data: Data, to path: String) throws -> Outcome {
        let file = url(path)
        guard SyncDocuments.isSafePath(path), isInside(file) else { return .foreign }
        return try coordinate(file, options: .forReplacing) { actual in
            if let refusal = refusal(actual, path: path) { return refusal }
            try FileManager.default.createDirectory(at: actual.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: actual, options: .atomic)
            return .done
        }
    }

    /// 自分が書いたファイルだけを消し、空になった日付のフォルダも片付ける。
    func remove(_ path: String) throws -> Outcome {
        let file = url(path)
        guard SyncDocuments.isSafePath(path), isInside(file) else { return .foreign }
        guard exists(path) else { return .done }
        let outcome = try coordinate(file, options: .forDeleting) { actual in
            if let refusal = refusal(actual, path: path) { return refusal }
            if FileManager.default.fileExists(atPath: actual.path) { try FileManager.default.removeItem(at: actual) }
            return .done
        }
        removeEmptyFolders(above: path)
        return outcome
    }

    private func removeEmptyFolders(above path: String) {
        var parts = path.split(separator: "/").dropLast()
        while !parts.isEmpty {
            let folder = url(parts.joined(separator: "/"))
            // rmdir は空でなければ失敗する (確認と削除の間に届いたファイルを巻き込まない)
            guard rmdir(folder.path) == 0 else { return }
            parts = parts.dropLast()
        }
    }
}
