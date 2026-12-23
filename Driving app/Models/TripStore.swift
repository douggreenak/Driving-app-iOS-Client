import Foundation
import SwiftData
import CoreLocation
import MapKit

/// Turns a finished recording into a persisted `DriveTrip`: runs map-matching, computes the
/// speed-aware fuel estimate, stores everything locally (source of truth), then best-effort
/// syncs a summary to the web backend. Network failures never lose local data.
@MainActor
enum TripStore {

    /// Trips currently being POSTed. Guards against the detached first-save upload racing a
    /// concurrent `syncPending` (dashboard `.task`, pull-to-refresh) and creating a duplicate
    /// remote row for the same drive.
    private static var uploading: Set<UUID> = []
    private static var lastRemotePull = Date.distantPast

    struct Input {
        var points: [RecordedPoint]
        var startAddress: String
        var endAddress: String
        var category: TripCategory
        /// A `PayerGroup.key`.
        var paidBy: String
        var notes: String?
        var name: String?
        var vehicleName: String?
        var vehicleMpg: Double?
        var scheduledDeparture: Date?
        var scheduledArrival: Date?
        var stops: [RouteStop] = []
        /// Journey linkage — set by `saveJourney` so a multi-stop drive's legs are separate but
        /// linked trips. Nil `journeyID` (the default) marks a standalone trip.
        var journeyID: UUID? = nil
        var legIndex: Int = 0
        var legTotal: Int = 1
        /// Seconds parked before this leg began (a connection), 0 for a first leg / standalone trip.
        var layoverSeconds: Int = 0
        /// Original destination, when the driver diverted away from it mid-drive.
        var divertedFromName: String? = nil
    }

    /// A trip always gets a title: the one the driver gave it, else "To <destination>" (saved-place
    /// label if the drive ended at one, otherwise the street address).
    static func resolvedName(_ given: String?, end: CLLocationCoordinate2D, address: String,
                             context: ModelContext) -> String {
        if let g = given?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty { return g }
        let places = (try? context.fetch(FetchDescriptor<SavedPlace>())) ?? []
        return PlaceNamer.autoTitle(end: end, endAddress: address, in: places)
    }

    /// Returns nil when there was nothing to save or the database write failed. Safe to repeat: a drive
    /// that was already saved (the app died right after saving, then recovered the log) isn't saved twice.
    @discardableResult
    static func save(_ input: Input, context: ModelContext) async -> DriveTrip? {
        let pts = input.points
        guard let first = pts.first, let last = pts.last, pts.count >= 2 else { return nil }
        if let existing = alreadySaved(from: first.t, to: last.t, context: context) {
            if existing.points.count >= pts.count || existing.remoteID != nil {
                existing.journeyID = input.journeyID
                existing.legIndex = input.legIndex
                existing.legTotal = input.legTotal
                existing.layoverSeconds = input.layoverSeconds
                return (try? context.save()) == nil ? nil : existing
            }
            context.delete(existing)  // only part of its track made it to disk — save it again in full
        }

        // Measured distance + speeds from the raw track.
        var meters = 0.0
        for i in 1..<pts.count {
            meters += TrackMath.step(from: pts[i - 1], to: pts[i]) ?? 0
        }
        let miles = meters / 1609.34
        let totalSeconds = Int(last.t.timeIntervalSince(first.t))
        let maxSpeed = pts.map(\.speed).max() ?? 0
        let avgSpeed = totalSeconds > 0 ? miles / (Double(totalSeconds) / 3600) : 0

        // Speed-aware fuel estimate.
        let segments = FuelModel.segments(from: pts)
        let mpg = input.vehicleMpg ?? 25
        let gallons = FuelModel.gallons(segments: segments, ratedMpg: mpg)

        // Map-matching (snap to roads, preserve deviations). Best-effort; raw fallback offline.
        let match = await RouteMatcher.match(points: pts)
        let matchedData = try? JSONEncoder().encode(match.coordinates.map { [$0.latitude, $0.longitude] })

        let trip = DriveTrip(
            date: first.t,
            endDate: last.t,
            startAddress: input.startAddress,
            endAddress: input.endAddress,
            startLat: first.lat, startLng: first.lng,
            endLat: last.lat, endLng: last.lng,
            distance: miles,
            duration: totalSeconds,
            movingSeconds: movingSeconds(pts),
            maxSpeed: maxSpeed,
            avgSpeed: avgSpeed,
            notes: input.notes,
            name: resolvedName(input.name, end: CLLocationCoordinate2D(latitude: last.lat, longitude: last.lng), address: input.endAddress, context: context),
            category: input.category,
            paidBy: input.paidBy,
            vehicleName: input.vehicleName,
            vehicleMpg: input.vehicleMpg,
            estimatedGallons: gallons,
            scheduledDeparture: input.scheduledDeparture,
            scheduledArrival: input.scheduledArrival,
            matchedFraction: match.matchedFraction,
            usedRouteMatching: match.usedRoute,
            matchedPolyline: matchedData
        )
        trip.stops = input.stops
        trip.journeyID = input.journeyID
        trip.legIndex = input.legIndex
        trip.legTotal = input.legTotal
        trip.layoverSeconds = input.layoverSeconds
        trip.divertedFromName = input.divertedFromName
        // The rows below go in over several passes; a sync running in between must not upload the trip
        // with half its track.
        uploading.insert(trip.id)
        defer { uploading.remove(trip.id) }
        context.insert(trip)

        // Attach the full track for playback / analysis.
        for (i, p) in pts.enumerated() {
            let onRoad = i < match.onRoad.count ? match.onRoad[i] : false
            let tp = TrackPoint(seq: i, t: p.t, lat: p.lat, lng: p.lng,
                                speed: p.speed, course: p.course, accuracy: p.accuracy,
                                altitude: p.altitude, onRoad: onRoad)
            tp.trip = trip
            context.insert(tp)
            // A long drive is thousands of rows; inserting them in one go on the main actor froze the
            // app right after "End Drive". Let the UI breathe between batches.
            if i % 300 == 299 { await Task.yield() }
        }

        do { try context.save() } catch { return nil }

        // Best-effort remote sync (does not block; failure leaves the local trip intact/unsynced).
        Task.detached {
            await syncToBackend(trip: trip, displayCoords: match.coordinates)
        }
        return trip
    }

    private static func alreadySaved(from start: Date, to end: Date, context: ModelContext) -> DriveTrip? {
        var d = FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.date == start && $0.endDate == end })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }

    /// Everything needed to log a drive that wasn't GPS-recorded (forgot to hit record, or it
    /// happened before the app was installed) — a start/end, when it actually happened, and a
    /// pre-fetched MapKit route for the distance and display polyline.
    struct ManualInput {
        var date: Date
        var endDate: Date
        var startAddress: String
        var endAddress: String
        var startCoordinate: CLLocationCoordinate2D
        var endCoordinate: CLLocationCoordinate2D
        /// Road distance from a MapKit lookup between the two points — never a real recorded track.
        var distanceMiles: Double
        var routeCoordinates: [CLLocationCoordinate2D]
        var category: TripCategory
        /// A `PayerGroup.key`.
        var paidBy: String
        var notes: String?
        var name: String?
        var vehicleName: String?
        var vehicleMpg: Double?
        var scheduledDeparture: Date?
        var scheduledArrival: Date?
        /// Intermediate stops carried over when the missed drive was logged against a scheduled
        /// drive that has any — empty for a plain start→end entry.
        var stops: [RouteStop] = []
    }

    /// Log a drive after the fact: no track points, so no map-matching — the distance is whatever
    /// MapKit route the caller already looked up, and speed/fuel are estimated from that distance
    /// spread evenly across the entered departure→arrival, exactly like `RoutePredictView`'s
    /// per-leg estimate. Marked `isManualEntry` so it displays everywhere as "not a recorded drive".
    @discardableResult
    static func saveManual(_ input: ManualInput, context: ModelContext) async -> DriveTrip? {
        guard input.endDate > input.date, input.distanceMiles > 0 else { return nil }
        let seconds = Int(input.endDate.timeIntervalSince(input.date))
        let avgMph = seconds > 0 ? input.distanceMiles / (Double(seconds) / 3600) : 0
        let mpg = input.vehicleMpg ?? 25
        let gallons = input.distanceMiles / FuelModel.mpg(atMph: avgMph, ratedMpg: mpg)
        let matchedData = try? JSONEncoder().encode(input.routeCoordinates.map { [$0.latitude, $0.longitude] })

        let trip = DriveTrip(
            date: input.date,
            endDate: input.endDate,
            startAddress: input.startAddress,
            endAddress: input.endAddress,
            startLat: input.startCoordinate.latitude, startLng: input.startCoordinate.longitude,
            endLat: input.endCoordinate.latitude, endLng: input.endCoordinate.longitude,
            distance: input.distanceMiles,
            duration: seconds,
            // No real track to distinguish stopped-vs-moving time — assume the same ~85% moving
            // fraction used for seeded sample data elsewhere in the app.
            movingSeconds: Int(Double(seconds) * 0.85),
            maxSpeed: avgMph,
            avgSpeed: avgMph,
            notes: input.notes,
            name: resolvedName(input.name, end: input.endCoordinate, address: input.endAddress, context: context),
            category: input.category,
            paidBy: input.paidBy,
            vehicleName: input.vehicleName,
            vehicleMpg: input.vehicleMpg,
            estimatedGallons: gallons,
            scheduledDeparture: input.scheduledDeparture,
            scheduledArrival: input.scheduledArrival,
            matchedFraction: 0,
            usedRouteMatching: false,
            matchedPolyline: matchedData,
            isManualEntry: true
        )
        trip.stops = input.stops
        context.insert(trip)
        try? context.save()

        // Best-effort remote sync, same as a recorded trip.
        Task.detached {
            await syncToBackend(trip: trip, displayCoords: input.routeCoordinates)
        }
        return trip
    }

    /// Persist a finished multi-stop drive as several separate, **linked** trips — one per leg —
    /// sharing a `journeyID`. Each leg is a plain A→B trip: map-matched and synced independently
    /// (the backend just sees N trips); the journey link is a local grouping so the drives read as
    /// "separate trips that are linked" rather than one trip with pauses. Falls back to a single
    /// standalone trip when there's only one leg.
    @discardableResult
    static func saveJourney(_ legs: [Input], context: ModelContext) async -> [DriveTrip] {
        guard legs.count > 1 else {
            if let only = legs.first, let t = await save(only, context: context) { return [t] }
            return []
        }
        let journeyID = UUID()
        var saved: [DriveTrip] = []
        for (i, leg) in legs.enumerated() {
            var input = leg
            input.journeyID = journeyID
            input.legIndex = i
            input.legTotal = legs.count
            if let trip = await save(input, context: context) { saved.append(trip) }
        }
        return saved
    }

    /// After a leg is deleted from a journey, renumber the surviving siblings so their `legIndex` /
    /// `legTotal` stay correct (no "Leg 1 of 3" when only two remain). If only one leg is left it's
    /// demoted to a standalone trip — a journey of one is not a journey. No-op for a nil id.
    static func renumberJourney(_ journeyID: UUID?, context: ModelContext) {
        guard let jid = journeyID else { return }
        let desc = FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.journeyID == jid },
                                              sortBy: [SortDescriptor(\.legIndex)])
        guard let legs = try? context.fetch(desc) else { return }
        if legs.count <= 1 {
            for t in legs { t.journeyID = nil; t.legIndex = 0; t.legTotal = 1; t.layoverSeconds = 0 }
        } else {
            for (i, t) in legs.enumerated() {
                t.legIndex = i; t.legTotal = legs.count
                // Connection time = gap since the previous surviving leg ended (a deleted leg in
                // between merges into it); the first leg has no connection.
                t.layoverSeconds = i == 0 ? 0 : max(0, Int(t.date.timeIntervalSince(legs[i - 1].endDate)))
            }
        }
        try? context.save()
    }

    /// Trim a recorded trip to the point range `keepStart...keepEnd`, discarding the track outside
    /// it — for when you forget to stop tracking (a stationary tail) or start it late. Deletes the
    /// removed `TrackPoint`s, recomputes every derived stat (distance, duration, speeds, moving time,
    /// speed-aware fuel, start/end coords + times), re-snaps the display polyline, re-labels any
    /// endpoint that moved, and best-effort pushes the new geometry to the web copy. Destructive.
    @discardableResult
    static func applyTrim(trip: DriveTrip, keepStart: Int, keepEnd: Int, context: ModelContext) async -> Bool {
        let ordered = trip.orderedPoints
        guard ordered.count >= 2 else { return false }
        let lo = max(0, min(keepStart, ordered.count - 2))
        let hi = max(lo + 1, min(keepEnd, ordered.count - 1))
        let kept = Array(ordered[lo...hi])
        guard kept.count >= 2 else { return false }
        let trimmedStart = lo > 0
        let trimmedEnd = hi < ordered.count - 1
        guard trimmedStart || trimmedEnd else { return false }  // nothing to do

        // Drop the removed points and reindex the survivors so `seq` stays contiguous.
        for (idx, tp) in ordered.enumerated() where idx < lo || idx > hi { context.delete(tp) }
        for (i, tp) in kept.enumerated() { tp.seq = i }

        // Recompute stats from the kept track (mirrors the save-time math).
        let recorded = kept.map {
            RecordedPoint(t: $0.t, coordinate: $0.coordinate, speed: $0.speed,
                          course: $0.course, accuracy: $0.accuracy, altitude: $0.altitude)
        }
        let first = recorded.first!, last = recorded.last!
        var meters = 0.0
        for i in 1..<recorded.count {
            meters += TrackMath.step(from: recorded[i - 1], to: recorded[i]) ?? 0
        }
        let miles = meters / 1609.34
        let secs = Int(last.t.timeIntervalSince(first.t))
        trip.date = first.t
        trip.endDate = last.t
        trip.distance = miles
        trip.duration = secs
        trip.movingSeconds = movingSeconds(recorded)
        trip.maxSpeed = recorded.map(\.speed).max() ?? 0
        trip.avgSpeed = secs > 0 ? miles / (Double(secs) / 3600) : 0
        trip.startLat = first.lat; trip.startLng = first.lng
        trip.endLat = last.lat; trip.endLng = last.lng
        let mpg = trip.vehicleMpg ?? 25
        trip.estimatedGallons = FuelModel.gallons(segments: FuelModel.segments(from: recorded), ratedMpg: mpg)

        // Re-snap the display polyline to the shorter track — but ONLY apply a successful match.
        // A failed re-match (offline / directions error) returns a raw fallback; writing it would
        // permanently wipe this trip's existing road-snapping, per the rule that a failed
        // network-only step must never degrade local data. On failure, drop the now-stale snapped
        // polyline (it still covered the trimmed-away tail) so the map shows the trimmed raw track,
        // and keep the existing matchedFraction / usedRouteMatching / per-point onRoad flags.
        let match = await RouteMatcher.match(points: recorded)
        if match.usedRoute {
            trip.matchedFraction = match.matchedFraction
            trip.usedRouteMatching = true
            trip.matchedPolyline = try? JSONEncoder().encode(match.coordinates.map { [$0.latitude, $0.longitude] })
            for (i, tp) in kept.enumerated() {
                tp.onRoad = i < match.onRoad.count ? match.onRoad[i] : false
            }
        } else {
            trip.matchedPolyline = nil
        }

        // Re-label endpoints that moved (best-effort geocode).
        if trimmedStart, let name = await reverseGeocode(first.coordinate) { trip.startAddress = name }
        if trimmedEnd, let name = await reverseGeocode(last.coordinate) { trip.endAddress = name }

        try? context.save()

        // Push the new times, stats, geometry and the shorter track to the cloud copy. The track is queued
        // and the edit fingerprint is stale until then, so whatever fails now goes out with a later sync.
        if let remoteID = trip.remoteID {
            CloudSync.markTrackPending(remoteID)
            await CloudSync.pushEdits(for: trip)
            await CloudSync.uploadPoints(for: trip)
        }
        return true
    }

    private static func reverseGeocode(_ coord: CLLocationCoordinate2D) async -> String? {
        let loc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        guard let req = MKReverseGeocodingRequest(location: loc) else { return nil }
        if let items = try? await req.mapItems, let name = items.first?.name, !name.isEmpty { return name }
        return nil
    }

    /// Retroactively update every past trip in a car when its name or MPG changes: re-point the
    /// trips to the (possibly new) name and, if `newMpg` is given, rescale their fuel estimates to it.
    /// This keeps the gas-used and paid-by-cost numbers consistent across the whole history.
    ///
    /// The estimate is miles ÷ (rated MPG × a speed factor), so a new rated MPG just scales it.
    /// Recomputing it from the track loaded every GPS point of every trip in the car on the main thread.
    static func updateTripsForVehicle(oldName: String, newName: String, newMpg: Double?, context: ModelContext) {
        let descriptor = FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.vehicleName == oldName })
        guard let trips = try? context.fetch(descriptor), !trips.isEmpty else { return }
        for trip in trips {
            trip.vehicleName = newName
            guard let mpg = newMpg, mpg > 0 else { continue }
            let old = trip.vehicleMpg ?? 25  // what estimates use when no MPG is known
            if trip.estimatedGallons > 0, old > 0 {
                trip.estimatedGallons *= old / mpg
            } else {
                trip.estimatedGallons = trip.distance / FuelModel.mpg(atMph: trip.avgSpeed, ratedMpg: mpg)
            }
            trip.vehicleMpg = mpg
        }
        try? context.save()
    }

    /// One-time backfill of `paidBy` onto trips that were synced before the server had the column
    /// (their remote rows all defaulted to SELF). PATCHes each already-synced trip's real payer by
    /// its remote id — non-destructive (never creates or deletes) and idempotent. Only marks itself
    /// done once every PATCH has succeeded, so it safely retries after a network failure.
    static func backfillPaidBy(context: ModelContext) async {
        let doneKey = "didBackfillTripPaidBy.v1"
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        guard let trips = try? context.fetch(FetchDescriptor<DriveTrip>()) else { return }
        var allSucceeded = true
        for trip in trips where trip.synced {
            guard let remoteID = trip.remoteID else { continue }
            do { try await APIClient.patchTripPaidBy(id: remoteID, paidBy: trip.paidByRaw) }
            catch { allSucceeded = false }
        }
        if allSucceeded { UserDefaults.standard.set(true, forKey: doneKey) }
    }

    /// Push a trip's edited stops to its already-synced remote row (best-effort). No-op if the trip
    /// hasn't synced yet — its stops go up with the initial create instead.
    static func syncStops(for trip: DriveTrip) async {
        guard let remoteID = trip.remoteID else { return }
        try? await APIClient.patchTripStops(id: remoteID, stops: trip.stops)
    }

    /// Push any locally-recorded trips that haven't reached the backend yet. The phone is the
    /// source of truth, so a "pull to refresh" flushes outstanding uploads rather than fetching.
    /// Safe to call repeatedly — only unsynced trips are sent. Returns the number newly synced.
    @discardableResult
    static func syncPending(context: ModelContext) async -> Int {
        (try? await uploadPending(context: context)) ?? 0
    }

    /// Uploads every trip that isn't in the cloud yet. Throws the first failure (after trying them
    /// all) so Settings can show *why* something isn't uploading instead of failing silently.
    @discardableResult
    static func uploadPending(context: ModelContext) async throws -> Int {
        let descriptor = FetchDescriptor<DriveTrip>(predicate: #Predicate { !$0.synced })
        guard let pending = try? context.fetch(descriptor), !pending.isEmpty else {
            CloudSyncStatus.shared.pendingUploads = 0
            return 0
        }
        CloudSyncStatus.shared.pendingUploads = pending.count
        var synced = 0
        var firstError: Error?
        for trip in pending {
            // Deleted during an earlier iteration's await, or being uploaded by another path.
            guard !trip.isDeleted, trip.modelContext != nil, !uploading.contains(trip.id), !trip.synced else { continue }
            do { if try await upload(trip) { synced += 1 } } catch { firstError = firstError ?? error }
        }
        CloudSyncStatus.shared.pendingUploads = max(0, pending.count - synced)
        if let firstError { throw firstError }
        return synced
    }

    /// Pull down edits made on the web dashboard to fields it can actually change — category,
    /// notes, favorite, and payer — for trips this phone already has. This deliberately does NOT
    /// create local trips for remote rows the phone doesn't recognize, and never deletes a local
    /// trip: a server `APITrip` carries only the lightweight summary fields (see its doc comment),
    /// none of the track, speed stats, or map-matching that make a *recorded* trip what it is — the
    /// phone is the source of truth for that, by design (see the `syncPending`/`syncToBackend` doc
    /// comments). Without this, "pull to refresh" on Trips could never reflect a change made
    /// anywhere but this phone, no matter how many times you pulled.
    @discardableResult
    static func pullRemoteEdits(context: ModelContext, force: Bool = false) async -> Int {
        // Tab switches fire this constantly (it downloads and decodes the whole trip list); once every
        // 30 s is plenty unless the user explicitly pulled to refresh.
        if !force, Date().timeIntervalSince(lastRemotePull) < 90 { return 0 }
        lastRemotePull = Date()
        // Push the phone's own edits first, so the cloud's older copy can never revert them.
        try? await CloudSync.pushLocalEdits(context)
        guard let remote = try? await APIClient.fetchTrips(), !remote.isEmpty else { return 0 }
        guard let local = try? context.fetch(FetchDescriptor<DriveTrip>()) else { return 0 }
        // `uniqueKeysWithValues:` traps with a fatalError on a duplicate key. Two local trips sharing
        // a `remoteID` should be impossible given `syncPending`/`syncToBackend`'s `uploading` guard,
        // but a hard crash on every pull-to-refresh is a bad way to find out that guard ever slipped
        // — prefer the first match and keep going instead.
        let byRemoteID = Dictionary(local.compactMap { t in t.remoteID.map { ($0, t) } }, uniquingKeysWith: { a, _ in a })
        var updated = 0
        for r in remote {
            guard let trip = byRemoteID[r.id] else {
                if !CloudSync.pendingTripDeletes().contains(r.id) { CloudSync.noteUnknownTrips() }
                continue
            }
            // A phone-side edit whose PATCH hasn't landed yet (offline, server error, the PATCH
            // timing out while this GET got through) must not be overwritten by the cloud's older
            // copy — that would revert it AND fingerprint the reverted state as in-sync, so the
            // user's change would never be sent again.
            if CloudSync.hasUnpushedEdit(trip) { continue }
            var changed = false
            if trip.categoryRaw != r.category { trip.categoryRaw = r.category; changed = true }
            if trip.notes != r.notes { trip.notes = r.notes; changed = true }
            if trip.isFavorite != r.isFavorite { trip.isFavorite = r.isFavorite; changed = true }
            if let paidBy = r.paidBy, trip.paidByRaw != paidBy { trip.paidByRaw = paidBy; changed = true }
            if changed { updated += 1; CloudSync.recordEditSignature(trip) }
        }
        if updated > 0 { try? context.save() }
        return updated
    }

    private static func movingSeconds(_ pts: [RecordedPoint]) -> Int {
        guard pts.count >= 2 else { return 0 }
        var s = 0.0
        for i in 1..<pts.count {
            // Use the interval's representative speed (average of its endpoints) so a pure idle
            // interval isn't counted, while genuine accel/decel intervals are.
            let avg = (pts[i].speed + pts[i - 1].speed) / 2
            if avg > 3 {
                s += pts[i].t.timeIntervalSince(pts[i - 1].t)
            }
        }
        return Int(s)
    }

    private static func syncToBackend(trip: DriveTrip, displayCoords: [CLLocationCoordinate2D]) async {
        // Skip if this trip is already being uploaded (or has been) by another path.
        guard !trip.isDeleted, trip.modelContext != nil, !trip.synced, !uploading.contains(trip.id) else { return }
        _ = try? await upload(trip, routeCoords: displayCoords)
    }

    /// Create the trip's cloud row and send its track. Returns false if the trip was deleted meanwhile.
    private static func upload(_ trip: DriveTrip, routeCoords: [CLLocationCoordinate2D]? = nil) async throws -> Bool {
        let id = trip.id
        uploading.insert(id)
        defer { uploading.remove(id) }
        let sent = CloudSync.snapshot(trip)
        var create = makeCreate(for: trip, routeCoords: routeCoords)
        let hasDiversion = create.divertedFromName != nil
        var complete = true
        let remote: APITrip
        do {
            remote = try await APIClient.createTrip(create)
        } catch APIClient.APIError.http(422) where create.vehicleName != nil {
            // The server refuses a car it doesn't know (deleted or renamed since the drive). Create the
            // trip without it; the details that follow carry the name.
            create.vehicleName = nil
            complete = false
            remote = try await APIClient.createTrip(create)
        }
        if hasDiversion, APIClient.serverStoresTripDetails != true { complete = false }
        guard !trip.isDeleted, trip.modelContext != nil else {
            // Deleted here while it was uploading: take the new cloud row away again, or the next sync
            // would restore the trip from it.
            await CloudSync.deleteRemoteTrip(remote.id)
            return false
        }
        trip.remoteID = remote.id
        trip.synced = true
        // Persist right away so an app kill before SwiftData's autosave can't upload it twice.
        try? trip.modelContext?.save()
        CloudSync.recordCreated(remote.id, sent: sent, includesDetails: complete)
        await CloudSync.uploadPoints(for: trip)
        return true
    }

    /// The full-fidelity create payload for a trip — every field the backend stores, so the cloud
    /// copy can fully restore it (track points go separately via `CloudSync.uploadPoints`).
    static func makeCreate(for trip: DriveTrip, routeCoords: [CLLocationCoordinate2D]? = nil) -> APITripCreate {
        let f = ISO8601DateFormatter()
        var c = APITripCreate(
            date: f.string(from: trip.date),
            startAddress: trip.startAddress,
            endAddress: trip.endAddress,
            startLat: trip.startLat, startLng: trip.startLng,
            endLat: trip.endLat, endLng: trip.endLng,
            distance: trip.distance,
            // Round to the nearest minute (not truncate) so a 90s trip reports 2 min, not 1.
            duration: max(1, (trip.duration + 30) / 60),
            notes: trip.notes,
            category: trip.categoryRaw,
            paidBy: trip.paidByRaw,
            stops: trip.stops,
            routeEncoded: Polyline.encode(routeCoords ?? trip.displayCoordinates))
        c.endDate = f.string(from: trip.endDate)
        c.movingSeconds = trip.movingSeconds
        c.maxSpeed = trip.maxSpeed
        c.avgSpeed = trip.avgSpeed
        c.name = trip.name
        c.matchedPolyline = trip.matchedPolyline?.base64EncodedString()
        c.matchedFraction = trip.matchedFraction
        c.usedRouteMatching = trip.usedRouteMatching
        c.isFavorite = trip.isFavorite
        c.vehicleName = trip.vehicleName
        c.vehicleMpg = trip.vehicleMpg
        c.estimatedGallons = trip.estimatedGallons
        c.scheduledDeparture = trip.scheduledDeparture.map { f.string(from: $0) }
        c.scheduledArrival = trip.scheduledArrival.map { f.string(from: $0) }
        c.journeyId = trip.journeyID?.uuidString
        c.legIndex = trip.legIndex
        c.legTotal = trip.legTotal
        c.isManualEntry = trip.isManualEntry
        c.divertedFromName = trip.divertedFromName
        return c
    }
}
