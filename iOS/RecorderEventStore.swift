import Foundation
import UserNotifications

/// Watch から届いた録音の状態の変化を保存し、録音が届かなくなったら知らせる。
@MainActor
final class RecorderEventStore: ObservableObject {
    static let shared = RecorderEventStore()

    @Published private(set) var events: [RecorderEvent] = []
    /// これまでに届いた録音の終わりで、いちばん遅い時刻 (遅れて届いた古い区間で通知を早めないため)。
    private var latestChunkEnd: Date?
    /// 経路の変化が続いても膨らまないよう、件数の上限も設ける。
    private static let maxEvents = 3_000

    /// 30 日より古い記録は捨てる (録音の一覧の表示に使う範囲で足りる)。
    private static let keepSeconds: TimeInterval = 30 * 24 * 3600
    /// 最後の録音の終わりから、この時間たっても次が届かなければ iPhone で知らせる。
    /// Watch 自身も 25 分で知らせる。Watch の通知を見逃したときのための 2 段目。
    static let silentNoticeSeconds: TimeInterval = 45 * 60
    private static let silentNoticeID = "watch.silent"

    private static var fileURL: URL { URL.documentsDirectory.appendingPathComponent("RecorderEvents.json") }

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let saved = try? JSONDecoder().decode([RecorderEvent].self, from: data) {
            events = saved
        }
    }

    var last: RecorderEvent? { events.max { $0.at < $1.at } }

    /// 利用者が止めた・電池で止まったあとは、届かなくても知らせない。
    private var stoppedOnPurpose: Bool {
        guard let k = last?.kind else { return false }
        return k == .stopped || k == .batteryStop
    }

    func append(_ e: RecorderEvent, now: Date = Date()) {
        guard !events.contains(e) else { return }
        events = Array((events + [e]).filter { now.timeIntervalSince($0.at) < Self.keepSeconds }
            .sorted { $0.at < $1.at }.suffix(Self.maxEvents))
        save()
        switch e.kind {
        case .stopped, .batteryStop:
            cancelSilentNotice()
        case .terminated, .paused, .startFailed:
            // Watch 側で知らせている。iPhone でも、届いていない時間帯が続けば 2 段目が鳴る
            break
        case .started:
            scheduleSilentNotice(after: e.at)
        }
    }

    /// 録音が届いたたびに呼ぶ。次の録音が届かないまま時間がたったら知らせる (届けば先送りする)。
    func chunkArrived(endingAt end: Date) {
        latestChunkEnd = max(latestChunkEnd ?? end, end)
        guard !stoppedOnPurpose, let latest = latestChunkEnd else { return }
        scheduleSilentNotice(after: latest)
    }

    private func scheduleSilentNotice(after base: Date) {
        // 転送が遅れてまとめて届いたときは、届いた今から数える (遅れだけで鳴らさず、見張りも外さない)
        let due = base.addingTimeInterval(Self.silentNoticeSeconds).timeIntervalSinceNow
        let wait = due > 60 ? due : Self.silentNoticeSeconds
        let content = UNMutableNotificationContent()
        content.title = "Watch の録音が届いていません"
        content.body = "\(Int(Self.silentNoticeSeconds / 60))分以上、新しい録音が届いていません。Watch のアプリを開いて録音中か確かめてください"
        content.sound = .default
        let request = UNNotificationRequest(identifier: Self.silentNoticeID, content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false))
        UNUserNotificationCenter.current().add(request)
    }

    private func cancelSilentNotice() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.silentNoticeID])
    }

    /// アプリを開いている間も通知を出す (止まった知らせを見逃さない)。
    static let presenter = NotificationPresenter()

    /// 通知の許可を求める (初回だけ表示される)。
    static func requestAuthorization() {
        UNUserNotificationCenter.current().delegate = presenter
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: Self.fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// 書き出し用 (改善用データ)。
    var exportData: Data? { try? JSONEncoder().encode(events) }
}

/// アプリが前面にあるときも、通知をバナーと音で出す。
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
