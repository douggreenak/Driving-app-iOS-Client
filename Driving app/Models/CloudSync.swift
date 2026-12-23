import Foundation
import SwiftData
import CoreLocation
import Observation

// MARK: - Status (observed by Settings)

/// What the cloud-sync engine is doing / did last, shown in Settings → Cloud Sync.
@Observable
@MainActor
final class CloudSyncStatus {
    static let shared = CloudSyncStatus()
    var isRunning = false
    var lastRun: Date?
    /// Nil when the last run completed cleanly.
    var lastError: String?
    var step = ""
    var remoteTripTotal = 0
    var tripsRestoredThisRun = 0
    var pointsRestoredTrips = 0
    var pendingPointDownloads = 0
    /// Trips not yet created in the cloud.
    var pendingUploads = 0
    /// Trips whose GPS track still has to be sent (the trip row itself exists in the cloud).
    var pendingTrackUploads = 0
}

// MARK: - Wire models (mirror the backend's Prisma models)

nonisolated(unsafe) private let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
}()
nonisolated(unsafe) private let isoPlain = ISO8601DateFormatter()
/// Accepts both `2025-01-01T08:00:00Z` and `2025-01-01T08:00:00.000Z` (what a JS/Prisma backend
/// serializes). Every remote date must go through this — a plain `ISO8601DateFormatter` silently
/// rejects fractional seconds.
nonisolated func parseDate(_ s: String?) -> Date? {
    guard let s else { return nil }
    return isoFrac.date(from: s) ?? isoPlain.date(from: s)
}
private func stamp(_ d: Date) -> String { isoPlain.string(from: d) }

nonisolated struct RemoteTripFull: Decodable {
    let id: String
    let date: String
    let endDate: String?
    let startAddress: String
    let endAddress: String
    let startLat: Double, startLng: Double, endLat: Double, endLng: Double
    let distance: Double
    let duration: Int
    let movingSeconds: Int?
    let maxSpeed: Double?
    let avgSpeed: Double?
    let notes: String?
    let name: String?
    let routeEncoded: String?
    let matchedPolyline: String?
    let matchedFraction: Double?
    let usedRouteMatching: Bool?
    let category: String?
    let isFavorite: Bool?
    let paidBy: String?
    let vehicleName: String?
    let vehicleMpg: Double?
    let estimatedGallons: Double?
    let scheduledDeparture: String?
    let scheduledArrival: String?
    let journeyId: String?
    let legIndex: Int?
    let legTotal: Int?
    let isManualEntry: Bool?
    let stops: [RouteStop]?
    let divertedFromName: String?
}

private nonisolated struct RemoteTripsPage: Decodable { let items: [RemoteTripFull]; let total: Int }

nonisolated struct RemotePoint: Codable {
    let seq: Int
    let t: String
    let lat: Double, lng: Double, speed: Double, course: Double, accuracy: Double, altitude: Double
    let onRoad: Bool
}

private nonisolated struct RemoteVehicle: Codable {
    var id: String?
    let name: String
    let make: String?, model: String?
    let year: Int?
    let tankSize: Double?, avgMpg: Double?
    let lastFilledUp: String?
}

private nonisolated struct RemotePayer: Codable {
    let key: String, name: String, icon: String, colorName: String
    let sortOrder: Int, isBuiltIn: Bool, isArchived: Bool
}

private nonisolated struct RemotePlace: Codable {
    var id: String?
    let label: String, address: String
    let lat: Double, lng: Double
    let icon: String, sortOrder: Int
}

private nonisolated struct RemoteSettingsEnvelope: Decodable {
    struct S: Decodable {
        let monthlyBudget: Double?, distanceUnit: String?, fuelPricePerGallon: Double?, defaultPaidBy: String?
    }
    let settings: S
}

// MARK: - Engine

/// Mirrors the phone's data to the web backend and — crucially — **restores** from it: anything the
/// cloud has that this device doesn't (a fresh install, a re-signed build) is pulled back down.
///
/// Rules (the data is irreplaceable, so these are non-negotiable):
///  • ADDITIVE ONLY. Nothing local is ever deleted or overwritten by a pull; remote rows are only
///    inserted when no local match exists. Local-only rows are pushed up.
///  • Settings, and payer groups' names/icons, are compared with what both sides last agreed on:
///    whatever changed on the phone is pushed, whatever changed only on the web is applied here.
///  • Cars and places deleted or renamed here are remembered until the cloud copy has followed.
///  • A failed step never aborts the others and never discards anything.
@MainActor
enum CloudSync {
    private static var running = false
    private static var lastStart = Date.distantPast
    private static let settingsPulledKey = "cloud.settingsPulled.v1"
    /// `[remoteID: epoch seconds]` of trips the cloud had no track for when last asked. Entries expire
    /// (see `noRemotePointsRetry`) so a track that arrives later — from this phone's own pending
    /// upload or another device — is still picked up instead of being given up on forever.
    private static let noRemotePointsKey = "cloud.noRemotePoints.v2"
    private static let noRemotePointsRetry: TimeInterval = 24 * 3600
    private static let pendingPointUploadsKey = "cloud.pendingPointUploads.v1"
    private static var status: CloudSyncStatus { .shared }

    // MARK: Entry point

    /// Run a full sync pass. `force` bypasses the 60 s throttle; `deep` also downloads every
    /// missing track (otherwise a limited batch per pass, plus on-demand when a trip is opened).
    static func run(context: ModelContext, force: Bool = false, deep: Bool = false) async {
        // Unstructured on purpose: callers invoke this from `.task(id:)` blocks, which SwiftUI cancels
        // the moment the id changes (every tab switch). A cancelled sync used to abort mid-request
        // ("cancelled") and, with the throttle below, then sat idle for a minute. Awaiting the
        // unstructured task's value lets the caller wait without a cancellation ever reaching it.
        await Task { @MainActor in await perform(context: context, force: force, deep: deep) }.value
    }

    private static func perform(context: ModelContext, force: Bool, deep: Bool) async {
        guard !running else { return }
        if !force, Date().timeIntervalSince(lastStart) < 60 { return }
        running = true; lastStart = Date()
        status.isRunning = true; status.lastError = nil; status.tripsRestoredThisRun = 0
        defer { running = false; status.isRunning = false; status.lastRun = Date(); status.step = "" }

        var firstError: String?
        func step(_ name: String, _ work: () async throws -> Void) async {
            status.step = name
            do { try await work() } catch { if firstError == nil { firstError = describe(error, step: name) } }
        }

        await step("Payer groups") { try await syncPayerGroups(context) }
        await step("Vehicles") { try await syncVehicles(context) }
        await step("Saved places") { try await syncPlaces(context) }
        await step("Settings") { try await syncSettings(context) }
        await step("Deleting trips") { await flushPendingTripDeletes() }
        await step("Restoring trips") { try await restoreTrips(context) }
        await step("Uploading trips") { try await TripStore.uploadPending(context: context) }
        await step("Uploading edits") { try await pushLocalEdits(context) }
        await step("Scheduled drives") { _ = await ScheduledDriveStore.sync(context: context) }
        await step("Uploading tracks") { await flushPendingPointUploads(context) }
        await step("Restoring tracks") { await restoreMissingPoints(context, limit: deep ? .max : 12) }

        status.lastError = firstError
    }

    private static func describe(_ error: Error, step: String) -> String {
        if let e = error as? APIClient.APIError {
            switch e {
            case .http(401): return "\(step): the server rejected the API key (401). Rebuild with the correct key."
            case .http(let c): return "\(step): server error \(c)."
            case .writeBlockedInDebug: return "\(step): live-server writes are blocked in simulator debug builds."
            }
        }
        return "\(step): \(error.localizedDescription)"
    }

    // MARK: Trips — delete

    /// Remote ids of trips deleted on this phone whose server DELETE hasn't been confirmed. Without
    /// this, a delete that failed (offline) left the row in the cloud, and the next restore pass
    /// pulled the "unknown" row straight back down as a resurrected duplicate.
    private static let pendingTripDeletesKey = "cloud.pendingTripDeletes.v1"

    static func pendingTripDeletes() -> Set<String> { set(pendingTripDeletesKey) }

    /// Delete a trip's cloud row — now if possible, retried on later sync passes if not.
    static func deleteRemoteTrip(_ remoteID: String) async {
        var pending = set(pendingTripDeletesKey); pending.insert(remoteID); store(pending, pendingTripDeletesKey)
        do {
            try await APIClient.deleteTrip(id: remoteID)
            pending = set(pendingTripDeletesKey); pending.remove(remoteID); store(pending, pendingTripDeletesKey)
        } catch APIClient.APIError.http(404) {
            pending = set(pendingTripDeletesKey); pending.remove(remoteID); store(pending, pendingTripDeletesKey)
        } catch {
            // Stays pending.
        }
    }

    private static func flushPendingTripDeletes() async {
        for id in set(pendingTripDeletesKey) { await deleteRemoteTrip(id) }
    }

    // MARK: Trips — push edits

    private static let editSigKey = "cloud.tripEditSignatures.v1"
    private static let detailSigKey = "cloud.tripDetailSignatures.v1"
    /// Most detail updates sent per pass: the first one after this feature arrived covers every trip.
    private static let detailBatch = 25

    /// What the cloud was last known to hold, per remote id. Kept in memory and written through, so two
    /// overlapping steps can't save stale copies over each other's entries.
    private static var editSigs = (UserDefaults.standard.dictionary(forKey: editSigKey) as? [String: String]) ?? [:]
    private static var detailSigs = (UserDefaults.standard.dictionary(forKey: detailSigKey) as? [String: String]) ?? [:]
    private static func saveSigs() {
        UserDefaults.standard.set(editSigs, forKey: editSigKey)
        UserDefaults.standard.set(detailSigs, forKey: detailSigKey)
    }
    /// Never equal to a real signature, so the trip counts as edited until it is pushed.
    private static let staleSig = "stale"

    private static func stopsText(_ stops: [RouteStop]) -> String {
        let e = JSONEncoder(); e.outputFormatting = .sortedKeys
        return (try? e.encode(stops)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// A fingerprint of the fields that the web can edit too.
    static func editSignature(_ t: DriveTrip) -> String {
        [t.categoryRaw, t.notes ?? "", t.isFavorite ? "1" : "0", t.paidByRaw,
         String(Int(t.date.timeIntervalSince1970)), t.startAddress, t.endAddress,
         String(t.startLat), String(t.startLng), String(t.endLat), String(t.endLng), stopsText(t.stops)]
            .joined(separator: "\u{1F}")
    }

    /// A fingerprint of everything else that can change after a trip is recorded; only the phone edits it.
    static func detailSignature(_ t: DriveTrip) -> String {
        func s(_ d: Date?) -> String { d.map { String(Int($0.timeIntervalSince1970)) } ?? "" }
        return [t.name ?? "", s(t.date), s(t.endDate), String(t.distance), String(t.duration), String(t.movingSeconds),
                String(t.maxSpeed), String(t.avgSpeed), String(t.estimatedGallons), t.vehicleName ?? "",
                t.vehicleMpg.map { String($0) } ?? "", s(t.scheduledDeparture), s(t.scheduledArrival),
                t.divertedFromName ?? "", String(t.matchedFraction), t.usedRouteMatching ? "1" : "0",
                t.journeyID?.uuidString ?? "", String(t.legIndex), String(t.legTotal)]
            .joined(separator: "\u{1F}")
    }

    /// Fingerprints stored before stops were encoded with sorted keys can differ for the same stops.
    private static func sameEdit(_ stored: String, _ current: String) -> Bool {
        if stored == current { return true }
        var parts = stored.components(separatedBy: "\u{1F}")
        guard let last = parts.last, last.count > 2,
              let stops = try? JSONDecoder().decode([RouteStop].self, from: Data(last.utf8)) else { return false }
        parts[parts.count - 1] = stopsText(stops)
        return parts.joined(separator: "\u{1F}") == current
    }

    /// Fingerprints of a trip at one moment. Take them together with the payload, BEFORE a request:
    /// taking them afterwards marked anything edited while the request was running as already sent.
    struct Snapshot { fileprivate let edit: String, details: String }
    static func snapshot(_ t: DriveTrip) -> Snapshot { .init(edit: editSignature(t), details: detailSignature(t)) }

    /// The cloud now holds the trip as it was when `sent` was taken.
    static func recordCreated(_ remoteID: String, sent: Snapshot, includesDetails: Bool) {
        editSigs[remoteID] = sent.edit
        detailSigs[remoteID] = includesDetails ? sent.details : staleSig
        saveSigs()
    }

    /// The web's version of the editable fields was just copied onto this trip.
    static func recordEditSignature(_ t: DriveTrip) {
        guard let id = t.remoteID else { return }
        editSigs[id] = editSignature(t)
        saveSigs()
    }

    /// True when the phone has changed this trip since the last successful PATCH (or first sighting).
    /// A pull must never overwrite such a trip with the cloud's older copy: the edit is still queued
    /// and would otherwise be reverted *and* re-fingerprinted as "in sync", losing it for good.
    static func hasUnpushedEdit(_ t: DriveTrip) -> Bool {
        guard let id = t.remoteID, let old = editSigs[id] else { return false }
        return !sameEdit(old, editSignature(t))
    }

    /// Pushes edits made on the phone to trips that are already in the cloud — BEFORE the pull step
    /// runs, so a phone-side edit can never be reverted by the cloud's older copy. The first time a trip
    /// is seen its web-editable fields are only fingerprinted (taken as already in sync).
    static func pushLocalEdits(_ ctx: ModelContext) async throws {
        let trips = ((try? ctx.fetch(FetchDescriptor<DriveTrip>(
            predicate: #Predicate { $0.synced }, sortBy: [SortDescriptor(\.date, order: .reverse)]))) ?? [])
        var firstError: Error?
        var detailsSent = 0
        for (n, t) in trips.enumerated() {
            if n % 40 == 39 { await Task.yield() }
            // The trip may have been deleted during one of the awaits.
            guard !t.isDeleted, t.modelContext != nil, let id = t.remoteID else { continue }
            if editSigs[id] == nil { editSigs[id] = editSignature(t) }
            do {
                try await pushEdit(t, id: id)
                guard t.modelContext != nil, detailSigs[id] != detailSignature(t),
                      detailsSent < detailBatch, APIClient.serverStoresTripDetails != false else { continue }
                detailsSent += 1
                try await pushDetails(t, id: id)
            } catch { firstError = firstError ?? error }
        }
        saveSigs()
        if let firstError { throw firstError }
    }

    /// Push one trip's edits right away, after a change made on its page. Anything that fails is
    /// retried by the next sync pass.
    static func pushEdits(for t: DriveTrip) async {
        guard t.modelContext != nil, let id = t.remoteID else { return }
        try? await pushEdit(t, id: id)
        if t.modelContext != nil, detailSigs[id] != detailSignature(t) { try? await pushDetails(t, id: id) }
    }

    private static func pushEdit(_ t: DriveTrip, id: String) async throws {
        let sig = editSignature(t)
        guard let old = editSigs[id], !sameEdit(old, sig) else { return }
        do {
            try await APIClient.patchTripFields(.init(
                id: id, isFavorite: t.isFavorite, category: t.categoryRaw, notes: t.notes ?? "",
                paidBy: t.paidByRaw, date: stamp(t.date), startAddress: t.startAddress,
                endAddress: t.endAddress, startLat: t.startLat, startLng: t.startLng,
                endLat: t.endLat, endLng: t.endLng, stops: t.stops))
            editSigs[id] = sig
            saveSigs()
        } catch APIClient.APIError.http(404) {
            // Deleted on the web but edited here since: keep the edit, as with scheduled drives. The next
            // pass uploads the trip again instead of failing on it forever.
            editSigs[id] = nil; detailSigs[id] = nil
            saveSigs()
            guard t.modelContext != nil, t.remoteID == id else { return }
            t.remoteID = nil
            t.synced = false
            try? t.modelContext?.save()
        }
    }

    private static func pushDetails(_ t: DriveTrip, id: String) async throws {
        guard t.remoteID == id else { return }
        let sig = detailSignature(t)
        do {
            try await APIClient.patchTripDetails(.init(
                id: id, name: t.name, date: stamp(t.date), endDate: stamp(t.endDate),
                distance: t.distance, duration: max(1, (t.duration + 30) / 60), movingSeconds: t.movingSeconds,
                maxSpeed: t.maxSpeed, avgSpeed: t.avgSpeed, estimatedGallons: t.estimatedGallons,
                vehicleName: t.vehicleName, vehicleMpg: t.vehicleMpg,
                scheduledDeparture: t.scheduledDeparture.map(stamp), scheduledArrival: t.scheduledArrival.map(stamp),
                divertedFromName: t.divertedFromName,
                matchedPolyline: t.matchedPolyline?.base64EncodedString(), matchedFraction: t.matchedFraction,
                usedRouteMatching: t.usedRouteMatching, routeEncoded: Polyline.encode(t.displayCoordinates),
                journeyId: t.journeyID?.uuidString, legIndex: t.legIndex, legTotal: t.legTotal))
            if APIClient.serverStoresTripDetails == true { detailSigs[id] = sig; saveSigs() }
        } catch APIClient.APIError.http(404) {
            // Deleted on the web, and not edited here: leave this phone's copy alone and stop asking.
            detailSigs[id] = sig
            saveSigs()
        }
    }

    // MARK: Export / pull-down

    /// Downloads EVERYTHING the cloud holds (trips with full detail, fill-ups, cars, payer groups,
    /// places, settings, scheduled drives) into one JSON file for sharing/backup. Read-only.
    static func exportCloudData() async throws -> URL {
        func raw(_ path: String) async throws -> Any {
            try JSONSerialization.jsonObject(with: try await APIClient.get(path))
        }
        var trips: [Any] = []
        var page = 1
        while true {
            guard let r = try await raw("/api/trips?full=true&page=\(page)&pageSize=50") as? [String: Any],
                  let items = r["items"] as? [Any], !items.isEmpty else { break }
            trips += items
            if let total = r["total"] as? Int, trips.count >= total { break }
            page += 1
        }
        let all: [String: Any] = [
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "trips": trips,
            "gas": try await raw("/api/gas"),
            "vehicles": try await raw("/api/vehicles"),
            "payerGroups": try await raw("/api/payer-groups"),
            "savedPlaces": try await raw("/api/saved-places"),
            "settings": try await raw("/api/settings"),
            "scheduled": try await raw("/api/scheduled"),
        ]
        let data = try JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys])
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd-HHmm"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DriveTracker-CloudData-\(df.string(from: Date())).json")
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: JSON helpers

    private static func getJSON<T: Decodable & Sendable>(_ path: String, as: T.Type = T.self) async throws -> T {
        try await APIClient.decodeOffMain(T.self, from: try await APIClient.get(path))
    }
    private static func send<B: Encodable & Sendable>(_ method: String, _ path: String, _ body: B) async throws {
        // Encode off the main actor: a track upload body holds thousands of points.
        let data = try await APIClient.encodeOffMain(body)
        _ = try await APIClient.request(method, path, body: data)
    }

    // MARK: Payer groups

    private static let payerSigKey = "cloud.payerSignatures.v1"

    private static func syncPayerGroups(_ ctx: ModelContext) async throws {
        let remote: [RemotePayer] = try await getJSON("/api/payer-groups")
        let local = (try? ctx.fetch(FetchDescriptor<PayerGroup>())) ?? []
        let remoteByKey = Dictionary(remote.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let localKeys = Set(local.map(\.key))
        func wire(_ g: PayerGroup) -> RemotePayer {
            RemotePayer(key: g.key, name: g.name, icon: g.icon, colorName: g.colorName,
                        sortOrder: g.sortOrder, isBuiltIn: g.isBuiltIn, isArchived: g.isArchived)
        }
        func sig(_ p: RemotePayer) -> String {
            [p.name, p.icon, p.colorName, String(p.sortOrder), p.isArchived ? "1" : "0"].joined(separator: "\u{1F}")
        }
        var agreed = (UserDefaults.standard.dictionary(forKey: payerSigKey) as? [String: String]) ?? [:]
        defer { UserDefaults.standard.set(agreed, forKey: payerSigKey) }
        // On a fresh install the local groups are just the seeded defaults, so the cloud's win. On one
        // that has synced before, a difference is a rename or removal that was never sent.
        let isFresh = !UserDefaults.standard.bool(forKey: settingsPulledKey)

        for r in remote where !localKeys.contains(r.key) {
            let g = PayerGroup(key: r.key, name: r.name, icon: r.icon, colorName: r.colorName,
                               sortOrder: r.sortOrder, isBuiltIn: r.isBuiltIn)
            g.isArchived = r.isArchived
            ctx.insert(g)
            agreed[r.key] = sig(r)
        }
        for l in local {
            let mine = sig(wire(l))
            if let r = remoteByKey[l.key] {
                if sig(r) == mine { agreed[l.key] = mine; continue }
                if agreed[l.key] == mine || (agreed[l.key] == nil && isFresh) {
                    l.name = r.name; l.icon = r.icon; l.colorName = r.colorName
                    l.sortOrder = r.sortOrder; l.isArchived = r.isArchived
                    agreed[l.key] = sig(r)
                    continue
                }
            }
            try await send("POST", "/api/payer-groups", wire(l))   // creates or updates, by key
            agreed[l.key] = mine
        }
        try? ctx.save()
    }

    // MARK: Cars and places — deletes and renames
    //
    // Neither has a cloud id on this phone; they are matched by name. So a delete or rename has to be
    // remembered by the old name until the cloud row has been dealt with, or the next pull takes that row
    // for something new and brings the old one back.

    private static let deletedVehiclesKey = "cloud.deletedVehicles.v1"
    private static let deletedPlacesKey = "cloud.deletedPlaces.v1"
    private static let renamedVehiclesKey = "cloud.renamedVehicles.v1"

    private static func nameKey(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces).lowercased() }
    private static func update(_ key: String, _ change: (inout Set<String>) -> Void) {
        var s = set(key); change(&s); store(s, key)
    }
    /// Old name → current name.
    private static var renamedVehicles: [String: String] {
        get { (UserDefaults.standard.dictionary(forKey: renamedVehiclesKey) as? [String: String]) ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: renamedVehiclesKey) }
    }

    /// Call when the user deletes a car, then sync.
    static func vehicleDeleted(_ name: String) {
        var renames = renamedVehicles
        let old = renames.filter { nameKey($0.value) == nameKey(name) }.map(\.key)
        old.forEach { renames[$0] = nil }
        renamedVehicles = renames
        update(deletedVehiclesKey) { $0.formUnion(old + [nameKey(name)]) }
    }

    static func vehicleRenamed(from old: String, to new: String) {
        guard nameKey(old) != nameKey(new) else { return }
        var renames = renamedVehicles
        for (k, v) in renames where nameKey(v) == nameKey(old) { renames[k] = new }
        renames[nameKey(old)] = new
        renames[nameKey(new)] = nil   // renamed back
        renamedVehicles = renames
    }

    static func placeDeleted(_ label: String) {
        update(deletedPlacesKey) { $0.insert(nameKey(label)) }
    }

    /// Send pending car/place deletes and renames now instead of at the next full sync.
    static func pushCarsAndPlaces(_ ctx: ModelContext) {
        Task {
            // Not alongside a full sync: both would post the same new rows.
            while running { try? await Task.sleep(for: .seconds(1)) }
            running = true
            defer { running = false }
            try? await syncVehicles(ctx)
            try? await syncPlaces(ctx)
        }
    }

    // MARK: Vehicles

    private static func syncVehicles(_ ctx: ModelContext) async throws {
        var remote: [RemoteVehicle] = try await getJSON("/api/vehicles")
        let local = (try? ctx.fetch(FetchDescriptor<Vehicle>())) ?? []
        let k = nameKey
        let here = Set(local.map { k($0.name) })

        // Renamed here: rename the same cloud row.
        for (old, new) in renamedVehicles where !here.contains(old) {
            let row = remote.firstIndex { k($0.name) == old }
            let alreadyThere = remote.contains { k($0.name) == k(new) }
            if let row, let id = remote[row].id, let l = local.first(where: { k($0.name) == k(new) }) {
                if alreadyThere {
                    try await send("DELETE", "/api/vehicles", ["id": id])
                    remote.remove(at: row)
                } else {
                    let v = RemoteVehicle(id: id, name: l.name, make: l.make, model: l.model, year: l.year,
                                          tankSize: l.tankSize, avgMpg: l.avgMpg, lastFilledUp: l.lastFilledUp.map(stamp))
                    try await send("PATCH", "/api/vehicles", v)
                    remote[row] = v
                }
            }
            if renamedVehicles[old] == new { renamedVehicles[old] = nil }
        }
        // Deleted here (unless a car with that name was added again since).
        for name in set(deletedVehiclesKey) {
            if !here.contains(name) {
                for r in remote where k(r.name) == name {
                    if let id = r.id { try await send("DELETE", "/api/vehicles", ["id": id]) }
                }
                remote.removeAll { k($0.name) == name }
            }
            update(deletedVehiclesKey) { $0.remove(name) }
        }

        var localByName = Dictionary(local.map { (k($0.name), $0) }, uniquingKeysWith: { a, _ in a })
        let remoteNames = Set(remote.map { k($0.name) })

        for r in remote {
            if let l = localByName[k(r.name)] {
                // Fill only what's missing locally — never overwrite what the user has set.
                if l.make == nil { l.make = r.make }
                if l.model == nil { l.model = r.model }
                if l.year == nil { l.year = r.year }
                if l.tankSize == nil { l.tankSize = r.tankSize }
                if l.avgMpg == nil { l.avgMpg = r.avgMpg }
                if l.lastFilledUp == nil { l.lastFilledUp = parseDate(r.lastFilledUp) }
            } else {
                let v = Vehicle(name: r.name, make: r.make, model: r.model, year: r.year,
                                tankSize: r.tankSize, avgMpg: r.avgMpg)
                v.lastFilledUp = parseDate(r.lastFilledUp)
                ctx.insert(v)
                localByName[k(r.name)] = v
            }
        }
        try? ctx.save()

        for l in local where !remoteNames.contains(k(l.name)) {
            try await send("POST", "/api/vehicles", RemoteVehicle(
                id: nil, name: l.name, make: l.make, model: l.model, year: l.year, tankSize: l.tankSize,
                avgMpg: l.avgMpg, lastFilledUp: l.lastFilledUp.map(stamp)))
        }
        // Keep the cloud copy's MPG/fill-up date in step when the phone changed them.
        for r in remote {
            guard let id = r.id, let l = localByName[k(r.name)] else { continue }
            let lf = l.lastFilledUp.map(stamp), rf = parseDate(r.lastFilledUp).map(stamp)
            if (l.avgMpg != nil && l.avgMpg != r.avgMpg) || (lf != nil && lf != rf) {
                try await send("PATCH", "/api/vehicles", RemoteVehicle(
                    id: id, name: l.name, make: l.make, model: l.model, year: l.year,
                    tankSize: l.tankSize, avgMpg: l.avgMpg, lastFilledUp: lf))
            }
        }
    }

    // MARK: Saved places

    private static func syncPlaces(_ ctx: ModelContext) async throws {
        var remote: [RemotePlace] = try await getJSON("/api/saved-places")
        let local = (try? ctx.fetch(FetchDescriptor<SavedPlace>())) ?? []
        let k = nameKey
        // Deleted here. A new place with the same label (Home, after moving) is posted below in its place.
        for label in set(deletedPlacesKey) {
            for r in remote where k(r.label) == label {
                if let id = r.id { try await send("DELETE", "/api/saved-places", ["id": id]) }
            }
            remote.removeAll { k($0.label) == label }
            update(deletedPlacesKey) { $0.remove(label) }
        }
        let localKeys = Set(local.map { k($0.label) }), remoteKeys = Set(remote.map { k($0.label) })
        for r in remote where !localKeys.contains(k(r.label)) {
            ctx.insert(SavedPlace(label: r.label, address: r.address, lat: r.lat, lng: r.lng,
                                  icon: r.icon, sortOrder: r.sortOrder))
        }
        try? ctx.save()
        for l in local where !remoteKeys.contains(k(l.label)) {
            try await send("POST", "/api/saved-places", RemotePlace(
                id: nil, label: l.label, address: l.address, lat: l.lat, lng: l.lng,
                icon: l.icon, sortOrder: l.sortOrder))
        }
    }

    // MARK: Settings

    private nonisolated struct SettingsValues: Codable, Equatable {
        var monthlyBudget: Double, distanceUnit: String, fuelPricePerGallon: Double, defaultPaidBy: String
    }
    private static let settingsAgreedKey = "cloud.settingsAgreed.v1"

    /// Field by field: what changed on the phone since both sides last agreed is pushed, everything else
    /// takes the server's value. It used to push all of the phone's settings every pass, which silently
    /// undid any change made on the web.
    private static func syncSettings(_ ctx: ModelContext) async throws {
        guard let local = (try? ctx.fetch(FetchDescriptor<UserSettings>()))?.first else { return }
        let env: RemoteSettingsEnvelope = try await getJSON("/api/settings")
        // Read after the await, so a change made meanwhile counts as the phone's.
        let mine = SettingsValues(monthlyBudget: local.monthlyBudget, distanceUnit: local.distanceUnit,
                                  fuelPricePerGallon: local.fuelPricePerGallon, defaultPaidBy: local.defaultPaidByRaw)
        let s = env.settings
        let theirs = SettingsValues(monthlyBudget: s.monthlyBudget ?? mine.monthlyBudget,
                                    distanceUnit: s.distanceUnit ?? mine.distanceUnit,
                                    fuelPricePerGallon: s.fuelPricePerGallon ?? mine.fuelPricePerGallon,
                                    defaultPaidBy: s.defaultPaidBy ?? mine.defaultPaidBy)
        let agreed = UserDefaults.standard.data(forKey: settingsAgreedKey)
            .flatMap { try? JSONDecoder().decode(SettingsValues.self, from: $0) }
        var merged = theirs
        if let agreed {
            if mine.monthlyBudget != agreed.monthlyBudget { merged.monthlyBudget = mine.monthlyBudget }
            if mine.distanceUnit != agreed.distanceUnit { merged.distanceUnit = mine.distanceUnit }
            if mine.fuelPricePerGallon != agreed.fuelPricePerGallon { merged.fuelPricePerGallon = mine.fuelPricePerGallon }
            if mine.defaultPaidBy != agreed.defaultPaidBy { merged.defaultPaidBy = mine.defaultPaidBy }
        } else if UserDefaults.standard.bool(forKey: settingsPulledKey) {
            merged = mine   // synced before, by a version that kept no record: the phone was the authority
        }
        if merged != mine {
            local.monthlyBudget = merged.monthlyBudget
            local.distanceUnit = merged.distanceUnit
            local.fuelPricePerGallon = merged.fuelPricePerGallon
            local.defaultPaidByRaw = merged.defaultPaidBy
            try? ctx.save()
        }
        UserDefaults.standard.set(true, forKey: settingsPulledKey)
        if merged != theirs { try await send("PUT", "/api/settings", merged) }
        UserDefaults.standard.set(try? JSONEncoder().encode(merged), forKey: settingsAgreedKey)
    }

    // MARK: Trips — restore

    private static let unknownTripsKey = "cloud.sawUnknownTrips.v1"
    /// The Trips refresh saw a cloud trip this phone doesn't have: look through the whole list next time.
    static func noteUnknownTrips() { UserDefaults.standard.set(true, forKey: unknownTripsKey) }

    private static func restoreTrips(_ ctx: ModelContext) async throws {
        // Cheap probe first: the total, without any bulky columns.
        nonisolated struct Probe: Decodable { let total: Int }
        let probe: Probe = try await getJSON("/api/trips?page=1&pageSize=1")
        status.remoteTripTotal = probe.total

        let local = (try? ctx.fetch(FetchDescriptor<DriveTrip>())) ?? []
        var knownRemote = Set(local.compactMap(\.remoteID))
        // Only a hint: local remoteIDs the server has since deleted (web dashboard) make this
        // undercount, so the page walk below never uses it as its stop condition.
        let missing = probe.total - knownRemote.count - pendingTripDeletes().count
        let walkAll = UserDefaults.standard.bool(forKey: unknownTripsKey)
        // Also walk the cloud list when this phone has trips with no cloud id — an upload that landed
        // on the server but whose reply never got back (weak signal) must be LINKED to its cloud row
        // rather than uploaded a second time.
        let hasUnlinked = local.contains { $0.remoteID == nil }
        guard missing > 0 || hasUnlinked || walkAll else { return }

        // Local trips that never got a remote id but ARE on the server (an upload that succeeded
        // but wasn't recorded) are linked instead of duplicated.
        func key(_ d: Date, _ lat: Double, _ lng: Double) -> String {
            "\(Int(d.timeIntervalSince1970 / 5))|\(Int(lat * 1000))|\(Int(lng * 1000))"
        }
        var unlinked = Dictionary(local.filter { $0.remoteID == nil }.map { (key($0.date, $0.startLat, $0.startLng), $0) },
                                  uniquingKeysWith: { a, _ in a })
        var journeyIDs: [String: UUID] = [:]
        var inserted = 0, page = 1
        let pageSize = 20
        // Newest first. Walk until a whole page holds nothing new (and no unlinked trip is still
        // waiting for its cloud row), or the list is exhausted.
        while (page - 1) * pageSize < probe.total {
            let result: RemoteTripsPage = try await getJSON("/api/trips?full=true&page=\(page)&pageSize=\(pageSize)")
            if result.items.isEmpty { break }
            var newOnPage = 0
            var oldestOnPage = Date.distantFuture
            let deleting = pendingTripDeletes()
            for r in result.items {
                guard let date = parseDate(r.date) else { continue }
                oldestOnPage = min(oldestOnPage, date)
                guard !knownRemote.contains(r.id), !deleting.contains(r.id) else { continue }
                newOnPage += 1
                if let dup = unlinked[key(date, r.startLat, r.startLng)] {
                    dup.remoteID = r.id; dup.synced = true
                    unlinked[key(date, r.startLat, r.startLng)] = nil
                    knownRemote.insert(r.id); inserted += 1
                    // The cloud row exists but may have been created without its track (the reply
                    // that would have triggered the upload never arrived) — queue it.
                    markTrackPending(r.id)
                    // Same for anything edited here since that upload.
                    editSigs[r.id] = staleSig; detailSigs[r.id] = staleSig
                    continue
                }
                insertTrip(r, date: date, journeyIDs: &journeyIDs, into: ctx)
                knownRemote.insert(r.id); inserted += 1
                status.tripsRestoredThisRun += 1
            }
            try? ctx.save()
            saveSigs()
            page += 1
            // Newest first, so once a page reaches back past the oldest unlinked trip its cloud row isn't
            // there. Waiting for every one to be found downloaded the entire history, on every sync, for
            // as long as a single trip was waiting to upload.
            let pastUnlinked = unlinked.values.allSatisfy { $0.date.timeIntervalSince(oldestOnPage) > 60 }
            if !walkAll && newOnPage == 0 && pastUnlinked && inserted >= missing { break }
            await Task.yield()
        }
        UserDefaults.standard.set(false, forKey: unknownTripsKey)
        status.pendingPointDownloads = max(0, status.pendingPointDownloads)
        recomputeLayovers(ctx)
    }

    private static func insertTrip(_ r: RemoteTripFull, date: Date, journeyIDs: inout [String: UUID],
                                   into ctx: ModelContext) {
        // The server stores whole minutes (rounded); the exact end stamp is better when it exists.
        let end = parseDate(r.endDate) ?? date.addingTimeInterval(TimeInterval(r.duration * 60))
        let exact = Int(end.timeIntervalSince(date))
        let seconds = r.endDate != nil && exact > 0 ? exact : r.duration * 60
        let poly: Data? = r.matchedPolyline.flatMap { Data(base64Encoded: $0) }
        let trip = DriveTrip(
            date: date, endDate: end,
            startAddress: r.startAddress, endAddress: r.endAddress,
            startLat: r.startLat, startLng: r.startLng, endLat: r.endLat, endLng: r.endLng,
            distance: r.distance, duration: seconds,
            movingSeconds: r.movingSeconds ?? 0, maxSpeed: r.maxSpeed ?? 0, avgSpeed: r.avgSpeed ?? 0,
            notes: r.notes, name: r.name,
            category: TripCategory(rawValue: r.category ?? "") ?? .other,
            isFavorite: r.isFavorite ?? false, paidBy: r.paidBy ?? PayerGroup.selfKey,
            vehicleName: r.vehicleName, vehicleMpg: r.vehicleMpg,
            estimatedGallons: r.estimatedGallons ?? 0,
            scheduledDeparture: parseDate(r.scheduledDeparture), scheduledArrival: parseDate(r.scheduledArrival),
            matchedFraction: r.matchedFraction ?? 0, usedRouteMatching: r.usedRouteMatching ?? false,
            matchedPolyline: poly, isManualEntry: r.isManualEntry ?? false)
        trip.stops = r.stops ?? []
        if let j = r.journeyId, !j.isEmpty {
            let uuid = UUID(uuidString: j) ?? journeyIDs[j] ?? UUID()
            journeyIDs[j] = uuid
            trip.journeyID = uuid
        }
        trip.legIndex = r.legIndex ?? 0
        trip.legTotal = r.legTotal ?? 1
        trip.divertedFromName = r.divertedFromName
        trip.remoteID = r.id
        trip.synced = true
        // Without a stored snapped route, fall back to the lightweight encoded polyline for display.
        if poly == nil, let enc = r.routeEncoded, !enc.isEmpty {
            let coords = decodePolyline(enc)
            trip.matchedPolyline = try? JSONEncoder().encode(coords.map { [$0.latitude, $0.longitude] })
        }
        ctx.insert(trip)
        // It matches the cloud by definition.
        editSigs[r.id] = editSignature(trip)
        detailSigs[r.id] = detailSignature(trip)
    }

    /// Connection time for restored journey legs = gap since the previous leg ended.
    private static func recomputeLayovers(_ ctx: ModelContext) {
        guard let all = try? ctx.fetch(FetchDescriptor<DriveTrip>(
            predicate: #Predicate { $0.journeyID != nil }, sortBy: [SortDescriptor(\.date)])) else { return }
        let groups = Dictionary(grouping: all, by: { $0.journeyID! })
        for (_, legs) in groups {
            let ordered = legs.sorted { $0.legIndex < $1.legIndex }
            for (i, t) in ordered.enumerated() where t.layoverSeconds == 0 && i > 0 {
                t.layoverSeconds = max(0, Int(t.date.timeIntervalSince(ordered[i - 1].endDate)))
            }
        }
        try? ctx.save()
    }

    // MARK: Track points — restore

    private static func set(_ key: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }
    private static func store(_ s: Set<String>, _ key: String) {
        UserDefaults.standard.set(Array(s), forKey: key)
    }

    /// Remote ids whose "no track in the cloud" answer is still fresh enough to trust.
    private static func noRemotePoints() -> Set<String> {
        let raw = (UserDefaults.standard.dictionary(forKey: noRemotePointsKey) as? [String: Double]) ?? [:]
        let cutoff = Date().timeIntervalSince1970 - noRemotePointsRetry
        return Set(raw.filter { $0.value >= cutoff }.keys)
    }
    private static func rememberNoRemotePoints(_ rid: String) {
        var raw = (UserDefaults.standard.dictionary(forKey: noRemotePointsKey) as? [String: Double]) ?? [:]
        raw[rid] = Date().timeIntervalSince1970
        UserDefaults.standard.set(raw, forKey: noRemotePointsKey)
    }
    private static func forgetNoRemotePoints(_ rid: String) {
        var raw = (UserDefaults.standard.dictionary(forKey: noRemotePointsKey) as? [String: Double]) ?? [:]
        guard raw.removeValue(forKey: rid) != nil else { return }
        UserDefaults.standard.set(raw, forKey: noRemotePointsKey)
    }

    /// Download one trip's track from the cloud (used on demand when a trip is opened, and in batches).
    @discardableResult
    static func restorePoints(for trip: DriveTrip) async -> Bool {
        guard let rid = trip.remoteID, trip.points.isEmpty, !trip.isManualEntry,
              let ctx = trip.modelContext else { return false }
        if noRemotePoints().contains(rid) { return false }
        guard let pts = try? await getJSON("/api/trips/\(rid)/points", as: [RemotePoint].self) else { return false }
        guard pts.count >= 2 else { rememberNoRemotePoints(rid); return false }
        for (i, p) in pts.enumerated() {
            let tp = TrackPoint(seq: p.seq, t: parseDate(p.t) ?? trip.date, lat: p.lat, lng: p.lng,
                                speed: p.speed, course: p.course, accuracy: p.accuracy,
                                altitude: p.altitude, onRoad: p.onRoad)
            tp.trip = trip
            ctx.insert(tp)
            // Let the UI breathe during a big track (thousands of rows) instead of freezing for it.
            if i % 400 == 399 { await Task.yield() }
        }
        try? ctx.save()
        var present = set(pointsPresentKey); present.insert(rid); store(present, pointsPresentKey)
        return true
    }

    private static let pointsPresentKey = "cloud.pointsPresent.v1"

    /// Downloads missing tracks a few trips at a time.
    ///
    /// IMPORTANT for speed: this must never touch `trip.points` for the whole trip list. Reading that
    /// relationship loads every track point of the trip into memory, and the old "which trips have no
    /// points?" filter did it for ALL trips on every sync pass — hundreds of thousands of rows on the
    /// main thread, which is what made the app crawl and lock up. Now trips already known to have (or
    /// not have) a track are remembered by id, and only a bounded handful are inspected per pass.
    private static func restoreMissingPoints(_ ctx: ModelContext, limit: Int) async {
        let none = noRemotePoints()
        var present = set(pointsPresentKey)
        let trips = (try? ctx.fetch(FetchDescriptor<DriveTrip>(
            predicate: #Predicate { $0.remoteID != nil && !$0.isManualEntry },
            sortBy: [SortDescriptor(\.date, order: .reverse)]))) ?? []
        let candidates = trips.filter {
            guard let r = $0.remoteID else { return false }
            return !none.contains(r) && !present.contains(r)
        }
        status.pendingPointDownloads = candidates.count
        var restored = 0, examined = 0
        let maxExamined = limit == .max ? Int.max : 40
        for t in candidates {
            if restored >= limit || examined >= maxExamined { break }
            guard let rid = t.remoteID else { continue }
            examined += 1
            if !t.points.isEmpty { present.insert(rid); continue }   // faults ONE trip, once
            if await restorePoints(for: t) { restored += 1; status.pointsRestoredTrips += 1 }
            status.pendingPointDownloads = max(0, candidates.count - examined)
            await Task.yield()
        }
        store(present, pointsPresentKey)
    }

    // MARK: Track points — upload

    /// Queue a trip's track for upload on the next sync pass.
    static func markTrackPending(_ rid: String) {
        var pending = set(pendingPointUploadsKey); pending.insert(rid); store(pending, pendingPointUploadsKey)
        status.pendingTrackUploads = pending.count
    }

    static func uploadPoints(for trip: DriveTrip) async {
        guard let rid = trip.remoteID else { return }
        let pts = trip.orderedPoints
        guard pts.count >= 2 else { return }
        nonisolated struct Body: Encodable { let points: [RemotePoint] }
        let body = Body(points: pts.enumerated().map { i, p in
            RemotePoint(seq: i, t: stamp(p.t), lat: p.lat, lng: p.lng, speed: p.speed,
                        course: p.course, accuracy: p.accuracy, altitude: p.altitude, onRoad: p.onRoad)
        })
        // Mark it pending BEFORE the request: this POST carries thousands of points and runs right
        // after End Drive, when the phone is about to be pocketed. If iOS suspends or kills the app
        // mid-request, no `catch` ever runs — the pending flag is what makes the next pass retry
        // instead of the track being lost from the cloud for good.
        markTrackPending(rid)
        do {
            try await send("POST", "/api/trips/\(rid)/points", body)
            // Trimmed while this was uploading: leave it pending, the shorter track still has to go up.
            if trip.modelContext == nil || trip.points.count == pts.count {
                update(pendingPointUploadsKey) { $0.remove(rid) }
            }
            forgetNoRemotePoints(rid)
        } catch {
            // Stays pending.
        }
        status.pendingTrackUploads = set(pendingPointUploadsKey).count
    }

    private static func flushPendingPointUploads(_ ctx: ModelContext) async {
        let pending = set(pendingPointUploadsKey)
        status.pendingTrackUploads = pending.count
        guard !pending.isEmpty,
              let trips = try? ctx.fetch(FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.remoteID != nil }))
        else { return }
        var seen: Set<String> = []
        for t in trips {
            guard let rid = t.remoteID, pending.contains(rid), !seen.contains(rid) else { continue }
            seen.insert(rid)
            await uploadPoints(for: t)
            if t.orderedPoints.count < 2 {
                // Nothing to send (manual entry, or the track never made it to this device): drop
                // the flag so it doesn't sit in the queue forever.
                var p = set(pendingPointUploadsKey); p.remove(rid); store(p, pendingPointUploadsKey)
            }
        }
        status.pendingTrackUploads = set(pendingPointUploadsKey).count
    }

    // MARK: Polyline decode (precision 5, matches `Polyline.encode`)

    private static func decodePolyline(_ s: String) -> [CLLocationCoordinate2D] {
        var coords: [CLLocationCoordinate2D] = []
        let bytes = Array(s.utf8)
        var i = 0, lat = 0, lng = 0
        func next() -> Int? {
            var result = 0, shift = 0
            while i < bytes.count {
                let b = Int(bytes[i]) - 63; i += 1
                result |= (b & 0x1f) << shift; shift += 5
                if b < 0x20 { return (result & 1) != 0 ? ~(result >> 1) : (result >> 1) }
            }
            return nil
        }
        while i < bytes.count {
            guard let dLat = next(), let dLng = next() else { break }
            lat += dLat; lng += dLng
            coords.append(CLLocationCoordinate2D(latitude: Double(lat) / 1e5, longitude: Double(lng) / 1e5))
        }
        return coords
    }
}
