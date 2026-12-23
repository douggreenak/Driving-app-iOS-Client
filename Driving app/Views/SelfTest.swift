#if DEBUG
import SwiftUI
import SwiftData
import CoreLocation

/// Checks of the logic that must never lose a drive or an edit. Run in the simulator with
/// `UITEST_SCREEN=selftest` and `DRIVE_API_BASE_URL` set to a local mock server that also answers
/// `/_reset`, `/_set` and `/_state`. Refuses to run against the live server. Results are shown on
/// screen and printed (`SELFTEST PASS/FAIL …`).
struct SelfTestView: View {
    let container: ModelContainer
    @State private var lines: [String] = []
    @State private var finished = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(finished ? "Finished" : "Running…").font(.headline)
                ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                    Text(l).font(.caption.monospaced()).foregroundStyle(l.hasPrefix("PASS") ? .green : .red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .background(.black)
        .task {
            guard APIClient.effectiveBaseURL != APIClient.baseURL else { lines = ["FAIL needs a mock server"]; return }
            await run()
            finished = true
            NSLog("SELFTEST DONE %d failed", lines.filter { $0.hasPrefix("FAIL") }.count)
        }
    }

    private var ctx: ModelContext { container.mainContext }

    private func check(_ name: String, _ ok: Bool) {
        lines.append((ok ? "PASS " : "FAIL ") + name)
        NSLog("SELFTEST %@ %@", ok ? "PASS" : "FAIL", name)
    }

    private func run() async {
        drivesOnDisk()
        calculations()
        await saving()
        await carsAndPlaces()
        await settingsAndPayers()
        await tripEdits()
        await scheduled()
        await restore()
    }

    // MARK: Helpers

    private func reset(keepSynced: Bool = false) async {
        for t in all(DriveTrip.self) { ctx.delete(t) }
        for v in all(Vehicle.self) { ctx.delete(v) }
        for p in all(SavedPlace.self) { ctx.delete(p) }
        for d in all(ScheduledDrive.self) { ctx.delete(d) }
        try? ctx.save()
        _ = try? await APIClient.request("POST", "/_reset", body: nil)
    }
    private func all<T: PersistentModel>(_ type: T.Type) -> [T] { (try? ctx.fetch(FetchDescriptor<T>())) ?? [] }
    private func set(_ o: [String: Any]) async {
        _ = try? await APIClient.request("POST", "/_set", body: try? JSONSerialization.data(withJSONObject: o))
    }
    private func server() async -> [String: Any] {
        guard let d = try? await APIClient.request("GET", "/_state", body: nil) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
    }
    private func rows(_ key: String) async -> [[String: Any]] { (await server())[key] as? [[String: Any]] ?? [] }
    private func sync() async { await CloudSync.run(context: ctx, force: true) }

    private func fixes(_ n: Int, at start: Date = Date().addingTimeInterval(-3600), lat: Double = 61.2) -> [RecordedPoint] {
        (0..<n).map { RecordedPoint(t: start.addingTimeInterval(Double($0) * 5),
                                    coordinate: .init(latitude: lat + Double($0) * 0.0005, longitude: -149.9),
                                    speed: 25, course: 0, accuracy: 5) }
    }
    private func input(_ pts: [RecordedPoint], vehicle: String? = nil) -> TripStore.Input {
        .init(points: pts, startAddress: "A", endAddress: "B", category: .work, paidBy: "SELF", notes: nil,
              name: "Test", vehicleName: vehicle, vehicleMpg: 25, scheduledDeparture: nil, scheduledArrival: nil)
    }
    private func plainTrip(hoursAgo: Double, lat: Double = 61.2) -> DriveTrip {
        let d = Date().addingTimeInterval(-hoursAgo * 3600)
        let t = DriveTrip(date: d, endDate: d.addingTimeInterval(600), startAddress: "A", endAddress: "B",
                          startLat: lat, startLng: -149.9, endLat: 61.3, endLng: -149.8, distance: 5, duration: 600,
                          name: "T", estimatedGallons: 0.2)
        ctx.insert(t)
        return t
    }

    // MARK: Checks

    private func drivesOnDisk() {
        while DriveLogger.recover() != nil { DriveLogger().finish() }
        let a = DriveLogger(), b = DriveLogger()
        a.begin(meta: .init(start: .now, category: "WORK", tripName: "first"))
        fixes(3).forEach(a.append)
        // The app was killed here; another drive starts without anyone answering the recovery prompt.
        b.begin(meta: .init(start: .now, category: "WORK", tripName: "second"))
        fixes(2).forEach(b.append)
        b.finish()
        let back = DriveLogger.recover()
        check("#3 starting a drive keeps the unsaved one", back?.meta.tripName == "first" && back?.points.count == 3)
        DriveLogger().finish()

        let c = DriveLogger()
        c.begin(meta: .init(start: .now, category: "WORK", tripName: "saving"))
        fixes(4).forEach(c.append)
        let token = c.stash()
        check("#2 log being saved isn't offered for recovery", token != nil && DriveLogger.recover() == nil)
        DriveLogger.finishPending(token, saved: false)
        check("#2 a failed save can be recovered", DriveLogger.recover()?.points.count == 4)
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? Data("{\"sta".utf8).write(to: dir.appendingPathComponent("active-drive.meta.json"))
        check("#4 damaged details file still recovers the track", DriveLogger.recover()?.points.count == 4)
        DriveLogger().finish()
        check("nothing left behind", DriveLogger.recover() == nil)
    }

    private func calculations() {
        check("#20 gap of 700 m in 20 s counts", TrackMath.isPlausible(meters: 700, seconds: 20))
        check("#20 jump of 400 m in 1 s doesn't", !TrackMath.isPlausible(meters: 400, seconds: 1))

        let cal = Calendar.current
        let day = cal.startOfDay(for: .now)
        let late = cal.date(bySettingHour: 23, minute: 50, second: 0, of: day.addingTimeInterval(-3 * 86400))!
        let d = ScheduledDrive(title: "Night", startAddress: "A", endAddress: "B", startLat: 0, startLng: 0, endLat: 1, endLng: 1,
                               departure: late, estimatedTravelTime: 600, scheduledArrival: late.addingTimeInterval(600), repeatRule: .daily)
        let gap = d.launchDeparture(now: day.addingTimeInterval(600)).timeIntervalSince(day)
        check("#16 11:50 PM drive started at 12:10 AM is 20 min late", abs(gap + 600) < 1)

        let v = (0..<5000).map { $0 == 3333 ? 99.0 : ($0 == 1234 ? -5 : 30) }
        let idx = Downsample.indices(count: v.count, limit: 400) { v[$0] }
        check("#24 #26 chart keeps peaks, order and limit",
              idx.count <= 400 && idx.contains(3333) && idx.contains(1234) && idx.first == 0 && idx.last == 4999 && idx == idx.sorted())

        let trail = TrailCache()
        var pts = fixes(1)
        for p in fixes(1000).dropFirst() { pts.append(p); _ = trail.update(with: pts) }
        let one = trail.update(with: pts), two = trail.update(with: pts + [fixes(1001).last!])
        check("#25 finished trail pieces are reused", one.count > 3 && zip(one.dropLast(), two).allSatisfy { $0.line === $1.line })

        let early = plainTrip(hoursAgo: 2)
        early.scheduledArrival = early.endDate.addingTimeInterval(1200)
        check("#21 early is on time", DrivingStats(trips: [early], fillUps: [:]).onTimeCount == 1)
        ctx.delete(early)
    }

    private func saving() async {
        await reset()
        let pts = fixes(60)
        let a = await TripStore.save(input(pts), context: ctx)
        let b = await TripStore.save(input(pts), context: ctx)
        check("#2 saving the same drive twice makes one trip", a != nil && a?.id == b?.id && all(DriveTrip.self).count == 1)
        try? await Task.sleep(for: .seconds(2))
        await sync()
        let s = await server()
        check("uploaded once, with its track", (s["trips"] as? [Any])?.count == 1
              && ((s["points"] as? [String: [Any]])?.values.first?.count == 60))

        let t = plainTrip(hoursAgo: 9)
        t.vehicleName = "Car"; t.vehicleMpg = 20; t.estimatedGallons = 2
        TripStore.updateTripsForVehicle(oldName: "Car", newName: "Van", newMpg: nil, context: ctx)
        let kept = t.estimatedGallons == 2 && t.vehicleName == "Van"
        TripStore.updateTripsForVehicle(oldName: "Van", newName: "Van", newMpg: 40, context: ctx)
        check("#23 rename keeps fuel, MPG change rescales it", kept && abs(t.estimatedGallons - 1) < 1e-9 && t.vehicleMpg == 40)
    }

    private func carsAndPlaces() async {
        await reset()
        let car = Vehicle(name: "Old", avgMpg: 30), gone = Vehicle(name: "Gone")
        let place = SavedPlace(label: "Gym", address: "1 St", lat: 1, lng: 1)
        ctx.insert(car); ctx.insert(gone); ctx.insert(place)
        await sync()
        let id = (await rows("vehicles")).first { $0["name"] as? String == "Old" }?["id"] as? String
        car.name = "New"; CloudSync.vehicleRenamed(from: "Old", to: "New")
        CloudSync.vehicleDeleted("Gone"); ctx.delete(gone)
        CloudSync.placeDeleted("Gym"); ctx.delete(place)
        try? ctx.save()
        await sync(); await sync()
        let cloud = await rows("vehicles"), cloudPlaces = await rows("saved-places")
        check("#8 deleted car and place stay deleted", all(Vehicle.self).map(\.name) == ["New"] && all(SavedPlace.self).isEmpty
              && cloudPlaces.isEmpty)
        check("#8 renamed car keeps its cloud row", cloud.count == 1 && cloud[0]["name"] as? String == "New" && cloud[0]["id"] as? String == id)
    }

    private func settingsAndPayers() async {
        await reset()
        let s = all(UserSettings.self).first ?? { let n = UserSettings(); ctx.insert(n); return n }()
        await sync()
        s.monthlyBudget = 120
        var remote = (await server())["settings"] as? [String: Any] ?? [:]
        remote["fuelPricePerGallon"] = 4.5
        await set(["settings": remote])
        await sync()
        remote = (await server())["settings"] as? [String: Any] ?? [:]
        check("#10 phone and web settings changes both survive", s.fuelPricePerGallon == 4.5 && s.monthlyBudget == 120
              && remote["monthlyBudget"] as? Double == 120 && remote["fuelPricePerGallon"] as? Double == 4.5)

        // The built-ins are only seeded on an install's first launch; this database is new every run.
        let g = all(PayerGroup.self).first { $0.key == "PARENTS" } ?? {
            let n = PayerGroup(key: "PARENTS", name: "Parents", icon: "person.2.fill", colorName: "orange", sortOrder: 1, isBuiltIn: true)
            ctx.insert(n)
            return n
        }()
        await sync()
        let old = g.name
        g.name = "Mom"
        await sync()
        let sent = (await rows("payer-groups")).first { $0["key"] as? String == "PARENTS" }?["name"] as? String
        var groups = await rows("payer-groups")
        for i in groups.indices where groups[i]["key"] as? String == "PARENTS" { groups[i]["name"] = "Dad" }
        await set(["payer-groups": groups])
        await sync()
        check("#8 payer rename goes both ways", sent == "Mom" && g.name == "Dad")
        g.name = old
    }

    private func tripEdits() async {
        await reset()
        // Edited, and deleted, while the upload is still running.
        await set(["opt": ["delay": 2]])
        let t = plainTrip(hoursAgo: 3)
        try? ctx.save()
        let running = Task { await sync() }
        try? await Task.sleep(for: .seconds(1))
        t.notes = "edited"; try? ctx.save()
        await running.value
        await set(["opt": [String: Any]()])
        await sync()
        check("#9 edit made during upload reaches the cloud", (await rows("trips")).first?["notes"] as? String == "edited")

        await set(["opt": ["delay": 2]])
        let doomed = plainTrip(hoursAgo: 6)
        try? ctx.save()
        let again = Task { await sync() }
        try? await Task.sleep(for: .seconds(1))
        ctx.delete(doomed); try? ctx.save()
        await again.value
        await set(["opt": [String: Any]()])
        await sync()
        let left = await rows("trips").count
        check("#7 #9 trip deleted during upload stays deleted", all(DriveTrip.self).count == 1 && left == 1)

        // An older server ignores the details; they must be sent again once it understands them.
        await set(["opt": ["old": true]])
        let arrival = t.endDate.addingTimeInterval(-300)
        t.scheduledArrival = arrival; t.name = "Renamed"
        await sync()
        await set(["opt": [String: Any]()])
        // Any reply from the updated server shows it now understands them.
        t.notes = "again"
        await CloudSync.pushEdits(for: t)
        await sync()
        let row = (await rows("trips")).first
        check("#12 schedule and title reach an updated server", row?["name"] as? String == "Renamed"
              && parseDate(row?["scheduledArrival"] as? String).map { abs($0.timeIntervalSince(arrival)) < 1.1 } == true)
        t.scheduledArrival = nil
        await sync()
        let cleared = (await rows("trips")).first?["scheduledArrival"]
        check("#12 removing the schedule reaches it too", cleared is NSNull)

        let long = await TripStore.save(input(fixes(80, at: Date().addingTimeInterval(-40000))), context: ctx)
        try? await Task.sleep(for: .seconds(2))
        await sync()
        if let long, let id = long.remoteID {
            _ = await TripStore.applyTrim(trip: long, keepStart: 10, keepEnd: 49, context: ctx)
            let s = await server()
            let r = (s["trips"] as? [[String: Any]])?.first { $0["id"] as? String == id }
            check("#11 trim updates the cloud track and end time", (s["points"] as? [String: [Any]])?[id]?.count == 40
                  && parseDate(r?["endDate"] as? String).map { abs($0.timeIntervalSince(long.endDate)) < 1.1 } == true)
        } else { check("#11 trim setup", false) }
        await reset()
        let v = plainTrip(hoursAgo: 4); v.vehicleName = "Sold"
        await sync()
        check("#8 trip in a car the server doesn't know still uploads", (await rows("trips")).first?["vehicleName"] as? String == "Sold")
    }

    private func scheduled() async {
        await reset()
        let dep = Date().addingTimeInterval(86400)
        ctx.insert(ScheduledDrive(title: "S", startAddress: "A", endAddress: "B", startLat: 1, startLng: 1, endLat: 2, endLng: 2,
                                  departure: dep, estimatedTravelTime: 600, scheduledArrival: dep.addingTimeInterval(600)))
        try? ctx.save()
        await set(["opt": ["dropReply": ["POST /api/scheduled"]]])
        await ScheduledDriveStore.sync(context: ctx)
        await set(["opt": ["fail": ["GET /api/scheduled"]]])
        await ScheduledDriveStore.sync(context: ctx)
        await set(["opt": [String: Any]()])
        await ScheduledDriveStore.sync(context: ctx)
        check("#13 lost reply doesn't duplicate a schedule", (await rows("scheduled")).count == 1
              && all(ScheduledDrive.self).count == 1 && all(ScheduledDrive.self).first?.remoteID != nil)
    }

    private func restore() async {
        await reset()
        let iso = ISO8601DateFormatter()
        func row(_ i: Int) -> [String: Any] {
            ["id": "c\(i)", "date": iso.string(from: Date().addingTimeInterval(-Double(i + 1) * 86400)), "startAddress": "A", "endAddress": "B",
             "startLat": 60.0, "startLng": -150.0, "endLat": 61.0, "endLng": -150.0, "distance": 3.0, "duration": 9, "category": "WORK",
             "isFavorite": false, "paidBy": "SELF", "isManualEntry": true]
        }
        let cloud = (0..<130).map(row)
        await set(["trips": cloud])
        await sync()
        check("restores everything", all(DriveTrip.self).count == 130)
        _ = plainTrip(hoursAgo: 1)
        await set(["opt": ["fail": ["POST /api/trips"]], "log": [Any]()])
        await sync()
        let pages = ((await server())["log"] as? [[String]] ?? []).filter { $0[1].contains("full=true") }.count
        check("#29 one waiting trip reads 1 page, not all (\(pages))", pages == 1)
        // Added on the web while another was deleted there: the totals match.
        await set(["trips": Array(cloud.dropLast()) + [row(200)], "opt": [String: Any]()])
        await TripStore.pullRemoteEdits(context: ctx, force: true)
        await sync()
        check("#29 finds a web trip hidden by equal totals", all(DriveTrip.self).contains { $0.remoteID == "c200" })
        await reset()
    }
}
#endif
