import Foundation
import SwiftData

/// Two-way mirror between the local schedule and the web DB (see `sync`). A fingerprint of what both
/// sides last agreed on tells a phone-side edit from a web-side one, and `deletedRemoteIDs` records
/// this device's own deletes so the pull can't resurrect them.
// @MainActor: the ModelContext passed in is the main-actor `@Environment(\.modelContext)`. A
// non-isolated async function would run `context.fetch`/mutations on the cooperative pool across
// `await` network hops — using a ModelContext off its owning thread can crash or corrupt the store.
@MainActor
enum ScheduledDriveStore {
    private static let iso = ISO8601DateFormatter()

    // MARK: - Tombstone (this device's own deletes, pending remote confirmation)

    private static let tombstoneKey = "ScheduledDriveStore.deletedRemoteIDs.v1"
    /// How long a tombstone is honored before it's pruned — long enough to survive an extended
    /// offline stretch, short enough that a stale entry can't wrongly suppress a pull forever.
    private static let tombstoneLifetime: TimeInterval = 30 * 24 * 3600

    /// Record that THIS device deleted a synced scheduled drive, so a sync before the matching
    /// `APIClient.deleteScheduledDrive` call reaches the server (offline, or racing this sync) can't
    /// have the pull step below resurrect it. Call this at the same point the local delete happens.
    static func recordLocalDeletion(remoteID: String) {
        var entries = tombstones()
        entries[remoteID] = Date().timeIntervalSince1970
        UserDefaults.standard.set(entries, forKey: tombstoneKey)
    }

    private static func tombstones() -> [String: TimeInterval] {
        let raw = (UserDefaults.standard.dictionary(forKey: tombstoneKey) as? [String: TimeInterval]) ?? [:]
        let cutoff = Date().timeIntervalSince1970 - tombstoneLifetime
        return raw.filter { $0.value >= cutoff }
    }

    private static func clearTombstone(_ remoteID: String) {
        var entries = tombstones()
        entries.removeValue(forKey: remoteID)
        UserDefaults.standard.set(entries, forKey: tombstoneKey)
    }

    // Coalesce concurrent syncs. sync() is fired from many sites (list .task/.refreshable, save,
    // cancel, delete, detail page). Two overlapping runs would each POST the same remoteID==nil
    // drive (duplicate rows) and each reconcile against a stale local-id snapshot (deleting the
    // other run's fresh row). A single in-flight flag with a "run again after" latch serializes them.
    private static var isSyncing = false
    private static var rerunRequested = false

    // MARK: - Drives on screen

    /// Held by a view that shows one drive, for as long as that view exists (including while it sits
    /// behind another tab). A web deletion of that drive waits until the view is gone, because
    /// deleting a SwiftData model a view is still reading can crash.
    final class Hold { var driveID: UUID? }
    private struct WeakHold { weak var hold: Hold? }
    private static var holds: [WeakHold] = []

    static func keep(_ hold: Hold, driveID: UUID) {
        hold.driveID = driveID
        holds.removeAll { $0.hold == nil || $0.hold === hold }
        holds.append(WeakHold(hold: hold))
    }

    private static func isInUse(_ drive: ScheduledDrive) -> Bool {
        holds.contains { $0.hold?.driveID == drive.id }
            || ActiveDriveController.current?.context.scheduled?.id == drive.id
    }

    // MARK: - Sync

    /// Two-way sync with the backend: pushes drives changed on this phone, applies changes and
    /// deletions made on the web to drives the phone has NOT changed, and pulls in new ones. If both
    /// sides changed the same drive, the phone's copy wins. Costs one GET when nothing changed here.
    /// Silently no-ops on network failure (retried on the next call). Concurrent calls coalesce.
    /// Returns true if anything from the server changed the local schedule.
    @discardableResult
    static func sync(context: ModelContext) async -> Bool {
        if isSyncing { rerunRequested = true; return false }
        isSyncing = true
        defer { isSyncing = false }
        var changed = await runSync(context: context)
        // Drain: keep running passes as long as mutations landed during the previous one, so the
        // final reconcile always sees the true final state (a single `if` would strand a change
        // whose sync() fired during the rerun pass until some unrelated future call consumed it).
        while rerunRequested {
            rerunRequested = false
            if await runSync(context: context) { changed = true }
        }
        return changed
    }

    // MARK: - Pushed-state fingerprints (what the server and phone last agreed on)

    private static let pushedSigKey = "ScheduledDriveStore.pushedSignatures.v1"

    /// Keys are sorted: without that the order can differ between launches, every drive looks edited,
    /// and the phone's old copy gets pushed over changes made on the web.
    private static func signature(_ p: APIScheduledDrivePayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let d = try? encoder.encode(p) else { return UUID().uuidString }
        return String(decoding: d, as: UTF8.self)
    }

    /// Re-encodes a stored fingerprint, so ones saved before keys were sorted still compare equal.
    private static func canonical(_ stored: String?) -> String? {
        guard let stored,
              let p = try? JSONDecoder().decode(APIScheduledDrivePayload.self, from: Data(stored.utf8))
        else { return nil }
        return signature(p)
    }

    private static func runSync(context: ModelContext) async -> Bool {
        // Fetched first; everything that compares against it runs after, on the current local state.
        let remote = try? await APIClient.fetchScheduledDrives()
        guard let drives = try? context.fetch(FetchDescriptor<ScheduledDrive>()) else { return false }
        let remoteByID = Dictionary((remote ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        var sigs = (UserDefaults.standard.dictionary(forKey: pushedSigKey) as? [String: String]) ?? [:]
        var changed = false
        var missing: [ScheduledDrive] = []   // unchanged here, gone from the server
        var cleanLinked = 0
        var linked = Set(drives.compactMap(\.remoteID))

        // Failures are tracked PER DRIVE: one row the server keeps rejecting must not stop the rest.
        for drive in drives {
            guard !drive.isDeleted, drive.modelContext != nil else { continue }   // deleted during an await
            let p = payload(for: drive)
            let sig = signature(p)
            guard let rid = drive.remoteID else {
                // Without the server's list there is no telling whether this drive is already on it.
                guard let remote else { continue }
                // An earlier upload may have worked without its reply ever arriving. Link to that row
                // instead of creating a second one.
                let twin = remote.first { !linked.contains($0.id) && tombstones()[$0.id] == nil && isTwin($0, of: p) }
                var id = twin?.id
                if id == nil {
                    guard let created = try? await APIClient.createScheduledDrive(p) else { continue }
                    id = created.id
                }
                guard let id else { continue }
                linked.insert(id)
                guard !drive.isDeleted, drive.modelContext != nil else {
                    recordLocalDeletion(remoteID: id)   // deleted while it was uploading
                    try? await APIClient.deleteScheduledDrive(id: id)
                    continue
                }
                drive.remoteID = id
                drive.synced = true
                // What was sent, under its new id. A linked row may differ in the details, so it is left
                // unrecorded and the phone's copy goes up on the next pass.
                if twin == nil {
                    var sent = p
                    sent.id = id
                    sigs[id] = signature(sent)
                } else {
                    rerunRequested = true
                }
                continue
            }
            if canonical(sigs[rid]) != sig {
                // Changed on this phone: push it.
                do {
                    try await APIClient.updateScheduledDrive(p)
                    drive.synced = true
                    sigs[rid] = sig
                } catch APIClient.APIError.http(404) {
                    // Deleted on the web, but edited here since: keep the edit. Unlink it so the next
                    // pass re-creates it rather than failing forever.
                    drive.remoteID = nil
                    drive.synced = false
                    sigs[rid] = nil
                } catch {
                    // Retried next pass.
                }
            } else if remote != nil {
                cleanLinked += 1
                if let r = remoteByID[rid] {
                    if apply(r, to: drive) {
                        sigs[rid] = signature(payload(for: drive))
                        changed = true
                    }
                } else {
                    missing.append(drive)
                }
            }
        }

        // An entirely empty server list with several synced drives here looks like a server problem,
        // not someone deleting them one by one; keep them.
        if let remote, !(remote.isEmpty && cleanLinked > 1) {
            for drive in missing where !isInUse(drive) {
                if let rid = drive.remoteID { sigs[rid] = nil }
                context.delete(drive)
                changed = true
            }
        }
        UserDefaults.standard.set(sigs, forKey: pushedSigKey)
        try? context.save()

        guard let remote else { return changed }

        // Pull in anything on the server this device has never seen — added from the web dashboard
        // or another device — UNLESS this device deleted it itself and is just waiting to confirm
        // that with the server (below); pulling it back in would silently undo the user's delete.
        let current = (try? context.fetch(FetchDescriptor<ScheduledDrive>())) ?? []
        let localRemoteIDs = Set(current.compactMap { $0.remoteID }).union(linked)
        let tombstoned = tombstones()
        for r in remote where !localRemoteIDs.contains(r.id) && tombstoned[r.id] == nil {
            insertLocal(from: r, context: context)
            changed = true
        }
        try? context.save()

        // Retry deletes made on this phone that may not have reached the server.
        for r in remote where !localRemoteIDs.contains(r.id) && tombstoned[r.id] != nil {
            if (try? await APIClient.deleteScheduledDrive(id: r.id)) != nil { clearTombstone(r.id) }
        }
        return changed
    }

    /// The same drive, by everything that identifies one: title, first departure, repeat and both ends.
    private static func isTwin(_ r: APIScheduledDrive, of p: APIScheduledDrivePayload) -> Bool {
        r.title == p.title && r.repeatRule == p.repeatRule
            && parseDate(r.departure).map { iso.string(from: $0) } == p.departure
            && abs(r.startLat - p.startLat) < 1e-4 && abs(r.startLng - p.startLng) < 1e-4
            && abs(r.endLat - p.endLat) < 1e-4 && abs(r.endLng - p.endLng) < 1e-4
    }

    /// Copies a server row onto a local drive if they differ. Returns true if it changed anything.
    private static func apply(_ r: APIScheduledDrive, to drive: ScheduledDrive) -> Bool {
        guard let departure = parseDate(r.departure), let arrival = parseDate(r.scheduledArrival) else { return false }
        var theirs = payload(for: drive)
        theirs = APIScheduledDrivePayload(
            id: r.id, title: r.title, startAddress: r.startAddress, endAddress: r.endAddress,
            startLat: r.startLat, startLng: r.startLng, endLat: r.endLat, endLng: r.endLng,
            departure: iso.string(from: departure), estimatedTravelTime: r.estimatedTravelTime,
            scheduledArrival: iso.string(from: arrival), repeatRule: r.repeatRule, category: r.category,
            paidBy: r.paidBy, vehicleName: r.vehicleName, notes: r.notes, isEnabled: r.isEnabled,
            isCanceled: false,
            lastStartedAt: parseDate(r.lastStartedAt).map { iso.string(from: $0) },
            lastCompletedAt: parseDate(r.lastCompletedAt).map { iso.string(from: $0) },
            skippedOccurrences: r.skippedOccurrences,
            canceledOccurrences: r.canceledOccurrences ?? theirs.canceledOccurrences,
            stops: r.stops ?? theirs.stops)
        // Stop ids are ignored: a stop written by the web has none, so decoding invents a new one
        // on every fetch.
        func content(_ p: APIScheduledDrivePayload) -> String {
            var p = p
            p.stops = p.stops.map { var s = $0; s.id = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!; return s }
            return signature(p)
        }
        guard content(theirs) != content(payload(for: drive)) else { return false }

        drive.title = theirs.title
        drive.startAddress = theirs.startAddress
        drive.endAddress = theirs.endAddress
        drive.startLat = theirs.startLat; drive.startLng = theirs.startLng
        drive.endLat = theirs.endLat; drive.endLng = theirs.endLng
        drive.departure = departure
        drive.estimatedTravelTime = theirs.estimatedTravelTime
        drive.scheduledArrival = arrival
        drive.repeatRuleRaw = theirs.repeatRule
        drive.categoryRaw = theirs.category
        drive.paidByRaw = theirs.paidBy
        drive.vehicleName = theirs.vehicleName
        drive.notes = theirs.notes
        drive.isEnabled = theirs.isEnabled
        drive.lastStartedAt = parseDate(r.lastStartedAt)
        drive.lastCompletedAt = parseDate(r.lastCompletedAt)
        drive.skippedOccurrences = theirs.skippedOccurrences.map { Date(timeIntervalSince1970: $0) }
        drive.canceledOccurrences = theirs.canceledOccurrences.map { Date(timeIntervalSince1970: $0) }
        drive.stops = theirs.stops
        drive.synced = true
        return true
    }

    /// Build a local `ScheduledDrive` from a remote row this device has never seen and insert it —
    /// the pull half of `runSync`'s reconcile pass.
    private static func insertLocal(from r: APIScheduledDrive, context: ModelContext) {
        // Tolerant of fractional seconds (`…T08:00:00.000Z`) — a plain ISO8601DateFormatter rejects
        // them, which silently dropped every drive added from the web dashboard.
        guard let departure = parseDate(r.departure), let arrival = parseDate(r.scheduledArrival) else { return }
        let drive = ScheduledDrive(
            title: r.title, startAddress: r.startAddress, endAddress: r.endAddress,
            startLat: r.startLat, startLng: r.startLng, endLat: r.endLat, endLng: r.endLng,
            departure: departure, estimatedTravelTime: r.estimatedTravelTime, scheduledArrival: arrival,
            repeatRule: RepeatRule(rawValue: r.repeatRule) ?? .none,
            category: TripCategory(rawValue: r.category) ?? .commute,
            paidBy: r.paidBy, vehicleName: r.vehicleName, notes: r.notes, isEnabled: r.isEnabled
        )
        drive.remoteID = r.id
        drive.synced = true
        drive.stops = r.stops ?? []
        drive.lastStartedAt = parseDate(r.lastStartedAt)
        drive.lastCompletedAt = parseDate(r.lastCompletedAt)
        drive.skippedOccurrences = r.skippedOccurrences.map { Date(timeIntervalSince1970: $0) }
        drive.canceledOccurrences = (r.canceledOccurrences ?? []).map { Date(timeIntervalSince1970: $0) }
        // Record what the server holds so the first sync doesn't PATCH it straight back.
        var sigs = (UserDefaults.standard.dictionary(forKey: pushedSigKey) as? [String: String]) ?? [:]
        sigs[r.id] = signature(payload(for: drive))
        UserDefaults.standard.set(sigs, forKey: pushedSigKey)
        context.insert(drive)
    }

    private static func payload(for drive: ScheduledDrive) -> APIScheduledDrivePayload {
        APIScheduledDrivePayload(
            id: drive.remoteID,
            title: drive.title,
            startAddress: drive.startAddress,
            endAddress: drive.endAddress,
            startLat: drive.startLat, startLng: drive.startLng,
            endLat: drive.endLat, endLng: drive.endLng,
            departure: iso.string(from: drive.departure),
            estimatedTravelTime: drive.estimatedTravelTime,
            scheduledArrival: iso.string(from: drive.scheduledArrival),
            repeatRule: drive.repeatRuleRaw,
            category: drive.categoryRaw,
            paidBy: drive.paidByRaw,
            vehicleName: drive.vehicleName,
            notes: drive.notes,
            isEnabled: drive.isEnabled,
            // Whole-series cancel was retired for per-occurrence cancellation; always send false so
            // any drive previously canceled server-side is cleared on the next sync.
            isCanceled: false,
            lastStartedAt: drive.lastStartedAt.map { iso.string(from: $0) },
            lastCompletedAt: drive.lastCompletedAt.map { iso.string(from: $0) },
            skippedOccurrences: drive.skippedOccurrences.map { $0.timeIntervalSince1970 },
            canceledOccurrences: drive.canceledOccurrences.map { $0.timeIntervalSince1970 },
            stops: drive.stops
        )
    }
}
