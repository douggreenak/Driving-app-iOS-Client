import Foundation
import Observation
import SwiftUI
import WatchConnectivity

/// Resolves a payer group's `colorName` (sent from the phone — see `PayerGroup.colorPresets` in the
/// app target) to a `Color`. The watch has no `PayerGroup` model of its own, so this small mirrored
/// lookup table is the only place that name set needs to stay in sync between targets.
enum WatchPayerColor {
    private static let presets: [String: Color] = [
        "blue": .blue, "green": .green, "orange": .orange, "purple": .purple,
        "pink": .pink, "teal": .teal, "red": .red, "yellow": .yellow, "indigo": .indigo,
    ]
    static func color(for name: String) -> Color { presets[name] ?? .blue }
}

/// Mirror of the phone's `WatchSyncPayload`. Keep the field names identical on both sides.
struct WatchSyncPayload: Codable {
    /// A payer group's resolved display attributes + cost, as sent from the phone — the watch has no
    /// `PayerGroup` store of its own, so it always renders from these already-resolved strings.
    struct PayerStat: Codable, Identifiable {
        var key: String
        var name: String
        var iconName: String
        var colorName: String
        var cost: Double
        var id: String { key }
    }
    struct Drive: Codable, Identifiable {
        var id: String
        var title: String
        var departure: Date
        var endName: String
        var payerKey: String
        var payerName: String
        var payerIconName: String
        var payerColorName: String
    }
    struct Stats: Codable {
        var totalMiles: Double
        var totalDrives: Int
        var totalGallons: Double
        var totalSeconds: Int
        var topSpeed: Double
        var payerStats: [PayerStat]
        var onTimePercent: Double
        var scheduledCount: Int
    }
    struct Live: Codable {
        var tripName: String
        var milesTraveled: Double
        var currentSpeed: Double
        var elapsedSeconds: Int
        var eta: Date?
        var delaySeconds: Int?
        var progress: Double?
        var legText: String?
        var isPaused: Bool
        var canAdvanceLeg: Bool
        var remainingMiles: Double? = nil
        var legRemainingMiles: Double? = nil
        var legEta: Date? = nil
        var nextTurn: String? = nil
        var nextTurnMeters: Double? = nil
        var destinationName: String? = nil
        var maxSpeed: Double? = nil
        var isStopped: Bool? = nil
        var sentAt: Date? = nil
        var avgSpeed: Double? = nil
        var gallonsUsed: Double? = nil
        /// When the drive started, so the watch can tick elapsed time itself between frames.
        var startDate: Date? = nil

        private enum CodingKeys: String, CodingKey {
            case tripName, milesTraveled, currentSpeed, elapsedSeconds, eta, delaySeconds
            case progress, legText, isPaused, canAdvanceLeg
            case remainingMiles, legRemainingMiles, legEta
            case nextTurn, nextTurnMeters, destinationName, maxSpeed, isStopped, sentAt
            case avgSpeed, gallonsUsed, startDate
        }
    }
    var drives: [Drive]
    var stats: Stats
}

extension WatchSyncPayload.Live {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tripName = try values.decodeIfPresent(String.self, forKey: .tripName) ?? "Drive"
        milesTraveled = try values.decodeIfPresent(Double.self, forKey: .milesTraveled) ?? 0
        currentSpeed = try values.decodeIfPresent(Double.self, forKey: .currentSpeed) ?? 0
        elapsedSeconds = try values.decodeIfPresent(Int.self, forKey: .elapsedSeconds) ?? 0
        eta = try values.decodeIfPresent(Date.self, forKey: .eta)
        delaySeconds = try values.decodeIfPresent(Int.self, forKey: .delaySeconds)
        progress = try values.decodeIfPresent(Double.self, forKey: .progress)
        legText = try values.decodeIfPresent(String.self, forKey: .legText)
        isPaused = try values.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        canAdvanceLeg = try values.decodeIfPresent(Bool.self, forKey: .canAdvanceLeg) ?? false
        remainingMiles = try values.decodeIfPresent(Double.self, forKey: .remainingMiles)
        legRemainingMiles = try values.decodeIfPresent(Double.self, forKey: .legRemainingMiles)
        legEta = try values.decodeIfPresent(Date.self, forKey: .legEta)
        nextTurn = try values.decodeIfPresent(String.self, forKey: .nextTurn)
        nextTurnMeters = try values.decodeIfPresent(Double.self, forKey: .nextTurnMeters)
        destinationName = try values.decodeIfPresent(String.self, forKey: .destinationName)
        maxSpeed = try values.decodeIfPresent(Double.self, forKey: .maxSpeed)
        isStopped = try values.decodeIfPresent(Bool.self, forKey: .isStopped)
        sentAt = try values.decodeIfPresent(Date.self, forKey: .sentAt)
        avgSpeed = try values.decodeIfPresent(Double.self, forKey: .avgSpeed)
        gallonsUsed = try values.decodeIfPresent(Double.self, forKey: .gallonsUsed)
        startDate = try values.decodeIfPresent(Date.self, forKey: .startDate)
    }
}

/// Watch half of the link: receives the mirrored drives + stats from the phone and sends "start
/// this drive" requests back.
@MainActor
@Observable
final class WatchConnectivityManager: NSObject, WCSessionDelegate {
    static let shared = WatchConnectivityManager()

    var payload: WatchSyncPayload?
    /// The drive currently being recorded on the phone, streamed live. Nil when nothing is active.
    var live: WatchSyncPayload.Live?
    /// When the last live frame arrived (watch clock), for the staleness logic below.
    private(set) var lastLiveAt: Date?
    /// Set when a control tap couldn't reach the phone; cleared on the next successful send.
    var lastSendError: String?
    /// When drives/stats last arrived from the phone.
    private(set) var lastSyncAt: Date?

    /// No frame for this long → the live screen says "Reconnecting…".
    static let staleAfter: TimeInterval = 20
    /// No frame for this long → the drive is treated as over (the phone died without sending the
    /// terminator) and the watch goes back to Up Next instead of showing dead controls forever.
    static let deadAfter: TimeInterval = 3 * 60

    /// Parked at a stop, the phone runs at low power and frames can be far apart; the drive isn't over.
    static let parkedDeadAfter: TimeInterval = 4 * 3600

    private var staleTimer: Timer?

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        staleTimer?.invalidate()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.expireIfDead() }
        }
        RunLoop.main.add(t, forMode: .common)
        staleTimer = t
    }

    /// True once no frame has arrived for `staleAfter`.
    var liveIsStale: Bool {
        guard live != nil, let at = lastLiveAt else { return false }
        return Date().timeIntervalSince(at) > Self.staleAfter
    }

    private func expireIfDead() {
        guard let live, let at = lastLiveAt,
              Date().timeIntervalSince(at) > (live.isPaused ? Self.parkedDeadAfter : Self.deadAfter) else { return }
        self.live = nil
    }

    /// Ask the phone to start a scheduled drive by its id.
    /// Both queued actions carry when they were tapped (and "End" which drive was on screen), so one
    /// delivered hours later can't start or end the wrong drive.
    func startDrive(id: String) {
        send(["action": "start", "id": id, "sentAt": Date().timeIntervalSince1970], queueIfNeeded: true)
    }
    /// Live-drive controls. "End" is the one whose loss is costly (the drive keeps recording), so it
    /// is queued too when the phone can't be reached right now.
    func endDrive() {
        var message: [String: Any] = ["action": "end", "sentAt": Date().timeIntervalSince1970]
        if let start = live?.startDate { message["driveStart"] = start.timeIntervalSince1970 }
        send(message, queueIfNeeded: true)
    }
    func arriveAtStop() { send(["action": "arrive"]) }
    /// Ask the phone for the latest drives/stats/live frame right now (on launch, on foreground and
    /// whenever the phone becomes reachable) instead of waiting for its next scheduled push.
    func requestSync() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isReachable else { return }
        WCSession.default.sendMessage(["action": "hello"], replyHandler: nil, errorHandler: nil)
    }
    func startNextLeg() { send(["action": "nextLeg"]) }

    /// Sends with a reply handler so a dropped message is noticed: on error, fall back to the queued
    /// transfer when allowed and surface a short status for the UI.
    private func send(_ message: [String: Any], queueIfNeeded: Bool = false) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        if session.isReachable {
            session.sendMessage(message, replyHandler: { [weak self] _ in
                Task { @MainActor in self?.lastSendError = nil }
            }, errorHandler: { [weak self] _ in
                Task { @MainActor in
                    if queueIfNeeded { try? session.transferUserInfo(message) }
                    self?.lastSendError = queueIfNeeded ? "iPhone not reachable — will retry" : "Couldn't reach iPhone"
                }
            })
        } else if queueIfNeeded {
            try? session.transferUserInfo(message)
            lastSendError = "iPhone not reachable — will retry"
        } else {
            lastSendError = "Couldn't reach iPhone"
        }
    }

    private func decode(_ context: [String: Any]) {
        guard let data = context["payload"] as? Data,
              let decoded = try? JSONDecoder().decode(WatchSyncPayload.self, from: data) else { return }
        payload = decoded
        lastSyncAt = Date()
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.decode(applicationContext) }
    }
    

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        Task { @MainActor in self.handleLiveMessage(message) }
    }

    /// The phone's `PhoneWatchConnectivity.sendLive` queues the "drive ended" terminator via
    /// `transferUserInfo` when the watch isn't reachable at the moment a drive ends (extremely
    /// common — wrist down, watch app backgrounded) since `sendMessage`'s live frames are fine to
    /// drop but that terminator is the ONLY thing that ever clears `live` below. Without handling the
    /// queued-delivery callback too, a delayed terminator was delivered by the system and silently
    /// ignored, leaving the watch stuck on a frozen "live" drive with dead End/Arrived controls until
    /// the watch app was force-quit.
    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        Task { @MainActor in self.handleLiveMessage(userInfo) }
    }

    private func handleLiveMessage(_ message: [String: Any]) {
        if let data = message["live"] as? Data,
           let decoded = try? JSONDecoder().decode(WatchSyncPayload.Live.self, from: data) {
            live = decoded
            lastLiveAt = Date()
            lastSendError = nil
        } else if message["liveEnded"] != nil {
            live = nil
            lastLiveAt = nil
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        // Pick up whatever context was last delivered while we were asleep.
        let ctx = session.receivedApplicationContext
        Task { @MainActor in self.decode(ctx); self.requestSync() }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        Task { @MainActor in self.requestSync() }
    }
}

#if DEBUG
extension WatchSyncPayload {
    /// Seeded data for headless screenshots of the watch app (see `WATCH_PREVIEW`).
    static var sample: WatchSyncPayload {
        WatchSyncPayload(
            drives: [
                .init(id: "1", title: "Morning Commute", departure: Date().addingTimeInterval(25 * 60),
                      endName: "Apex Engineering", payerKey: "PARENTS", payerName: "Parents",
                      payerIconName: "person.2.fill", payerColorName: "green"),
                .init(id: "2", title: "Gym", departure: Date().addingTimeInterval(3 * 3600),
                      endName: "The Alaska Club", payerKey: "SELF", payerName: "Me",
                      payerIconName: "person.fill", payerColorName: "blue"),
                .init(id: "3", title: "School Pickup", departure: Date().addingTimeInterval(5 * 3600),
                      endName: "Home", payerKey: "PARENTS", payerName: "Parents",
                      payerIconName: "person.2.fill", payerColorName: "green"),
            ],
            stats: .init(totalMiles: 1240, totalDrives: 68, totalGallons: 47.5,
                         totalSeconds: 41 * 3600, topSpeed: 72,
                         payerStats: [
                            .init(key: "SELF", name: "Me", iconName: "person.fill", colorName: "blue", cost: 38.20),
                            .init(key: "PARENTS", name: "Parents", iconName: "person.2.fill", colorName: "green", cost: 121.55),
                         ],
                         onTimePercent: 86, scheduledCount: 40))
    }

    /// A live multi-stop drive in progress, for screenshotting the live screen.
    static var sampleLive: Live {
        Live(tripName: "Morning Commute", milesTraveled: 4.2, currentSpeed: 38,
             elapsedSeconds: 12 * 60 + 34, eta: Date().addingTimeInterval(9 * 60),
             delaySeconds: 240, progress: 0.55, legText: "Leg 2 of 3 · Spenard Post Office",
             isPaused: false, canAdvanceLeg: true, remainingMiles: 12.6,
             legRemainingMiles: 2.4, legEta: Date().addingTimeInterval(4 * 60))
    }
}
#endif
