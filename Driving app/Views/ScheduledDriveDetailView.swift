import SwiftUI
import SwiftData
import MapKit

/// Alaska-Airlines-style detail for an upcoming scheduled drive: a map of the optimal route up
/// top, a prominent status banner, a flight-status schedule card, details, and Start / Cancel.
struct ScheduledDriveDetailView: View {
    @Bindable var drive: ScheduledDrive
    /// The specific occurrence this page was opened for (from the departures board). When nil (e.g.
    /// opened from the dashboard Up Next), fall back to the drive's next/overdue occurrence.
    var occurrence: Date? = nil
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(ActiveDriveController.self) private var activeDrive
    @Environment(\.tabActivityToken) private var activityToken
    @Query(sort: \SavedPlace.sortOrder) private var savedPlaces: [SavedPlace]
    @Query(sort: \PayerGroup.sortOrder) private var payerGroups: [PayerGroup]

    @State private var routeCoords: [CLLocationCoordinate2D] = []
    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var loadingRoute = true
    /// Whether the camera has already been framed to the route once. `loadRoute()` re-seeding
    /// `cameraPosition` unconditionally on every call meant the newly-added `.refreshable` (and every
    /// tab-revisit `.task(id:)` re-fetch) discarded any pan/zoom the user had done on the header map —
    /// only the first successful frame should move the camera.
    @State private var hasFramedRoute = false
    @State private var showEdit = false
    @State private var showDeleteConfirm = false
    /// Keeps a sync from deleting `drive` out from under this page.
    @State private var hold = ScheduledDriveStore.Hold()
    /// See `DriveHomeView.now`'s doc comment — same problem (the ON TIME/DELAYED banner, the dots,
    /// and the countdown all used to read `Date()`/`.now` in a computed property, so none of them
    /// ever refreshed on their own while this page stayed open), same fix.
    @State private var now = Date.now

    // Anchor the page on the tapped occurrence when we have one, else the drive's Up Next occurrence
    // — the next one still to make (or the current one if it's overdue and unstarted).
    // statusReferenceDeparture() alone could point back at a just-completed past occurrence, showing
    // a stale DEPARTED banner for a drive already finished.
    private var departure: Date { occurrence ?? drive.upNextDeparture() ?? drive.statusReferenceDeparture() }
    private var arrival: Date { departure.addingTimeInterval(drive.arrivalBudget) }

    // The scheduled departure/arrival above are the fixed plan; these are what's actually expected
    // right now given live conditions — equal to the schedule until it's overdue (then "now" instead
    // of the missed departure) and the routing engine's current best travel-time estimate (refreshed
    // by `loadRoute()`), so a live delay shows up here before the drive even starts.
    private var estimatedDeparture: Date { max(departure, now) }
    private var estimatedArrival: Date { estimatedDeparture.addingTimeInterval(TimeInterval(drive.estimatedTravelTime)) }

    // Show a bookmarked place's name ("Home") instead of the street address when one is nearby.
    private var startName: String {
        PlaceNamer.name(for: drive.startCoordinate, fallback: drive.startAddress, in: savedPlaces)
    }
    private var endName: String {
        PlaceNamer.name(for: drive.endCoordinate, fallback: drive.endAddress, in: savedPlaces)
    }
    // Canceling only cancels the occurrence this page is showing — the repeat keeps going.
    private var isCanceled: Bool { drive.isOccurrenceCanceled(departure) }

    /// `drive.routeCoordinates` filtered to real fixes — a stop created before its address was
    /// picked (or a malformed one pulled from the backend, see `RouteStop.init(from:)`) defaults to
    /// (0, 0) "Null Island", same as the guard `LocationTracker.setRoute` already applies for a live
    /// drive. Without filtering here too, routing through it either drops the WHOLE route (one bad
    /// leg fails `multiLegRoute` for all of them) or, via the `routeCoords.isEmpty` fallback below,
    /// zooms the map out to span the Gulf of Guinea with a stop pin in the ocean.
    private var usableStops: [RouteStop] { drive.stops.filter(\.coordinate.isUsableCoordinate) }
    private var usableRouteCoordinates: [CLLocationCoordinate2D] {
        guard drive.startCoordinate.isUsableCoordinate, drive.endCoordinate.isUsableCoordinate else { return [] }
        return [drive.startCoordinate] + usableStops.map(\.coordinate) + [drive.endCoordinate]
    }
    private var status: TripStatus {
        .occurrence(departure: departure, scheduledArrival: arrival, travelSeconds: drive.estimatedTravelTime,
                    isCanceled: isCanceled, startedAt: drive.lastStartedAt, now: now)
    }

    // Start dot = departure status, end dot = arrival status (green / yellow / red). Overdue is
    // measured against the same anchored occurrence the banner uses, so the dots never disagree with
    // the status (e.g. a green ON TIME banner next to yellow "delayed" dots). A not-yet-started drive
    // is never pre-judged as delayed from its raw predicted travel time.
    private var isOverdueToDepart: Bool { now.timeIntervalSince(departure) > 90 }
    private var startColor: Color { isCanceled ? .red : (isOverdueToDepart ? .yellow : .green) }
    private var endColor: Color { isCanceled ? .red : (isOverdueToDepart ? .yellow : .green) }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                mapHeader
                VStack(spacing: 16) {
                    StatusBanner(status: status)
                    scheduleCard
                    detailsCard
                    actions
                }
                .padding()
            }
        }
        .background(.black)
        .navigationTitle(drive.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { showEdit = true } label: { Image(systemName: "pencil") }
                    .accessibilityLabel("Edit drive")
            }
        }
        // `.task(id:)` (not a bare `.task`) so revisiting this page — the tab was left and come back
        // to, or the app was foregrounded — re-fetches the route instead of showing whatever was
        // current the first time it ever opened.
        .task(id: activityToken) { await loadRoute() }
        .onAppear { ScheduledDriveStore.keep(hold, driveID: drive.id) }
        // A sync can move the start, destination or stops while this page is open.
        .onChange(of: usableRouteCoordinates.map { "\($0.latitude),\($0.longitude)" }) { _, _ in
            hasFramedRoute = false
            Task { await loadRoute() }
        }
        .task {
            while !Task.isCancelled {
                now = .now
                try? await Task.sleep(for: .seconds(30))
            }
        }
        // This page had no pull-to-refresh at all — the only way to force the route/ETA and the
        // ON TIME→DELAYED banner to catch up was to leave and come back (which re-fires the
        // `.task(id: activityToken)` above via a tab switch). `now = .now` here matters even though
        // the 30s ticker above already keeps it moving: a pull is an explicit "fix this now" ask that
        // shouldn't have to wait up to 30s for the next tick to land.
        .refreshable { now = .now; await loadRoute() }
        .sheet(isPresented: $showEdit) { NewScheduledDriveView(editing: drive, occurrenceDate: departure) }
    }

    // MARK: - Map header (optimal route)

    private var mapHeader: some View {
        ZStack(alignment: .bottom) {
            Map(position: $cameraPosition) {
                if routeCoords.count >= 2 {
                    MapPolyline(coordinates: routeCoords)
                        .stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                Annotation("Departure", coordinate: drive.startCoordinate) { pin(startColor) }
                ForEach(Array(drive.stops.enumerated()), id: \.element.id) { i, stop in
                    if stop.coordinate.isUsableCoordinate {
                        // `Annotation` centers its content on the coordinate by default. Without a
                        // dwell badge that centers the 18pt circle correctly, but WITH one the VStack
                        // grows taller and the whole thing re-centers — shifting the numbered circle
                        // ~9pt off the actual stop location while the badge hangs below it. Two
                        // adjacent stops (one with a dwell, one without) then marked their locations
                        // with visibly different offsets. Anchoring to `.top` keeps the circle's TOP
                        // (not the whole stack's center) pinned to the coordinate regardless of
                        // whether the badge is present.
                        Annotation(stop.dwellMinutes > 0 ? "Stop \(i + 1) · \(stop.dwellMinutes) min" : "Stop \(i + 1)",
                                   coordinate: stop.coordinate, anchor: .top) { stopPin(i + 1, dwell: stop.dwellMinutes) }
                    }
                }
                Annotation("Arrival", coordinate: drive.endCoordinate) { pin(endColor) }
            }
            .mapStyle(.standard(elevation: .flat))
        // Reserve the strip the endpoint labels sit on: without this the labels were painted straight
        // over the map's own End pin and the Apple Maps logo / Legal link (which MapKit requires stay
        // visible). An inset moves both the attribution and the framed camera above the labels.
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 78) }
            .frame(height: 280)
            // Was a ZStack layer between the map and the gradient/label row below, so BOTH later
            // layers painted on top of it — the darkest part of the 85%-black gradient and the white
            // departure/arrival text landed right where this pill was, washing it out and stamping
            // text across it for the entire initial `loadRoute()` (every time this page opens, and
            // every pull-to-refresh). Anchoring it to the map's own top edge as an overlay keeps it
            // clear of both.
            .overlay(alignment: .top) {
                if loadingRoute {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Finding optimal route…").font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: .capsule)
                    .padding(.top, 12)
                }
            }

            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                .frame(height: 110).allowsHitTesting(false)

            HStack {
                // Departure glyph at the departure end, arrival glyph at the arrival end — mirrors
                // every other endpoint label in the app (ApplyScheduleSheet, TripSummaryView,
                // StatsView's recent-trip card, DriveHomeView's DepartureRow). This used to stack
                // both glyphs on top of each other in the middle of the header, which read as a
                // plane climbing and descending in place rather than marking two separate ends.
                endpoint(startName, departure, startColor, .leading, icon: "airplane.departure")
                Spacer(minLength: 16)
                endpoint(endName, arrival, endColor, .trailing, icon: "airplane.arrival")
            }
            .padding()
        }
    }

    private func pin(_ color: Color) -> some View {
        ZStack {
            Circle().fill(color).frame(width: 16, height: 16)
            Circle().stroke(.white, lineWidth: 2).frame(width: 16, height: 16)
        }
    }

    /// A numbered pin for an intermediate stop, optionally showing the dwell time.
    private func stopPin(_ number: Int, dwell: Int = 0) -> some View {
        VStack(spacing: 2) {
            Text("\(number)")
                .font(.caption2.weight(.bold)).foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(.orange, in: .circle)
                .overlay(Circle().stroke(.white, lineWidth: 1.5))
            if dwell > 0 {
                Text("+\(dwell)m")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.orange.opacity(0.85), in: .capsule)
            }
        }
    }

    private func endpoint(_ title: String, _ time: Date, _ tint: Color, _ align: HorizontalAlignment, icon: String) -> some View {
        VStack(alignment: align, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.85)
            Text(time, format: .dateTime.hour().minute()).font(.caption).foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: align == .leading ? .leading : .trailing)
    }

    // MARK: - Schedule card

    private var scheduleCard: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Schedule", systemImage: "calendar")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(drive.repeatRule.label).font(.caption.weight(.medium)).foregroundStyle(.blue)
            }
            HStack(alignment: .top) {
                timeColumn("DEPARTS", departure, estimated: estimatedDeparture, sub: startName, align: .leading)
                Spacer()
                VStack(spacing: 4) {
                    // Level-flight glyph — this sits between the two endpoints, not at either one,
                    // so neither the climbing "departure" nor the descending "arrival" glyph fits.
                    Image(systemName: "airplane").foregroundStyle(.blue)
                    Text(travelString(drive.estimatedTravelTime)).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                timeColumn("ARRIVES", arrival, estimated: estimatedArrival, sub: endName, align: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.blue).frame(width: geo.size.width, height: 4)
                    Circle().fill(startColor).frame(width: 10, height: 10)
                    Circle().fill(endColor).frame(width: 10, height: 10).offset(x: geo.size.width - 10)
                }
            }
            .frame(height: 12)
            HStack {
                Text(departure, format: .dateTime.weekday(.wide).month().day())
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !isCanceled {
                    Text(TripStatus.countdown(to: departure, from: now)).font(.caption.weight(.semibold)).foregroundStyle(status.color)
                }
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    /// Show the scheduled time prominently; beneath it, the live estimate — gray/plain when it still
    /// matches the plan, tinted in the status color when live conditions project a delay (or an early
    /// arrival) before the drive has even happened. Mirrors `TripDetailView.timeColumn`'s
    /// actual-on-top/scheduled-below pairing for a completed trip, just with the roles reversed:
    /// here nothing has happened yet, so the schedule is still the plan of record and the estimate is
    /// the secondary, live-updating figure.
    private func timeColumn(_ label: String, _ time: Date, estimated: Date, sub: String, align: HorizontalAlignment) -> some View {
        let differs = abs(estimated.timeIntervalSince(time)) >= 60
        return VStack(alignment: align, spacing: 3) {
            Text(label).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            Text(time, format: .dateTime.hour().minute())
                .font(.system(.title2, design: .rounded, weight: .bold))
            HStack(spacing: 3) {
                Text("Est").font(.caption2.weight(.semibold))
                Text(estimated, format: .dateTime.hour().minute())
            }
            .font(.caption2)
            .foregroundStyle(differs ? status.color : .secondary)
            Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: align == .leading ? .leading : .trailing)
    }

    // MARK: - Details

    private var detailsCard: some View {
        let current = PayerGroup.resolve(key: drive.paidByRaw, in: payerGroups)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "dollarsign.circle.fill").foregroundStyle(current.color).frame(width: 24)
                Text("Paid by").foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(payerGroups.filter { !$0.isArchived }) { group in
                        Button { drive.paidByRaw = group.key; try? context.save() } label: {
                            Label(group.name, systemImage: group.icon)
                        }
                    }
                } label: {
                    PayerChip(current, compact: true)
                }
            }
            .font(.subheadline).padding(.vertical, 12)
            Divider()
            detailRow("car.fill", "Vehicle", drive.vehicleName ?? "Not set")
            Divider()
            detailRow(drive.category.icon, "Category", drive.category.label)
            Divider()
            detailRow("clock.arrow.circlepath", "Predicted travel", travelString(drive.estimatedTravelTime))
            // If any stop has dwell time, show a breakdown so the user can see drive vs. stop time.
            let totalDwell = drive.stops.reduce(0) { $0 + $1.dwellMinutes }
            if totalDwell > 0 {
                let dwellStops = drive.stops.filter { $0.dwellMinutes > 0 }
                Divider()
                VStack(spacing: 0) {
                    ForEach(dwellStops.indices, id: \.self) { i in
                        let stop = dwellStops[i]
                        let idx = drive.stops.firstIndex(where: { $0.id == stop.id }).map { $0 + 1 } ?? (i + 1)
                        HStack(spacing: 12) {
                            Image(systemName: "clock.badge.fill").foregroundStyle(.orange).frame(width: 24)
                            Text("Stop \(idx) dwell").foregroundStyle(.secondary)
                            Spacer()
                            Text("+\(stop.dwellMinutes) min").fontWeight(.medium)
                        }
                        .font(.subheadline)
                        .padding(.vertical, 10)
                        if i < dwellStops.count - 1 { Divider() }
                    }
                }
            }
            Divider()
            detailRow("repeat", "Repeats", drive.repeatRule.label)
            if let notes = drive.notes, !notes.isEmpty {
                Divider()
                detailRow("note.text", "Notes", notes)
            }
        }
        .padding(.horizontal)
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    private func detailRow(_ icon: String, _ label: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.blue).frame(width: 24)
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.medium).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
        .padding(.vertical, 12)
    }

    // MARK: - Actions

    /// True when some OTHER drive (not this schedule) is already active — starting would otherwise
    /// silently reopen that unrelated drive instead (`ActiveDriveController.start` just hands back
    /// whatever tracker already exists), with nothing to tell the user their tap did the wrong thing.
    private var anotherDriveIsActive: Bool {
        activeDrive.hasActiveDrive && activeDrive.context.scheduled?.id != drive.id
    }
    /// True when THIS schedule is the one already active — the button becomes "resume" instead.
    private var thisDriveIsActive: Bool {
        activeDrive.hasActiveDrive && activeDrive.context.scheduled?.id == drive.id
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button {
                if anotherDriveIsActive {
                    Haptics.warning()
                    activeDrive.restore()
                } else {
                    Haptics.tap()
                    activeDrive.start(scheduled: drive)
                }
            } label: {
                Label(thisDriveIsActive ? "Resume Drive" : "Start Drive", systemImage: thisDriveIsActive ? "location.fill.viewfinder" : "play.fill")
                    .font(.headline).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background((isCanceled ? Color.gray : (thisDriveIsActive ? Color.blue : .green)).gradient, in: .capsule)
            }
            .disabled(isCanceled)
            if anotherDriveIsActive {
                Text("Another drive is already in progress — tap to return to it first.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button {
                    Haptics.selection()
                    drive.setOccurrenceCanceled(departure, !isCanceled)
                    try? context.save()
                    Task { await ScheduledDriveStore.sync(context: context) }
                } label: {
                    Label(isCanceled ? "Restore" : "Cancel",
                          systemImage: isCanceled ? "arrow.uturn.backward" : "xmark.octagon")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isCanceled ? .blue : .orange)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color(.systemGray6), in: .capsule)
                }
                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    Label("Delete", systemImage: "trash")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Color(.systemGray6), in: .capsule)
                }
                // A currently-tracking (possibly minimized) drive's `ActiveDriveController.context`
                // holds a strong reference to THIS `ScheduledDrive` — `LiveTrackingView` reads its
                // title/addresses and, on Save/Discard, writes `scheduled?.lastCompletedAt` straight
                // back onto it. Deleting it out from under an in-progress drive left that write
                // hitting an invalidated SwiftData model (crash, or a resurrected row on save) the
                // moment the drive was restored and finished. Mirrors the guard the Start button
                // above already has for "this drive is the active one" — Delete just never had one.
                .disabled(thisDriveIsActive)
            }
            if thisDriveIsActive {
                Text("This drive is in progress — end it before deleting the schedule.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .confirmationDialog("Delete this scheduled drive?",
                            isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Drive", role: .destructive) {
                Haptics.warning()
                let removedRemoteID = drive.remoteID
                let doomed = drive
                let ctx = context
                // Recorded before the network delete below, which may not reach the server (offline,
                // or fails outright) — without it, a later sync's pull would see this drive still on
                // the server and silently resurrect it locally. See `ScheduledDriveStore`.
                if let id = removedRemoteID { ScheduledDriveStore.recordLocalDeletion(remoteID: id) }
                // Pop FIRST, then delete: `drive` is @Bindable and read all over this body, so
                // deleting it while the view is still on screen risks a re-render dereferencing an
                // invalidated SwiftData model. Deleting after the pop avoids that.
                dismiss()
                Task { @MainActor in
                    ctx.delete(doomed)
                    try? ctx.save()
                    if let id = removedRemoteID { try? await APIClient.deleteScheduledDrive(id: id) }
                    await ScheduledDriveStore.sync(context: ctx)
                }
            }
        } message: {
            Text(drive.repeatRule == .none
                 ? "This removes the scheduled drive."
                 : "This is a repeating drive — deleting it removes all of its occurrences.")
        }
    }

    // MARK: - Route fetch

    private func loadRoute() async {
        loadingRoute = true
        let waypoints = usableRouteCoordinates
        // Route through every waypoint (start → stops → destination), summing the legs. A drive
        // with an unusable (0, 0) stop or endpoint has nothing safe to route through at all — fall
        // straight to the raw-coordinate map fallback below instead of asking MapKit to plot a
        // course to Null Island.
        if waypoints.count >= 2, let result = await RouteMatcher.multiLegRoute(
            through: waypoints, departure: departure,
            dwellSeconds: usableStops.map { $0.dwellMinutes * 60 }) {
            routeCoords = result.coordinates
            // Refresh the stored predicted travel time from the live optimal multi-leg route — but
            // only write (and only when it actually differs) so an ordinary re-visit that fetches
            // the exact same route doesn't dirty the drive and trigger a full `ScheduledDriveStore`
            // push/reconcile cycle for a no-op change.
            // `estimatedTravelTime` includes the time planned at stops (as the edit form saves it);
            // `result.seconds` is driving only.
            let total = result.seconds + usableStops.reduce(0) { $0 + $1.dwellMinutes * 60 }
            if abs(total - drive.estimatedTravelTime) > 60 {
                drive.estimatedTravelTime = total
                try? context.save()
            }
        }
        let coords = routeCoords.isEmpty ? waypoints : routeCoords
        if !coords.isEmpty, !hasFramedRoute {
            cameraPosition = .region(.enclosing(coords))
            hasFramedRoute = true
        }
        loadingRoute = false
    }

    private func travelString(_ seconds: Int) -> String { Fmt.duration(seconds) }
}
