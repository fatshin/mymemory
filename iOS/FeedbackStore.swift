import Foundation

/// 改善用データの保存先 (Documents/Feedback)。録音と同じ保護 (初回ロック解除後) をかける。
/// - Segments/<録音ID>.json: 文字起こしの区切りと音量 (文字起こしのたびに作り直す)
/// - Cases/<録音ID>.json: 「要約がおかしい」の印・メモ・声の種類
/// - reflection-edits.jsonl: 振り返りを直した記録
enum FeedbackStore {
    private static var root: URL {
        let d = URL.documentsDirectory.appendingPathComponent("Feedback", isDirectory: true)
        for sub in ["", "Segments", "Cases"] {
            try? FileManager.default.createDirectory(
                at: d.appendingPathComponent(sub, isDirectory: true), withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        return d
    }

    private static func segmentsURL(_ id: UUID) -> URL { root.appendingPathComponent("Segments/\(id.uuidString).json") }
    private static func caseURL(_ id: UUID) -> URL { root.appendingPathComponent("Cases/\(id.uuidString).json") }
    private static var reflectionEditsURL: URL { root.appendingPathComponent("reflection-edits.jsonl") }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: 区切り

    /// 文字起こし直したら区切りが変わるため、古い声の種類の印も消す (番号が合わなくなるため)。
    static func saveSegments(_ pieces: [Feedback.Piece], for id: UUID) {
        guard let data = try? encoder.encode(pieces) else { return }
        try? data.write(to: segmentsURL(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if var c = loadCase(id), !c.voices.isEmpty {
            c.voices = [:]
            saveCase(c)
        }
    }

    static func segments(for id: UUID) -> [Feedback.Piece] {
        guard let data = try? Data(contentsOf: segmentsURL(id)) else { return [] }
        return (try? decoder.decode([Feedback.Piece].self, from: data)) ?? []
    }

    // MARK: 記録

    static func loadCase(_ id: UUID) -> Feedback.Case? {
        guard let data = try? Data(contentsOf: caseURL(id)) else { return nil }
        return try? decoder.decode(Feedback.Case.self, from: data)
    }

    /// 中身が空になった記録はファイルごと消す (書き出しの対象から外す)。
    static func saveCase(_ c: Feedback.Case) {
        let url = caseURL(c.recordingID)
        if c.isEmpty { try? FileManager.default.removeItem(at: url); return }
        guard let data = try? encoder.encode(c) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// 録音を消したら、その録音の改善用データも消す。
    static func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: segmentsURL(id))
        try? FileManager.default.removeItem(at: caseURL(id))
    }

    static func logReflectionEdit(_ edit: Feedback.ReflectionEdit) {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? e.encode(edit) else { return }
        line.append(0x0A)
        let url = reflectionEditsURL
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        } else {
            try? line.write(to: url, options: [.completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    /// 書き出す記録 (印・メモ・声の種類のどれかがある録音) の録音 ID。
    static var caseIDs: Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Cases").path)) ?? []
        return Set(names.filter { $0.hasSuffix(".json") }.compactMap { UUID(uuidString: String($0.dropLast(5))) })
    }

    static var hasReflectionEdits: Bool { FileManager.default.fileExists(atPath: reflectionEditsURL.path) }

    // MARK: 書き出し

    struct ExportItem {
        let id: UUID
        let startedAt: Date
        let duration: Double
        let transcript: String?
        let rawTranscript: String?
        let summary: String?
        let audio: URL?
    }

    /// 記録のある録音を 1 つの zip にまとめる。返した URL は一時ファイル (書き出し画面を離れるとき・次の書き出しで消す)。
    /// - Parameters:
    ///   - items: 記録のある録音 (呼び出し側が SwiftData から集める)
    ///   - includeAudio: 音声ファイルも入れるか
    ///   - extra: 書き出し時点の指示・台帳など、全体にかかわる JSON (ファイル名 → 中身)
    static func export(_ items: [ExportItem], includeAudio: Bool, extra: [String: Data]) throws -> URL {
        let fm = FileManager.default
        // 前回の書き出しの残り (会話と音声を含む) を消してから作る
        for name in (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path)) ?? []
        where name.hasPrefix("mymemory-feedback-") || name.hasPrefix("feedback-export-") {
            try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name))
        }
        let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withFullDate, .withTime])
            .replacingOccurrences(of: ":", with: "")
        let work = fm.temporaryDirectory.appendingPathComponent("feedback-export-\(UUID().uuidString)", isDirectory: true)
        let dir = work.appendingPathComponent("mymemory-feedback-\(stamp)", isDirectory: true)
        try fm.createDirectory(at: dir.appendingPathComponent("cases"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        for item in items {
            let d = dir.appendingPathComponent("cases/\(item.id.uuidString)", isDirectory: true)
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            let meta: [String: Any] = [
                "id": item.id.uuidString,
                "startedAt": ISO8601DateFormatter().string(from: item.startedAt),
                "duration": item.duration,
            ]
            try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
                .write(to: d.appendingPathComponent("recording.json"))
            if let c = loadCase(item.id) { try encoder.encode(c).write(to: d.appendingPathComponent("case.json")) }
            try encoder.encode(segments(for: item.id)).write(to: d.appendingPathComponent("segments.json"))
            if let t = item.transcript { try Data(t.utf8).write(to: d.appendingPathComponent("transcript.txt")) }
            if let t = item.rawTranscript { try Data(t.utf8).write(to: d.appendingPathComponent("transcript-raw.txt")) }
            if let s = item.summary { try Data(s.utf8).write(to: d.appendingPathComponent("summary.txt")) }
            if includeAudio, let a = item.audio, fm.fileExists(atPath: a.path) {
                try fm.copyItem(at: a, to: d.appendingPathComponent("audio." + (a.pathExtension.isEmpty ? "m4a" : a.pathExtension)))
            }
        }
        if fm.fileExists(atPath: reflectionEditsURL.path) {
            try fm.copyItem(at: reflectionEditsURL, to: dir.appendingPathComponent("reflection-edits.jsonl"))
        }
        for (name, data) in extra { try data.write(to: dir.appendingPathComponent(name)) }

        // フォルダを zip にする (読み取りの協調で .forUploading を指定すると、OS が zip を作って渡す)
        var zipError: NSError?
        var result: Result<URL, Error> = .failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &zipError) { zipped in
            let out = fm.temporaryDirectory.appendingPathComponent(dir.lastPathComponent + ".zip")
            try? fm.removeItem(at: out)
            do {
                try fm.copyItem(at: zipped, to: out)
                result = .success(out)
            } catch {
                result = .failure(error)
            }
        }
        if let zipError { throw zipError }
        return try result.get()
    }
}

extension Recording {
    /// 要約に渡す文字起こし。区切りの音量が分かれば、行頭に声の近さの目安 ([近] [遠]) を付ける。
    /// 録音が変わったかの比較には、印の無い transcript を使うこと。
    var summaryInput: String? {
        guard let t = transcript else { return nil }
        return Feedback.annotate(transcript: t, pieces: FeedbackStore.segments(for: id)) ?? t
    }
}
