import Foundation

/// Watch の録音の状態の変化。Watch が iPhone へ transferUserInfo で送る (届くまで OS が持ち続ける)。
/// 録音していない時間帯と、その理由を iPhone で示すのに使う。
struct RecorderEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// 録音を始めた・再開した。
        case started
        /// 通話・経路の変化・書き込み失敗などで一時停止した (reason に理由)。
        case paused
        /// 利用者が停止ボタンで止めた。
        case stopped
        /// 電池が少ないため止めた。
        case batteryStop
        /// 録音中のままアプリが終了されていた (次に起動したときに気づいて送る。at は最後に動いていた時刻)。
        case terminated
        /// 録音を始められなかった (reason に理由)。
        case startFailed
    }

    let kind: Kind
    let at: Date
    var reason: String?
    /// Watch に残っている未送信の区間の数 (送った時点)。
    var pending: Int?

    static let userInfoKey = "recorderEvent"

    func userInfo() -> [String: Any] {
        guard let data = try? Self.encoder.encode(self) else { return [:] }
        return [Self.userInfoKey: data]
    }

    init(kind: Kind, at: Date, reason: String? = nil, pending: Int? = nil) {
        self.kind = kind
        self.at = at
        self.reason = reason
        self.pending = pending
    }

    init?(userInfo: [String: Any]) {
        guard let data = userInfo[Self.userInfoKey] as? Data,
              let e = try? Self.decoder.decode(RecorderEvent.self, from: data) else { return nil }
        self = e
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}

/// 録音していない時間帯を、届いた録音の区間と Watch の状態の変化から求める (純粋関数。単体テストする)。
enum RecorderTimeline {
    struct Gap: Equatable {
        let start: Date
        let end: Date
        /// 利用者が止めた (問題ではない) か。
        let intentional: Bool
        let reason: String

        var minutes: Int { Int((end.timeIntervalSince(start) / 60).rounded()) }
    }

    /// これより短い空きは示さない (区切りの継ぎ目や転送の遅れ)。
    static let minGapSeconds: TimeInterval = 5 * 60
    /// 最後の録音の後、この時間たっても次が届かなければ「届いていない」とする (区切りは 10 分)。
    static let overdueSeconds: TimeInterval = 25 * 60

    /// - Parameters:
    ///   - chunks: 届いた録音の区間 (開始・終了)。順不同でよい。
    ///   - events: Watch の状態の変化。順不同でよい。
    ///   - from, to: 調べる範囲 (その日の 0 時から、今または翌日 0 時まで)。
    static func gaps(chunks: [(start: Date, end: Date)], events: [RecorderEvent], from: Date, to: Date) -> [Gap] {
        let spans = chunks.filter { $0.end > from && $0.start < to }.sorted { $0.start < $1.start }
        let evs = events.sorted { $0.at < $1.at }
        var out: [Gap] = []

        /// a〜b の空きを、途中で録音を始めた記録で区切って追加する (区切りごとに理由を決める)。
        /// trailing: 最後の録音の後 (次の区間がまだ届いていないだけかもしれないため、最後の区切りは長めに待つ)。
        func emit(_ a: Date, _ b: Date, afterChunk: Bool, trailing: Bool) {
            var segStart = a
            var lookback = afterChunk
            for st in evs where st.kind == .started && st.at > a && st.at < b {
                if st.at.timeIntervalSince(segStart) >= minGapSeconds { out.append(gap(segStart, st.at, evs, lookback: lookback)) }
                segStart = st.at
                lookback = false
            }
            let need = trailing ? overdueSeconds : minGapSeconds
            if b.timeIntervalSince(segStart) >= need { out.append(gap(segStart, b, evs, lookback: lookback)) }
        }
        func firstStart(before limit: Date) -> Date? {
            evs.first { $0.kind == .started && $0.at >= from && $0.at < limit }?.at
        }

        // 前日から録音を続けていたなら 0 時から。そうでなければ、その日に録音を始めた時刻から数える
        var cursor: Date? = evs.last(where: { $0.at < from })?.kind == .started ? from : nil
        var afterChunk = false
        for s in spans {
            if cursor == nil { cursor = firstStart(before: s.start); afterChunk = false }
            if let c = cursor, s.start > c { emit(c, s.start, afterChunk: afterChunk, trailing: false) }
            cursor = max(cursor ?? s.end, s.end)
            afterChunk = true
        }
        if cursor == nil { cursor = firstStart(before: to); afterChunk = false }
        if let c = cursor, to > c { emit(c, to, afterChunk: afterChunk, trailing: true) }
        return out
    }

    static let stoppedReason = "停止ボタンで止めた"

    /// 空きの理由は、空きの中で最初の止まった記録から決める。録音の区間の直後から始まる空きは、
    /// 区間の終わりの 2 分前からの記録も見る (区間を閉じる処理と止まった記録の前後がずれるため)。
    private static func gap(_ start: Date, _ end: Date, _ events: [RecorderEvent], lookback: Bool) -> Gap {
        let from = lookback ? start.addingTimeInterval(-120) : start
        let inside = events.filter { $0.at >= from && $0.at < end && $0.kind != .started }
        guard let e = inside.first else {
            return Gap(start: start, end: end, intentional: false,
                       reason: "録音が届いていない (Watch のアプリが終了された・iPhone と離れている・未送信のまま)")
        }
        switch e.kind {
        case .stopped: return Gap(start: start, end: end, intentional: true, reason: stoppedReason)
        case .batteryStop: return Gap(start: start, end: end, intentional: false, reason: "Watch の電池が少ないため止まった")
        case .terminated: return Gap(start: start, end: end, intentional: false, reason: "Watch のアプリが終了されて止まった (Watch を開くと再開)")
        case .paused: return Gap(start: start, end: end, intentional: false, reason: "一時停止: \(e.reason ?? "理由不明")")
        case .startFailed: return Gap(start: start, end: end, intentional: false, reason: "録音を始められなかった: \(e.reason ?? "理由不明")")
        case .started: return Gap(start: start, end: end, intentional: false, reason: "")
        }
    }
}
