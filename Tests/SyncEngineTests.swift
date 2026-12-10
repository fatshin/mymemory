import XCTest

/// 一時フォルダへの書き出し全体。利用者のファイルを壊さないことと、無駄な再書き込みをしないことを確かめる。
final class SyncEngineTests: XCTestCase {
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let start = Date(timeIntervalSince1970: 1_796_861_107)
    private let id1 = UUID(uuidString: "11111111-0000-0000-0000-000000000000")!
    private let id2 = UUID(uuidString: "22222222-0000-0000-0000-000000000000")!
    private let path1 = "recordings/2026-12-10/090507_11111111.md"
    private let path2 = "recordings/2026-12-10/091507_22222222.md"
    private var root: URL!
    private var manifest = SyncManifest()
    private var now = Date(timeIntervalSince1970: 1_796_900_000)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        manifest = SyncManifest()
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func rec(_ id: UUID, offset: TimeInterval = 0, transcript: String = "本文", summary: String? = nil) -> SyncRecording {
        SyncRecording(id: id, startedAt: start.addingTimeInterval(offset), duration: 600, statusRaw: "done",
                      transcript: transcript, summary: summary, needsProofread: false)
    }

    private var two: [SyncRecording] { [rec(id1), rec(id2, offset: 600)] }

    @discardableResult
    private func run(_ recordings: [SyncRecording], deleted: Set<UUID> = [], owner: SyncOwner = SyncOwner(exportID: "export-a", writerID: "writer-a"),
                     takeover: Bool = false, reflection: String? = nil, ledger: TodoLedger = TodoLedger(),
                     pageSize: Int = 1, failAfter: Int? = nil, cancelled: @escaping () -> Bool = { false }) throws -> SyncReport {
        struct ReadError: Error {}
        let clock = now.addingTimeInterval(1)
        now = clock
        let engine = SyncEngine(root: root, owner: owner, allowTakeover: takeover, ledger: ledger, timeZone: tokyo,
                                reflection: { _ in reflection }, now: { clock }, isCancelled: cancelled)
        var served = 0
        let records = Dictionary(uniqueKeysWithValues: deleted.map { ($0, start.addingTimeInterval($0 == id2 ? 600 : 0)) })
        return try engine.run(manifest: &manifest, deleted: records) { offset in
            if let failAfter, served >= failAfter { throw ReadError() }
            served += 1
            return Array(recordings.dropFirst(offset).prefix(pageSize))
        }
    }

    private func text(_ path: String) -> String? { try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) }
    private func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) }
    private func put(_ path: String, _ body: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(body.utf8).write(to: url)
    }

    func testWritesFullSetAndNoAudio() throws {
        let report = try run(two)
        XCTAssertEqual(report.recordings, 2)
        for p in ["README.md", "index.json", "todos.json", "days/2026-12-10.md", path1, path2] { XCTAssertTrue(exists(p), p) }
        let all = FileManager.default.enumerator(atPath: root.path)!.compactMap { $0 as? String }
        XCTAssertFalse(all.contains { $0.hasSuffix(".m4a") })
        let index = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("index.json"))) as? [String: Any])
        XCTAssertEqual((index["recordings"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual(index["writer_id"] as? String, "writer-a")
        let first = try XCTUnwrap((index["recordings"] as? [[String: Any]])?.first { $0["path"] as? String == path1 })
        XCTAssertEqual(first["sha256"] as? String, SyncDocuments.sha256(try Data(contentsOf: root.appendingPathComponent(path1))))
    }

    /// 同じ内容の 2 回目は何も書かない (iCloud の再転送を起こさない)。
    func testSecondRunWritesNothing() throws {
        try run(two)
        let before = text("index.json")
        let report = try run(two)
        XCTAssertEqual(report.written, 0)
        XCTAssertEqual(text("index.json"), before)
    }

    func testChangeRewritesOnlyAffectedFiles() throws {
        try run(two)
        let untouched = text(path2)
        let report = try run([rec(id1, transcript: "直した本文"), two[1]])
        XCTAssertTrue(text(path1)!.contains("直した本文"))
        XCTAssertEqual(text(path2), untouched)
        XCTAssertEqual(report.written, 2)  // 録音 1 件と index.json
    }

    func testDeletedFileInFolderIsRestored() throws {
        try run(two)
        try FileManager.default.removeItem(at: root.appendingPathComponent(path1))
        try run(two)
        XCTAssertTrue(exists(path1))
    }

    /// 利用者や他のプログラムが置いたファイルは、同じ名前でも上書きしない。
    func testForeignFilesAreNeverOverwritten() throws {
        try put("README.md", "私のメモ\n")
        try put("days/2026-12-10.md", "手書きの日記\n")
        try put("notes/idea.md", "メモ\n")
        let report = try run(two)
        XCTAssertEqual(text("README.md"), "私のメモ\n")
        XCTAssertEqual(text("days/2026-12-10.md"), "手書きの日記\n")
        XCTAssertEqual(text("notes/idea.md"), "メモ\n")
        XCTAssertEqual(report.skipped, 2)
        XCTAssertFalse(text("index.json")!.contains("days/2026-12-10.md"))
    }

    func testRecordingFilesAreRemovedOnlyForExplicitDeletion() throws {
        try run(two)
        try run([two[1]])  // 記録なしに DB から消えても、ファイルは残す
        XCTAssertTrue(exists(path1))
        try run([two[1]], deleted: [id1])
        XCTAssertFalse(exists(path1))
        XCTAssertTrue(exists(path2))
        XCTAssertNil(manifest.files[path1])
    }

    /// 削除の記録がある録音は、DB にまだ残っていても書き出さない。
    func testDeletedIDIsNotExportedAgain() throws {
        try run(two)
        try run(two, deleted: [id1])
        XCTAssertFalse(exists(path1))
        XCTAssertFalse(text("index.json")!.contains(id1.uuidString))
    }

    func testDayFileGoesWithItsLastRecording() throws {
        try run(two)
        try run([], deleted: [id1, id2])
        XCTAssertFalse(exists("days/2026-12-10.md"))
        XCTAssertFalse(exists(path1))
        XCTAssertTrue(exists("README.md"))
    }

    /// 読めないデータベースが空を返しても、一斉に消したり索引を空にしたりしない。
    func testEmptyStoreWithoutDeletionRecordAborts() throws {
        try run(two)
        let index = text("index.json")
        XCTAssertThrowsError(try run([]))
        XCTAssertEqual(text("index.json"), index)
        XCTAssertTrue(exists(path1))
    }

    func testReadFailureLeavesAggregatesUntouched() throws {
        try run(two)
        let index = text("index.json"), day = text("days/2026-12-10.md")
        XCTAssertThrowsError(try run([rec(id1, transcript: "変更"), two[1]], failAfter: 1))
        XCTAssertEqual(text("index.json"), index)
        XCTAssertEqual(text("days/2026-12-10.md"), day)
        XCTAssertTrue(text(path1)!.contains("変更"))
        XCTAssertTrue(exists(path2))
    }

    func testOtherDeviceOwnedFolderIsNotWritten() throws {
        try run(two)
        let before = text("index.json")
        let other = SyncOwner(exportID: "export-a", writerID: "writer-b")
        XCTAssertThrowsError(try run([rec(id1)], owner: other)) { XCTAssertEqual($0 as? SyncError, .otherWriter) }
        XCTAssertThrowsError(try run([rec(id1)], owner: SyncOwner(exportID: "export-b", writerID: "writer-b"))) {
            XCTAssertEqual($0 as? SyncError, .otherWriter)
        }
        XCTAssertEqual(text("index.json"), before)
        try run([rec(id1)], owner: other, takeover: true)
        XCTAssertTrue(text("index.json")!.contains("writer-b"))
    }

    func testFolderInspection() throws {
        let me = SyncOwner(exportID: "export-a", writerID: "writer-a")
        XCTAssertEqual(SyncEngine.inspect(root, owner: me), .free)
        try run(two)
        XCTAssertEqual(SyncEngine.inspect(root, owner: me), .free)
        XCTAssertEqual(SyncEngine.inspect(root, owner: SyncOwner(exportID: "export-b", writerID: "w")), .otherWriter(exportID: "export-a"))
        try put("index.json", "{\"name\":\"someone\"}")
        XCTAssertEqual(SyncEngine.inspect(root, owner: me), .free)  // 無関係な index.json は上書きしないだけ
    }

    /// 同期先の下のフォルダが外を指すリンクでも、外へは書かない。
    func testSymlinkOutOfRootIsRefused() throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("recordings"), withDestinationURL: outside)
        let report = try run(two)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
        XCTAssertEqual(report.skipped, 2)
    }

    func testPathStaysWhenTimeZoneChanges() throws {
        try run(two)
        let engine = SyncEngine(root: root, owner: SyncOwner(exportID: "export-a", writerID: "writer-a"), allowTakeover: false,
                                ledger: TodoLedger(), timeZone: TimeZone(identifier: "America/New_York")!,
                                reflection: { _ in nil }, now: { Date() }, isCancelled: { false })
        _ = try engine.run(manifest: &manifest, deleted: [:]) { Array(self.two.dropFirst($0)) }
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("recordings").path)
        XCTAssertEqual(files.filter { $0.hasSuffix(".md") }.count, 2)
    }

    func testCancellationStopsBeforeWriting() throws {
        XCTAssertThrowsError(try run(two, cancelled: { true })) { XCTAssertEqual($0 as? SyncError, .cancelled) }
        XCTAssertFalse(exists("index.json"))
    }

    /// 目録を失っても (フォルダの切り替え、書き込み直後の強制終了)、削除した録音のファイルは消える。
    func testDeletionRemovesFileEvenWithoutManifest() throws {
        try run(two)
        manifest = SyncManifest()
        try run([two[1]], deleted: [id1])
        XCTAssertFalse(exists(path1))
        XCTAssertTrue(exists(path2))
        manifest = SyncManifest()
        try run([], deleted: [id1, id2])
        XCTAssertFalse(exists(path2))
        XCTAssertFalse(exists("days/2026-12-10.md"))
    }

    /// 消去は自分が書いた管理対象だけ。
    func testEraseRemovesOnlyManagedFiles() throws {
        try run(two)
        try put("notes/idea.md", "メモ\n")
        try put("todos.json", "{\"mine\":true}")
        let removed = SyncEngine.erase(root: root, owner: SyncOwner(exportID: "export-a", writerID: "writer-a"), manifest: &manifest)
        XCTAssertEqual(removed, 5)
        XCTAssertTrue(exists("notes/idea.md"))
        XCTAssertTrue(exists("todos.json"))
        XCTAssertFalse(exists(path1))
        XCTAssertFalse(exists("recordings"))
        XCTAssertTrue(manifest.files.isEmpty)
    }
}
