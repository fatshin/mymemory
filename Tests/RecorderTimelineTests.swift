import XCTest

final class RecorderTimelineTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)  // 基準の時刻
    private func t(_ minutes: Double) -> Date { day.addingTimeInterval(minutes * 60) }
    private func chunk(_ from: Double, _ to: Double) -> (start: Date, end: Date) { (t(from), t(to)) }

    /// 録音の間の空きは、その中の止まった記録の理由で示す。区切りの継ぎ目の短い空きは示さない。
    func testGapReasonFromEvents() {
        let chunks = [chunk(0, 10), chunk(10.5, 20.5), chunk(80, 90)]
        let events = [RecorderEvent(kind: .started, at: t(0)), RecorderEvent(kind: .paused, at: t(20.6), reason: "通話などで録音が中断されました")]
        let gaps = RecorderTimeline.gaps(chunks: chunks, events: events, from: t(0), to: t(95))
        XCTAssertEqual(gaps.count, 1)
        XCTAssertEqual(gaps[0].minutes, 60)
        XCTAssertFalse(gaps[0].intentional)
        XCTAssertTrue(gaps[0].reason.contains("通話"))
    }

    /// 停止ボタンで止めた空きは問題ではないとして示す。記録が無い空きは「届いていない」。
    func testIntentionalAndUnknownGaps() {
        let chunks = [chunk(0, 10), chunk(60, 70), chunk(120, 130)]
        let events = [RecorderEvent(kind: .stopped, at: t(10)), RecorderEvent(kind: .started, at: t(60))]
        let gaps = RecorderTimeline.gaps(chunks: chunks, events: events, from: t(0), to: t(135))
        XCTAssertEqual(gaps.map(\.intentional), [true, false])
        XCTAssertTrue(gaps[1].reason.contains("届いていない"))
    }

    /// アプリが終了されたまま次が届かない: 最後の録音から今までを、終了の記録の理由で示す。
    /// 最後の録音から 25 分たつまでは示さない (区切りは 10 分)。
    func testTrailingGapAfterTermination() {
        let chunks = [chunk(0, 10)]
        let events = [RecorderEvent(kind: .started, at: t(0)), RecorderEvent(kind: .terminated, at: t(12))]
        XCTAssertTrue(RecorderTimeline.gaps(chunks: chunks, events: [], from: t(0), to: t(30)).isEmpty)
        let gaps = RecorderTimeline.gaps(chunks: chunks, events: events, from: t(0), to: t(100))
        XCTAssertEqual(gaps.count, 1)
        XCTAssertTrue(gaps[0].reason.contains("終了"))
    }

    /// 前日から録音を続けていた日は 0 時からの空きも数える。続けていなければ、最初の録音の前は数えない。
    func testStartOfDay() {
        let chunks = [chunk(120, 130)]
        let carried = RecorderTimeline.gaps(chunks: chunks, events: [RecorderEvent(kind: .started, at: t(-30))], from: t(0), to: t(135))
        XCTAssertEqual(carried.first?.start, t(0))
        let fresh = RecorderTimeline.gaps(chunks: chunks, events: [RecorderEvent(kind: .stopped, at: t(-30))], from: t(0), to: t(135))
        XCTAssertTrue(fresh.isEmpty)
    }

    /// Watch から送る形 (userInfo) で往復できる。
    func testUserInfoRoundTrip() {
        let e = RecorderEvent(kind: .paused, at: Date(timeIntervalSince1970: 1_800_000_123), reason: "経路", pending: 2)
        XCTAssertEqual(RecorderEvent(userInfo: e.userInfo()), e)
        XCTAssertNil(RecorderEvent(userInfo: ["x": 1]))
    }
}

final class RecorderTimelineSplitTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)
    private func t(_ minutes: Double) -> Date { day.addingTimeInterval(minutes * 60) }

    /// 止めた後に再開し、その録音がアプリの終了で届かなかった: 止めた間と、再開後の欠落を分けて示す。
    func testGapSplitAtRestart() {
        let chunks = [(start: t(0), end: t(10)), (start: t(200), end: t(210))]
        let events = [RecorderEvent(kind: .stopped, at: t(10)), RecorderEvent(kind: .started, at: t(60)),
                      RecorderEvent(kind: .terminated, at: t(65))]
        let gaps = RecorderTimeline.gaps(chunks: chunks, events: events, from: t(0), to: t(215))
        XCTAssertEqual(gaps.map(\.intentional), [true, false])
        XCTAssertEqual(gaps[1].start, t(60))
        XCTAssertTrue(gaps[1].reason.contains("終了"))
    }

    /// その日に始めた録音が 1 件も届かずに止まった: 始めた時刻からの空きを示す。
    func testGapBeforeFirstChunkOfDay() {
        let events = [RecorderEvent(kind: .started, at: t(480)), RecorderEvent(kind: .terminated, at: t(485))]
        let gaps = RecorderTimeline.gaps(chunks: [(start: t(720), end: t(730))], events: events, from: t(0), to: t(735))
        XCTAssertEqual(gaps.first?.start, t(480))
        XCTAssertTrue(gaps.first?.reason.contains("終了") ?? false)
        let none = RecorderTimeline.gaps(chunks: [], events: events, from: t(0), to: t(600))
        XCTAssertEqual(none.count, 1)
    }
}
