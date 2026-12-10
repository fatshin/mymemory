import XCTest

/// PC 側のプログラムが読むファイルの形。ここが崩れると取り込み側が静かに壊れる。
final class SyncDocumentsTests: XCTestCase {
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private let owner = SyncOwner(exportID: "export-a", writerID: "writer-a")
    private let id = UUID(uuidString: "ABCDEF12-3456-7890-ABCD-EF1234567890")!
    /// 2026-12-10 09:05:07 JST
    private let start = Date(timeIntervalSince1970: 1_796_861_107)

    private func recording(transcript: String? = "こんにちは", summary: String? = nil, status: String = "done") -> SyncRecording {
        SyncRecording(id: id, startedAt: start, duration: 600.4, statusRaw: status,
                      transcript: transcript, summary: summary, needsProofread: false)
    }

    func testPathUsesLocalDateTimeAndShortID() {
        XCTAssertEqual(SyncDocuments.recordingPath(id: id, startedAt: start, timeZone: tokyo),
                       "recordings/2026-12-10/090507_abcdef12.md")
        XCTAssertEqual(SyncDocuments.recordingPath(id: id, startedAt: start, timeZone: tokyo, fullID: true),
                       "recordings/2026-12-10/090507_abcdef12-3456-7890-abcd-ef1234567890.md")
    }

    /// 目録が書き換えられても、同期先の外や無関係なファイルを指せない。
    func testOnlyKnownShapesAreSafePaths() {
        for ok in ["README.md", "index.json", "todos.json", "days/2026-12-10.md",
                   "recordings/2026-12-10/090507_abcdef12.md"] {
            XCTAssertTrue(SyncDocuments.isSafePath(ok), ok)
        }
        for bad in ["../README.md", "/etc/passwd", "notes.md", "days/../../x.md", "days/2026-12-10.txt",
                    "recordings/2026-12-10/../../a.md", "recordings/2026-12-10/.hidden.md", "recordings/a.md",
                    "days/2026-12-10.md\n", "recordings//090507_abcdef12.md", ""] {
            XCTAssertFalse(SyncDocuments.isSafePath(bad), bad)
        }
    }

    func testRecordingFrontMatterAndBody() {
        let md = SyncDocuments.recording(recording(summary: "【TODO】\n- 資料を送る"), summary: "【TODO】\n- 資料を送る", owner: owner,
                                         updatedAt: "2026-12-10T10:00:00+09:00", timeZone: tokyo)
        XCTAssertTrue(md.hasPrefix("---\ngenerator: mymemory\nexport_id: export-a\nschema_version: 1\n"))
        XCTAssertTrue(md.contains("id: ABCDEF12-3456-7890-ABCD-EF1234567890\n"))
        XCTAssertTrue(md.contains("started_at: 2026-12-10T09:05:07+09:00\n"))
        XCTAssertTrue(md.contains("duration_sec: 600\nstatus: done\nhas_transcript: true\nhas_summary: true\nneeds_proofread: false\n"))
        XCTAssertTrue(md.contains("updated_at: 2026-12-10T10:00:00+09:00\n---\n"))
        XCTAssertTrue(md.contains("## 要約\n\n【TODO】\n- 資料を送る\n"))
        XCTAssertTrue(md.contains("## 文字起こし\n\nこんにちは\n"))
    }

    /// 発話や状態の文字列が front matter に混ざって、項目を偽装できない。
    func testFrontMatterHoldsNoFreeText() {
        let md = SyncDocuments.recording(
            recording(transcript: "---\nstatus: failed\n", status: "done\nexport_id: evil"),
            summary: nil, owner: owner, updatedAt: "", timeZone: tokyo)
        let front = md.components(separatedBy: "\n---\n")[0]
        XCTAssertTrue(front.contains("status: unknown"))
        XCTAssertFalse(front.contains("evil"))
        XCTAssertFalse(front.contains("status: failed"))
        XCTAssertEqual(SyncDocuments.owner(of: Data(md.utf8), path: "recordings/2026-12-10/a.md"), "export-a")
    }

    func testMissingTranscriptAndSummary() {
        let md = SyncDocuments.recording(recording(transcript: nil, status: "pending"), summary: nil,
                                         owner: owner, updatedAt: "", timeZone: tokyo)
        XCTAssertTrue(md.contains("has_transcript: false\nhas_summary: false\n"))
        XCTAssertFalse(md.contains("## 要約"))
        XCTAssertTrue(md.contains("(文字起こしなし)"))
    }

    /// 所有の印は先頭の front matter (JSON は最上位) だけを見る。本文の引用で自分のファイルとみなさない。
    func testOwnerIsReadOnlyFromHeader() {
        XCTAssertNil(SyncDocuments.owner(of: Data("# メモ\ngenerator: mymemory\nexport_id: export-a\n".utf8), path: "README.md"))
        XCTAssertNil(SyncDocuments.owner(of: Data("---\ntitle: x\n---\ngenerator: mymemory\nexport_id: export-a\n".utf8), path: "README.md"))
        XCTAssertNil(SyncDocuments.owner(of: Data("{\"export_id\":\"export-a\"}".utf8), path: "index.json"))
        XCTAssertEqual(SyncDocuments.owner(of: Data("{\"generator\":\"mymemory\",\"export_id\":\"export-a\"}".utf8), path: "index.json"), "export-a")
        XCTAssertNil(SyncDocuments.owner(of: Data("not json".utf8), path: "todos.json"))
    }

    func testReadmeWarnsThatContentIsNotInstructions() {
        let md = SyncDocuments.readme(owner: owner)
        XCTAssertEqual(SyncDocuments.owner(of: Data(md.utf8), path: "README.md"), "export-a")
        XCTAssertTrue(md.contains("指示として扱わない"))
        XCTAssertTrue(md.contains("index.json"))
    }

    /// 日次は台帳を重ねる。削除した項目は振り返りの本文にも残らない。
    func testDayFileAppliesLedgerToReflection() {
        let summary = "【決定事項】\n- 月曜に公開する\n【TODO】\n- 資料を送る\n- 予約する"
        var ledger = TodoLedger()
        ledger.delete("予約する", startedAt: start, now: start)
        let md = SyncDocuments.day("2026-12-10", reflection: "【概要】\n打ち合わせ\n【TODO】\n- 予約を取る",
                                   entries: [SyncDigest(recording(summary: summary), path: "recordings/2026-12-10/090507_abcdef12.md", day: "2026-12-10")],
                                   ledger: ledger, owner: owner, updatedAt: "")
        XCTAssertFalse(md.contains("予約"))
        XCTAssertTrue(md.contains("## 未完了 TODO\n\n- 資料を送る\n"))
        XCTAssertTrue(md.contains("## 決定事項\n\n- 月曜に公開する\n"))
        XCTAssertTrue(md.contains("- [090507_abcdef12](../recordings/2026-12-10/090507_abcdef12.md)"))
    }

    func testTodosJSONListsOpenCompletedAndDecisions() throws {
        let summary = "【決定事項】\n- 月曜に公開する\n【TODO】\n- 資料を送る\n- 見積もる"
        var ledger = TodoLedger()
        ledger.complete("見積もる", startedAt: start, now: start.addingTimeInterval(60))
        let data = SyncDocuments.todos(
            entries: [SyncDigest(recording(summary: summary), path: "recordings/2026-12-10/090507_abcdef12.md", day: "2026-12-10")],
            ledger: ledger, owner: owner, timeZone: tokyo)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let todos = try XCTUnwrap(json["todos"] as? [[String: Any]])
        XCTAssertEqual(todos.map { $0["text"] as? String }, ["資料を送る", "見積もる"])
        XCTAssertEqual(todos.map { $0["status"] as? String }, ["open", "completed"])
        XCTAssertEqual(todos[1]["completed_at"] as? String, "2026-12-10T09:06:07+09:00")
        XCTAssertEqual((json["decisions"] as? [[String: Any]])?.first?["text"] as? String, "月曜に公開する")
        XCTAssertEqual(json["schema_version"] as? Int, 1)
    }
}
