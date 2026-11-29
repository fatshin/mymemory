import Foundation

/// 改善用データ (実際の録音で要約・声の切り分けを直すための記録) の型と計算。
/// 端末内にだけ保存し、利用者が書き出したときだけ外へ出る。UIKit・SwiftData に依存させず単体テストする。
enum Feedback {
    /// 文字起こしの 1 区切り (認識結果の 1 文) と、その区間の音量。
    struct Piece: Codable, Equatable, Sendable {
        let text: String
        /// 録音の先頭からの秒数。
        let start: Double
        let end: Double
        /// 区間の RMS (dBFS)。小さい声の持ち上げ前の、元の音量。測れなければ nil。
        var rmsDB: Double?
    }

    /// 区切りごとに利用者が付ける、声の種類。
    enum Voice: String, Codable, CaseIterable, Sendable {
        case me
        case other
        case media
        case noise

        var label: String {
            switch self {
            case .me: return "自分"
            case .other: return "他人"
            case .media: return "動画・テレビ"
            case .noise: return "雑音・誤認識"
            }
        }
    }

    /// 1 本の録音についての記録。
    struct Case: Codable, Equatable {
        let recordingID: UUID
        var startedAt: Date
        /// 「要約がおかしい」と印を付けた時刻 (付けていなければ nil)。
        var flaggedAt: Date?
        var note: String = ""
        /// 印を付けた時点の要約と文字起こし (後で要約し直されても、何がおかしかったかを残す)。
        var summaryAtFlag: String?
        var transcriptAtFlag: String?
        /// 印を付けた時点の要約の指示 (既定から書き換えていればその文)。
        var summaryPrompt: String?
        var summaryExtra: String?
        /// 区切りの番号 (Piece の並び、JSON で読みやすいよう文字列) ごとの声の種類。
        var voices: [String: Voice] = [:]

        func voice(at index: Int) -> Voice? { voices[String(index)] }
        mutating func setVoice(_ v: Voice?, at index: Int) { voices[String(index)] = v }

        var isEmpty: Bool { flaggedAt == nil && voices.isEmpty && note.isEmpty }
    }

    /// 振り返りの項目を直した記録 (直す前と後)。
    struct ReflectionEdit: Codable, Equatable {
        let day: String
        let editedAt: Date
        let before: String
        let after: String
    }

    /// 区間ごとの RMS (dBFS) を、元の音量で測る。samples は持ち上げ後の音声、gain はその倍率。
    /// 区間が音声の範囲外、または短すぎる (100 サンプル未満) ときは nil。
    static func withLevels(_ pieces: [Piece], samples: [Float], gain: Float, sampleRate: Double = 16_000) -> [Piece] {
        let g = max(gain, 1e-6)
        return pieces.map { p in
            var out = p
            guard p.start.isFinite, p.end.isFinite else { out.rmsDB = nil; return out }
            let from = max(0, Int(max(0, p.start) * sampleRate))
            let to = min(samples.count, Int(min(max(0, p.end), Double(samples.count) / sampleRate) * sampleRate))
            guard to - from >= 100 else { out.rmsDB = nil; return out }
            var sum: Double = 0
            for i in from..<to {
                let v = Double(samples[i] / g)
                sum += v * v
            }
            let rms = (sum / Double(to - from)).squareRoot()
            out.rmsDB = rms > 0 ? (20 * log10(rms) * 10).rounded() / 10 : -120
            return out
        }
    }

    // MARK: 声の近さの手がかり

    /// 録音でよく出る大きな声 (区間の音量の上位 1 割) から、この差以内を「近い声」とみなす。
    /// Watch は手首にあるため、本人の声がいちばん大きく入りやすい。初期値。実際の録音の印で見直す。
    static let nearMarginDB: Double = 8
    /// これより小さい声は、録音の中で大きいほうでも [近] にしない (本人のいないテレビだけの録音を [近] にしない)。初期値。
    static let nearFloorDB: Double = -35
    /// 区間の音量の幅がこれより狭い録音は、近さで見分けられないため印を付けない。
    static let minSpreadDB: Double = 6
    /// 印を付けるのに必要な、音量の分かる区切りの数。
    static let minLeveledPieces = 3

    /// 文字起こしの各行の頭に、声の近さの目安「[近]」「[遠]」を付ける (要約するモデルに渡す入力)。
    /// 区切り (pieces) は認識結果そのもので、文字起こしは定型文の除去・繰り返しの圧縮・校正を経ているため、
    /// 前から順に、文字の重なりがいちばん大きい区切りを探して対応づける。対応がつかない行には付けない。
    /// 音量の情報が足りない・幅が狭いときは nil (元の文字起こしをそのまま使う)。
    static func annotate(transcript: String, pieces: [Piece]) -> String? {
        let levels = pieces.compactMap(\.rmsDB)
        guard levels.count >= minLeveledPieces else { return nil }
        let sorted = levels.sorted()
        let loud = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        let quiet = sorted[Int(Double(sorted.count) * 0.1)]
        guard loud - quiet >= minSpreadDB else { return nil }

        var next = 0
        var marked = 0
        var textLines = 0
        let lines = transcript.components(separatedBy: "\n").map { line -> String in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return line }
            textLines += 1
            // 直前に対応づけた区切りと同じ文の繰り返し (文字起こしでは 1 行にまとめてある) を飛ばす
            if next > 0 { while next < pieces.count, pieces[next].text == pieces[next - 1].text { next += 1 } }
            guard next < pieces.count else { return line }
            // 先の 8 区切りまでで、いちばん文字が重なるものを探す (除去・圧縮で区切りが飛ぶため)
            var best: (index: Int, score: Double)?
            for j in next..<min(pieces.count, next + 8) {
                let score = overlap(t, pieces[j].text)
                if score > (best?.score ?? 0.4) { best = (j, score) }
            }
            guard let b = best else { return line }
            next = b.index + 1
            guard let db = pieces[b.index].rmsDB else { return line }
            marked += 1
            return (db >= loud - nearMarginDB && db >= nearFloorDB ? "[近] " : "[遠] ") + line
        }
        // 半分以上の行に付けられないときは使わない (一部だけ印の付いた入力は、印の無い行の判断を誤らせる)
        return marked > 0 && marked * 2 >= textLines ? lines.joined(separator: "\n") : nil
    }

    /// 2 つの文の文字 2-gram の重なり (短いほうの文に対する割合)。校正で数文字変わっても対応づけられる。
    static func overlap(_ a: String, _ b: String) -> Double {
        func grams(_ s: String) -> [String] {
            let c = Array(s.filter { !$0.isWhitespace && !"、。,.!?！？".contains($0) })
            guard c.count >= 2 else { return c.map(String.init) }
            return (0..<(c.count - 1)).map { String(c[$0...$0 + 1]) }
        }
        let ga = grams(a), gb = grams(b)
        guard !ga.isEmpty, !gb.isEmpty else { return 0 }
        var pool: [String: Int] = [:]
        for g in gb { pool[g, default: 0] += 1 }
        var hit = 0
        for g in ga where (pool[g] ?? 0) > 0 {
            hit += 1
            pool[g]! -= 1
        }
        return Double(hit) / Double(min(ga.count, gb.count))
    }

    /// モデルが入力の印 ([近] [遠]) を要約へ写してしまったときに外す。
    static func strippingVoiceMarks(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[(近|遠)\]\s?"#, with: "", options: .regularExpression)
    }
}
