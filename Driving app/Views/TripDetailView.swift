import SwiftUI
import SwiftData
import MapKit
import Charts

/// Trip detail laid out like the Alaska Airlines flight-status screen:
/// a map up top, a schedule/timeline card (scheduled vs. actual + delay) below it, then cards
/// for vehicle, the trip stats, speed-aware fuel, and a speed-over-time chart.
struct TripDetailView: View {
    @Bindable var trip: DriveTrip
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SavedPlace.sortOrder) private var savedPlaces: [SavedPlace]
    @Query(sort: \PayerGroup.sortOrder) private var payerGroups: [PayerGroup]
    @Query private var vehicles: [Vehicle]
    @Environment(ActiveDriveController.self) private var activeDrive
    /// True when this is the most recent trip on record — the only one that can be resumed.
    @State private var isNewest = false
    @State private var resumeBlocked: String?

    /// The sibling legs of this trip's journey (including itself), in leg order. Fetched on demand
    /// only when this trip is a journey leg — never loading the whole trip history for a standalone.
    @State private var journeyLegs: [DriveTrip] = []

    private func loadJourneyLegs() {
        guard let jid = trip.journeyID else { journeyLegs = []; return }
        let desc = FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.journeyID == jid },
                                              sortBy: [SortDescriptor(\.legIndex)])
        journeyLegs = (try? context.fetch(desc)) ?? []
    }
    @State private var showPlayback = false
    @State private var showApplySchedule = false
    @State private var showTrim = false
    @State private var showDeleteConfirm = false
    @State private var showAddStop = false
    /// Heavy track-derived values (polyline decode, fuel model, chart, region) computed once
    /// per trip instead of on every re-render (e.g. when the favorite star is toggled).
    @State private var derived: TripDerived?
    /// The track is being downloaded; its points arrive in batches, and recomputing everything for each
    /// batch made opening a restored trip crawl.
    @State private var restoringTrack = false

    /// `.task(id:)`'s key for recomputing `derived`. `trip.persistentModelID` alone is immutable for
    /// a model's whole lifetime, so keying on just that made this run exactly ONCE per view instance
    /// no matter what actually changed — most visibly, `EditVehicleView` retroactively rewrites
    /// `vehicleMpg`/`estimatedGallons` on every trip in that car (SettingsView's MPG-change flow), but
    /// the fuel-band breakdown and "Flat-average estimate" here (both baked into `TripDerived`) kept
    /// showing the OLD MPG's numbers — visibly contradicting the live `trip.estimatedGallons` headline
    /// right above them — until this page was closed and reopened. Keying on the actual inputs
    /// `TripDerived.init` reads makes it recompute whenever any of them genuinely changes.
    private var derivedKey: String {
        "\(trip.persistentModelID)-\(restoringTrack ? 0 : trip.points.count)-\(trip.vehicleMpg ?? -1)-\(trip.estimatedGallons)-\(trip.legTotal)-\(trip.matchedFraction)"
    }

    var body: some View {
        ScrollView {
            if let derived {
                content(derived)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
            }
        }
        .background(.black)
        .navigationTitle(trip.displayTitle(places: savedPlaces))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Haptics.tap()
                    trip.isFavorite.toggle()
                    try? context.save()
                } label: {
                    Image(systemName: trip.isFavorite ? "star.fill" : "star")
                        .foregroundStyle(trip.isFavorite ? .yellow : .secondary)
                }
                .accessibilityLabel(trip.isFavorite ? "Remove from favorites" : "Add to favorites")
            }
        }
        .task(id: derivedKey) { derived = TripDerived(trip: trip); loadJourneyLegs(); checkNewest() }
        .alert("Can't Resume Yet", isPresented: Binding(get: { resumeBlocked != nil },
                                                       set: { if !$0 { resumeBlocked = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(resumeBlocked ?? "") }
        // A trip restored from the cloud arrives without its GPS track; fetch it the first time it's
        // opened (the derived stats/map above refresh themselves when the points land).
        .task {
            restoringTrack = trip.points.isEmpty && trip.remoteID != nil
            await CloudSync.restorePoints(for: trip)
            restoringTrack = false
        }
        .fullScreenCover(isPresented: $showPlayback) {
            NavigationStack { RoutePlaybackView(trip: trip) }
        }
        .fullScreenCover(isPresented: $showApplySchedule) {
            ApplyScheduleSheet(trip: trip)
        }
        .fullScreenCover(isPresented: $showTrim) {
            // Recompute the cached track-derived values once the trim is applied so the detail
            // page immediately reflects the new geometry/stats.
            TripTrimView(trip: trip) { derived = TripDerived(trip: trip) }
        }
        .confirmationDialog("Delete this trip?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Trip", role: .destructive) { deleteTrip() }
        } message: {
            Text("This permanently removes the recorded drive and all of its data — the track, fuel entries, and the synced copy.")
        }
    }

    @ViewBuilder
    private func content(_ d: TripDerived) -> some View {
        VStack(spacing: 0) {
            mapHeader(d)
            VStack(spacing: 16) {
                if trip.isManualEntry { manualEntryNotice }
                if let from = trip.divertedFromName { divertedNotice(from) }
                StatusBanner(status: .forTrip(delaySeconds: trip.delaySeconds))
                scheduleCard
                TripEditCard(trip: trip) { showApplySchedule = true }
                connectionsCard
                statsRow
                if trip.isJourneyLeg { journeyCard } else { stopsCard }
                if trip.usedRouteMatching { matchCard }
                vehicleCard
                paidByCard
                scheduleLinkCard
                fuelCard(d)
                if !d.chart.isEmpty { speedChartCard(d) }
                if !trip.isManualEntry {
                    if isNewest, trip.points.count >= 2 { resumeButton }
                    playButton(d)
                    trimButton
                }
                deleteButton
            }
            .padding()
        }
    }

    /// Connections to the trips immediately before/after this one (same place, under 3 hours).
    @ViewBuilder
    private var connectionsCard: some View {
        let (before, after) = neighbors
        if before != nil || after != nil {
            VStack(spacing: 8) {
                if let (t, secs) = before {
                    ConnectionPill(seconds: secs, placeName: legName(trip.startCoordinate, trip.startAddress))
                    Text("After: \(t.name ?? legName(t.startCoordinate, t.startAddress) + " → " + legName(t.endCoordinate, t.endAddress))")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if let (t, secs) = after {
                    ConnectionPill(seconds: secs, placeName: legName(trip.endCoordinate, trip.endAddress))
                    Text("Then: \(t.name ?? legName(t.startCoordinate, t.startAddress) + " → " + legName(t.endCoordinate, t.endAddress))")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }

    /// The connected trip before (arrived where this began) and after (departs where this ended).
    private var neighbors: ((DriveTrip, Int)?, (DriveTrip, Int)?) {
        let day: TimeInterval = Connection.maxLayover
        let lo = trip.date.addingTimeInterval(-day), hi = trip.endDate.addingTimeInterval(day)
        let d = FetchDescriptor<DriveTrip>(predicate: #Predicate { $0.date >= lo && $0.date <= hi },
                                           sortBy: [SortDescriptor(\.date)])
        let near = (try? context.fetch(d)) ?? []
        var before: (DriveTrip, Int)?, after: (DriveTrip, Int)?
        for t in near where t.persistentModelID != trip.persistentModelID {
            if let g = Connection.gap(from: t, to: trip), before == nil || g < before!.1 { before = (t, g) }
            if let g = Connection.gap(from: trip, to: t), after == nil || g < after!.1 { after = (t, g) }
        }
        return (before, after)
    }

    /// Unmissable — the whole point of a manually-logged drive is that it must never be mistaken for
    /// a real GPS recording. Distance/timing here come from a map route and what the user typed, not
    /// a recorded track.
    private var manualEntryNotice: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.and.pencil").font(.title3).foregroundStyle(.orange).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Not a Recorded Drive").font(.subheadline.weight(.bold))
                Text("Logged manually — distance and timing are estimated from a map route, not GPS.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding()
        .background(.orange.opacity(0.14), in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.orange.opacity(0.3), lineWidth: 1))
    }

    /// Editable stops for a driven trip (multi-stop annotation): add the places you stopped along
    /// the way; they show as numbered pins on the map above.
    private var stopsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Stops", systemImage: "mappin.and.ellipse").font(.headline)
                Spacer()
                Button { showAddStop = true } label: {
                    Image(systemName: "plus.circle.fill").font(.title3).foregroundStyle(.blue)
                }
                .accessibilityLabel("Add stop")
            }
            if trip.stops.isEmpty {
                Text("No stops yet. Add the places you stopped along this drive.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(trip.stops.enumerated()), id: \.element.id) { i, stop in
                    HStack(spacing: 10) {
                        Text("\(i + 1)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .frame(width: 20, height: 20).background(.orange, in: .circle)
                        Text(stop.address.isEmpty ? "Dropped pin" : stop.address)
                            .font(.subheadline).lineLimit(1)
                        Spacer()
                        Button { removeStop(stop) } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove stop \(i + 1)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(Color(.systemGray6), in: .rect(cornerRadius: 16))
        .sheet(isPresented: $showAddStop) {
            LocationSearchSheet(title: "Add Stop") { picked in
                trip.stops.append(RouteStop(address: picked.address, coordinate: picked.coordinate))
                try? context.save()
                Task { await TripStore.syncStops(for: trip) }
            }
        }
    }

    private func removeStop(_ stop: RouteStop) {
        trip.stops.removeAll { $0.id == stop.id }
        try? context.save()
        Task { await TripStore.syncStops(for: trip) }
    }

    /// Shows every leg of the linked multi-stop journey this trip belongs to — the current leg
    /// highlighted, the others tappable — plus the journey totals. This is what makes the stops read
    /// as "separate trips that are linked" rather than one trip with pauses.
    private func divertedNotice(_ from: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.turn.up.right.diamond.fill").foregroundStyle(.orange)
            Text("Diverted from \(from) — this drive changed destination after it started.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.orange.opacity(0.14), in: .rect(cornerRadius: 12))
    }

    private var journeyCard: some View {
        let legs = journeyLegs
        let totalMiles = legs.reduce(0) { $0 + $1.distance }
        let totalSecs = legs.reduce(0) { $0 + $1.duration }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Journey", systemImage: "arrow.triangle.branch").font(.headline)
                Spacer()
                Text("\(legs.count) legs · \(String(format: "%.1f mi", totalMiles)) · \(durationString(totalSecs))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("One leg of a linked multi-stop trip. Stops under 3 hours are connections.")
                .font(.caption2).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(legs.enumerated()), id: \.element.id) { i, leg in
                    let isCurrent = leg.id == trip.id
                    NavigationLink { TripDetailView(trip: leg) } label: {
                        HStack(spacing: 10) {
                            ZStack {
                                Circle().fill(isCurrent ? Color.purple : Color.purple.opacity(0.28))
                                    .frame(width: 24, height: 24)
                                Text("\(i + 1)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(legName(leg.startCoordinate, leg.startAddress)) → \(legName(leg.endCoordinate, leg.endAddress))")
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular)).lineLimit(1)
                                Text("\(String(format: "%.1f mi", leg.distance)) · \(durationString(leg.duration))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 6)
                            if isCurrent {
                                Text("This leg").font(.caption2.weight(.semibold)).foregroundStyle(.purple)
                            } else {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 9)
                    }
                    .buttonStyle(.plain)
                    .disabled(isCurrent)
                    if i < legs.count - 1 {
                        if legs[i + 1].layoverSeconds > 0 {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath").font(.caption2)
                                Text("Connection · \(Connection.label(legs[i + 1].layoverSeconds))")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.purple)
                            .padding(.leading, 34).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Divider()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    private func legName(_ coord: CLLocationCoordinate2D, _ fallback: String) -> String {
        PlaceNamer.name(for: coord, fallback: fallback, in: savedPlaces)
    }

    private func checkNewest() {
        var d = FetchDescriptor<DriveTrip>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        d.fetchLimit = 1
        isNewest = (try? context.fetch(d).first?.persistentModelID) == trip.persistentModelID
    }

    /// Undo an accidental "End Drive": keep recording from where this trip left off. Only offered on
    /// the newest trip; on save the longer recording replaces this one.
    private var resumeButton: some View {
        Button {
            Haptics.tap()
            if activeDrive.hasActiveDrive {
                resumeBlocked = "A drive is already being recorded. Finish it first."
                return
            }
            if LocationTracker.recoverableSession() != nil {
                resumeBlocked = "There's an unsaved drive waiting on the Drive tab. Save or discard it first."
                return
            }
            let mpg = vehicles.first(where: { $0.name == trip.vehicleName })?.avgMpg ?? trip.vehicleMpg
            guard activeDrive.resume(fromTrip: trip, ratedMpg: mpg) else {
                resumeBlocked = "This trip has no recorded track to continue from."
                return
            }
            // Leave the detail page: this trip is replaced when the resumed drive is saved.
            dismiss()
        } label: {
            VStack(spacing: 2) {
                Label("Resume Tracking", systemImage: "play.circle.fill")
                    .font(.subheadline.weight(.semibold))
                Text("Continue this drive — ended \(Fmt.duration(Int(Date().timeIntervalSince(trip.endDate)))) ago")
                    .font(.caption2).foregroundStyle(.white.opacity(0.85))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity).padding(.vertical, 12)
            .background(Color.green.gradient, in: .capsule)
        }
    }

    /// Trim the recorded track (cut off a forgotten stationary tail, or a late start).
    private var trimButton: some View {
        Button {
            Haptics.tap()
            showTrim = true
        } label: {
            Label("Trim Trip", systemImage: "scissors")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.blue)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(Color(.systemGray6), in: .capsule)
        }
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            Haptics.tap()
            showDeleteConfirm = true
        } label: {
            Label("Delete Trip", systemImage: "trash")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.red)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(Color(.systemGray6), in: .capsule)
        }
        .padding(.top, 4)
    }

    /// Remove the trip everywhere: the synced copy on the backend, then the local record — whose
    /// cascade rules also delete its track points and fuel entries — and return to the list.
    private func deleteTrip() {
        Haptics.warning()
        // Being continued by the drive in progress, which replaces it when saved.
        if activeDrive.isResuming(trip) { activeDrive.restore(); return }
        let jid = trip.journeyID
        let remoteID = trip.remoteID
        let doomed = trip
        let ctx = context
        // Pop FIRST, then delete: `trip` is @Bindable and read all over this body (`derivedKey`
        // alone touches `points.count`), so deleting it while the view is still on screen risks a
        // re-render dereferencing an invalidated SwiftData model during the pop animation.
        dismiss()
        Task { @MainActor in
            // Not after waiting for the server: with no signal the trip stayed in the list for a minute.
            // The cloud delete is remembered and retried.
            if let remoteID { Task { await CloudSync.deleteRemoteTrip(remoteID) } }
            ctx.delete(doomed)
            try? ctx.save()
            // Keep the rest of the journey consistent (renumber, or demote a lone survivor).
            TripStore.renumberJourney(jid, context: ctx)
        }
    }

    // MARK: - Map header

    /// Start dot reflects the *departure*: green when on time or unscheduled, orange when the
    /// departure was late. End dot reflects the *arrival*. Never red — that would imply a problem.
    private var startTint: Color {
        guard let d = trip.departureDelaySeconds else { return .green }
        // Orange whenever tracking started after the scheduled departure (small grace for jitter).
        return d >= 60 ? .statusDelay : .green
    }
    private var endTint: Color {
        guard let d = trip.delaySeconds else { return .green }
        return d >= 60 ? .statusDelay : .green
    }

    // Prefer a saved-place label ("Home") over the raw street address when one is bookmarked nearby.
    private var startName: String {
        PlaceNamer.name(for: trip.startCoordinate, fallback: trip.startAddress, in: savedPlaces)
    }
    private var endName: String {
        PlaceNamer.name(for: trip.endCoordinate, fallback: trip.endAddress, in: savedPlaces)
    }

    private func mapHeader(_ d: TripDerived) -> some View {
        ZStack(alignment: .bottom) {
            TripRouteMap(coordinates: d.displayCoords, deviations: d.deviations,
                         region: d.region, start: trip.startCoordinate, end: trip.endCoordinate,
                         startColor: startTint, endColor: endTint, stops: trip.stops)
                .frame(height: 280)

            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .center, endPoint: .bottom)
                .frame(height: 120)
                .allowsHitTesting(false)

            HStack {
                // Departure glyph at the departure end, arrival glyph at the arrival end — mirrors
                // every other endpoint label in the app (ApplyScheduleSheet, TripSummaryView,
                // StatsView's recent-trip card, ScheduledDriveDetailView). This used to stack both
                // glyphs on top of each other in the middle of the header, which read as a plane
                // climbing and descending in place rather than marking two separate ends.
                endpointLabel(title: startName, time: trip.date, tint: startTint, align: .leading, icon: "airplane.departure")
                Spacer(minLength: 16)
                endpointLabel(title: endName, time: trip.endDate, tint: endTint, align: .trailing, icon: "airplane.arrival")
            }
            .padding()
        }
    }

    private func endpointLabel(title: String, time: Date, tint: Color, align: HorizontalAlignment, icon: String) -> some View {
        VStack(alignment: align, spacing: 2) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .multilineTextAlignment(align == .leading ? .leading : .trailing)
            Text(time, format: .dateTime.hour().minute())
                .font(.subheadline)
                .foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: align == .leading ? .leading : .trailing)
        // Keep the labels legible over busy map tiles / POI labels.
        .shadow(color: .black.opacity(0.7), radius: 4, y: 1)
    }

    // MARK: - Schedule / status card (the flight-status look)

    private var scheduleCard: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Schedule", systemImage: "calendar")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            HStack(alignment: .top) {
                timeColumn(label: "DEPARTED", time: trip.date, scheduled: trip.scheduledDeparture,
                           sub: startName, tint: startTint, align: .leading)
                Spacer()
                VStack(spacing: 4) {
                    // Level-flight glyph — this sits between the two endpoints, not at either one,
                    // so neither the climbing "departure" nor the descending "arrival" glyph fits.
                    Image(systemName: "airplane")
                        .foregroundStyle(.blue)
                    Text(durationString(trip.duration))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                timeColumn(label: "ARRIVED", time: trip.endDate, scheduled: trip.scheduledArrival,
                           sub: endName, tint: endTint, align: .trailing)
            }

            // Departure → arrival connector. This is a COMPLETED trip (unlike the analogous bar on
            // `ScheduledDriveDetailView`, which is the correct version to converge on and has no
            // second layer), so a solid full-width line is right — but this used to also draw a
            // `Color.secondary.opacity(0.25)` capsule underneath a full-width blue one on top: dead
            // weight, since the blue capsule's width was unconditionally `geo.size.width` and so
            // could never leave a single pixel of the gray layer visible.
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.blue).frame(width: geo.size.width, height: 4)
                    Circle().fill(startTint).frame(width: 10, height: 10)
                    Circle().fill(endTint).frame(width: 10, height: 10)
                        .offset(x: geo.size.width - 10)
                }
                // `GeometryReader`'s content is top-leading by default and the ZStack's intrinsic
                // height (10, the circles) sits inside a 12pt frame — without centering, the whole
                // connector drew ~2pt above center relative to the card's other rows.
                .frame(height: geo.size.height, alignment: .center)
            }
            .frame(height: 12)

            if trip.scheduledDeparture != nil || trip.scheduledArrival != nil {
                HStack {
                    if let dep = trip.departureDelaySeconds {
                        delaySummary("Departed", dep, startTint, .leading)
                    }
                    Spacer()
                    if let arr = trip.delaySeconds {
                        delaySummary("Arrived", arr, endTint, .trailing)
                    }
                }
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    /// Show the actual time prominently; whenever a scheduled time exists, show it beneath —
    /// struck-through in the status tint when it differs, plain/secondary when it matches.
    private func timeColumn(label: String, time: Date, scheduled: Date?, sub: String, tint: Color, align: HorizontalAlignment) -> some View {
        let differs = scheduled.map { abs($0.timeIntervalSince(time)) >= 60 } ?? false
        return VStack(alignment: align, spacing: 3) {
            Text(label).font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            Text(time, format: .dateTime.hour().minute())
                .font(.system(.title2, design: .rounded, weight: .bold))
            if let scheduled {
                HStack(spacing: 3) {
                    Text("Sched").font(.caption2.weight(.semibold))
                    Text(scheduled, format: .dateTime.hour().minute()).strikethrough(differs)
                }
                .font(.caption2)
                .foregroundStyle(differs ? tint : .secondary)
            }
            Text(sub).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: align == .leading ? .leading : .trailing)
    }

    private func delaySummary(_ verb: String, _ seconds: Int, _ tint: Color, _ align: HorizontalAlignment) -> some View {
        let m = abs(seconds) / 60
        let text: String
        if abs(seconds) < 60 { text = "\(verb) on time" }
        else { text = "\(verb) \(m)m \(seconds > 0 ? "delayed" : "early")" }
        return Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(abs(seconds) < 60 ? .green : tint)
            .frame(maxWidth: .infinity, alignment: align == .leading ? .leading : .trailing)
    }

    // MARK: - Stats

    private var statsRow: some View {
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
            stat("Distance", String(format: "%.1f mi", trip.distance), "point.topleft.down.to.point.bottomright.curvepath.fill", .blue)
            stat("Duration", durationString(trip.duration), "clock.fill", .orange)
            stat("Avg Speed", String(format: "%.0f mph", trip.avgSpeed), "speedometer", .green)
            // A manual entry has no real top speed — it'd just duplicate Avg Speed (they're set
            // equal) and read as more precise than it actually is, so it's left off entirely.
            if !trip.isManualEntry {
                stat("Top Speed", String(format: "%.0f mph", trip.maxSpeed), "gauge.with.dots.needle.67percent", .red)
            }
        }
    }

    private func stat(_ label: String, _ value: String, _ icon: String, _ tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).foregroundStyle(tint).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).font(.system(.title3, design: .rounded, weight: .bold))
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 12))
    }

    // MARK: - Map-matching card

    private var matchCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "point.topleft.filled.down.to.point.bottomright.curvepath")
                .font(.title3).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Snapped to roads").font(.subheadline.weight(.medium))
                Text("\(Int(trip.matchedFraction * 100))% on known roads · detours kept as recorded")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 12))
    }

    // MARK: - Vehicle

    private var vehicleCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "car.fill").font(.title2).foregroundStyle(.blue).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(trip.vehicleName ?? "Vehicle").font(.subheadline.weight(.semibold))
                Label(trip.category.label, systemImage: trip.category.icon)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let mpg = trip.vehicleMpg {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "%.0f MPG", mpg)).font(.subheadline.weight(.semibold))
                    Text("rated").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 12))
    }

    // MARK: - Paid by (the core: who covers this drive)

    private var paidByCard: some View {
        let current = PayerGroup.resolve(key: trip.paidByRaw, in: payerGroups)
        return HStack(spacing: 12) {
            Image(systemName: "dollarsign.circle.fill")
                .font(.title2).foregroundStyle(current.color).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Paid by").font(.subheadline.weight(.semibold))
                Text("Who covers this drive's gas").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                ForEach(payerGroups.filter { !$0.isArchived }) { group in
                    Button {
                        trip.paidByRaw = group.key
                        try? context.save()
                        // Without this, the edit only lived in this local row: the next pull
                        // (`TripStore.pullRemoteEdits`, fired by e.g. pull-to-refresh on Trips)
                        // fetches this trip back from the server still holding the OLD payer and
                        // overwrites it right back — silently discarding the change just made here.
                        if let remoteID = trip.remoteID {
                            Task { try? await APIClient.patchTripPaidBy(id: remoteID, paidBy: group.key) }
                        }
                    } label: {
                        Label(group.name, systemImage: group.icon)
                    }
                }
            } label: {
                PayerChip(current)
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 12))
    }

    // MARK: - Schedule link (retroactively apply a schedule)

    private var scheduleLinkCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "calendar.badge.clock")
                .font(.title2).foregroundStyle(.blue).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Schedule").font(.subheadline.weight(.semibold))
                Text(trip.scheduledArrival == nil
                     ? "Not linked — apply a schedule to grade on-time"
                     : "Graded against a scheduled arrival")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 6)
            Button { showApplySchedule = true } label: {
                Text(trip.scheduledArrival == nil ? "Apply" : "Change")
                    .font(.caption.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.blue.gradient, in: .capsule)
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 12))
    }

    // MARK: - Fuel (speed-aware)

    private func fuelCard(_ d: TripDerived) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "fuelpump.fill").foregroundStyle(.orange)
                Text("Fuel Used").font(.subheadline.weight(.semibold))
                Spacer()
                Text(String(format: "%.2f gal", trip.estimatedGallons))
                    .font(.system(.title3, design: .rounded, weight: .bold))
            }
            Text("Estimated per-segment from the MPG your car gets at each speed — not a flat average.")
                .font(.caption2).foregroundStyle(.secondary)

            ForEach(d.bands) { band in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(band.label).font(.caption)
                        Spacer()
                        Text(String(format: "%.2f gal · %.1f mi", band.gallons, band.miles))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        Capsule().fill(.orange.opacity(0.85))
                            .frame(width: max(4, geo.size.width * band.gallons / d.maxBandGallons), height: 6)
                    }
                    .frame(height: 6)
                }
            }

            Divider()
            HStack {
                Text("Flat-average estimate").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%.2f gal", d.flatEstimate)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - Speed chart

    private func speedChartCard(_ d: TripDerived) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Speed over time", systemImage: "waveform.path.ecg")
                .font(.subheadline.weight(.semibold))
            Chart(d.chart) { p in
                AreaMark(x: .value("min", p.min), y: .value("mph", p.mph))
                    .foregroundStyle(.linearGradient(colors: [.green.opacity(0.5), .green.opacity(0.05)],
                                                     startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("min", p.min), y: .value("mph", p.mph))
                    .foregroundStyle(.green)
                    .interpolationMethod(.monotone)
            }
            .chartXAxisLabel("minutes")
            .chartYAxisLabel("mph")
            .frame(height: 150)
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    private func playButton(_ d: TripDerived) -> some View {
        Button {
            showPlayback = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "play.circle.fill").font(.title3)
                Text("Play route").font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(.blue.gradient, in: .capsule)
        }
        .disabled(d.chart.count < 2)
    }

    private func durationString(_ seconds: Int) -> String { Fmt.duration(seconds) }
}

/// Pre-computed, render-stable view of a trip's track. Built once via `.task`.
struct TripDerived {
    struct ChartPoint: Identifiable { let id: Int; let min: Double; let mph: Double }

    let displayCoords: [CLLocationCoordinate2D]
    /// Off-road stretches, each a line of its own.
    let deviations: [[CLLocationCoordinate2D]]
    let region: MKCoordinateRegion
    let bands: [FuelModel.Band]
    let maxBandGallons: Double
    let flatEstimate: Double
    let chart: [ChartPoint]

    init(trip: DriveTrip) {
        let pts = trip.orderedPoints
        let recorded = pts.map {
            RecordedPoint(t: $0.t, coordinate: $0.coordinate, speed: $0.speed, course: $0.course, accuracy: $0.accuracy)
        }
        let rated = trip.vehicleMpg ?? 25
        if pts.isEmpty, trip.distance > 0 {
            // No track to break into per-segment speeds (a manually-logged drive) — fall back to a
            // single band at the trip's overall average speed, so the fuel card still shows a
            // sensible one-bar breakdown instead of nothing.
            let segments = [FuelModel.Segment(miles: trip.distance, mph: trip.avgSpeed)]
            bands = FuelModel.bandBreakdown(segments: segments, ratedMpg: rated)
        } else {
            let segments = FuelModel.segments(from: recorded)
            bands = FuelModel.bandBreakdown(segments: segments, ratedMpg: rated)
        }
        maxBandGallons = max(0.0001, bands.map(\.gallons).max() ?? 0.0001)
        flatEstimate = trip.distance / rated

        let coords = trip.displayCoordinates
        displayCoords = coords
        // `TrackPoint.onRoad` defaults to `false`, and every `usedRoute: false` path in
        // `RouteMatcher.match` (offline, or the round-trip/short-connector case its own doc comment
        // calls out as expected) hands back `onRoad: [false, false, …]` for every point — so whenever
        // matching didn't succeed, ALL points read as "deviations" and every single one got an orange
        // `MapCircle` (`TripRouteMap`, ~1 per second of recording), burying the route under a solid
        // orange blob instead of showing nothing. `matchCard` right below already gates on
        // `trip.usedRouteMatching`; this overlay just never got the same gate.
        //
        // Drawn as lines: one circle per fix was hundreds of map overlays for a long stretch off-road.
        var runs: [[CLLocationCoordinate2D]] = []
        if trip.usedRouteMatching {
            var run: [CLLocationCoordinate2D] = []
            for p in pts {
                if !p.onRoad { run.append(p.coordinate) } else if !run.isEmpty { runs.append(run); run = [] }
            }
            if !run.isEmpty { runs.append(run) }
        }
        deviations = runs
        region = .enclosing(coords.isEmpty ? [trip.startCoordinate, trip.endCoordinate] : coords)

        let start = pts.first?.t ?? trip.date
        // More samples than the chart has pixels only makes it slow to draw and scroll past.
        chart = Downsample.indices(count: pts.count, limit: 400) { pts[$0].speed }.map {
            ChartPoint(id: $0, min: pts[$0].t.timeIntervalSince(start) / 60, mph: pts[$0].speed)
        }
    }
}

/// Edit a completed trip's schedule after the fact: its name and the scheduled departure/arrival
/// times it should be graded against (on-time / late). Either time can be cleared.
struct EditTripScheduleView: View {
    @Bindable var trip: DriveTrip
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var hasDeparture: Bool
    @State private var hasArrival: Bool
    @State private var departure: Date
    @State private var arrival: Date

    init(trip: DriveTrip) {
        self.trip = trip
        _name = State(initialValue: trip.name ?? "")
        _hasDeparture = State(initialValue: trip.scheduledDeparture != nil)
        _hasArrival = State(initialValue: trip.scheduledArrival != nil)
        _departure = State(initialValue: trip.scheduledDeparture ?? trip.date)
        _arrival = State(initialValue: trip.scheduledArrival ?? trip.endDate)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Trip") {
                    TextField("Name (e.g. Morning Commute)", text: $name)
                }
                Section {
                    Toggle("Scheduled departure", isOn: $hasDeparture.animation())
                    if hasDeparture {
                        DatePicker("Departs", selection: $departure)
                        labeledDelta("Actual departure", trip.date, departure)
                    }
                } footer: {
                    Text("Set the time you were supposed to leave. The start dot turns orange if your departure was delayed.")
                }
                Section {
                    Toggle("Scheduled arrival", isOn: $hasArrival.animation())
                    if hasArrival {
                        DatePicker("Arrives", selection: $arrival)
                        labeledDelta("Actual arrival", trip.endDate, arrival)
                    }
                } footer: {
                    Text("Set the time you were supposed to arrive. The trip is graded on-time or delayed against this.")
                }
                // Nothing constrained the two `DatePicker`s relative to each other — Departs 09:00 /
                // Arrives 08:00 saved cleanly, storing a negative-budget schedule that every
                // downstream `delaySeconds`/`StatusChip` then reads off. `labeledDelta` above already
                // displays the resulting nonsense live; this stops it from being saved at all.
                if !timesValid {
                    Section {
                        Label("Scheduled arrival must be after scheduled departure.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle("Edit Schedule")
            .navigationBarTitleDisplayMode(.inline)
            // The only `Form` with a `TextField` in the app that didn't call this — every sibling
            // editor (NewScheduledDriveView, SettingsView, NewGasEntryView, LogMissedDriveView,
            // TripSummaryView) does, so this was the one screen with no keyboard "Done" bar and no
            // interactive-scroll-to-dismiss on its Name field.
            .keyboardDismissable()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { save() }.disabled(!timesValid) }
            }
        }
    }

    private var timesValid: Bool { !(hasDeparture && hasArrival) || arrival > departure }

    /// Shows the actual time and the resulting delay vs. the chosen scheduled time.
    private func labeledDelta(_ label: String, _ actual: Date, _ scheduled: Date) -> some View {
        let secs = Int(actual.timeIntervalSince(scheduled))
        let m = abs(secs) / 60
        let text = abs(secs) < 60 ? "on time" : "\(m)m \(secs > 0 ? "delayed" : "early")"
        return HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(actual, format: .dateTime.hour().minute())
            Text("(\(text))").foregroundStyle(abs(secs) < 60 ? .green : (secs > 0 ? .statusDelay : .blue))
        }
        .font(.caption)
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        trip.name = trimmed.isEmpty ? nil : trimmed
        trip.scheduledDeparture = hasDeparture ? departure : nil
        trip.scheduledArrival = hasArrival ? arrival : nil
        try? context.save()
        dismiss()
    }
}

/// Static map of a recorded trip from pre-computed coordinates (no per-render decoding).
struct TripRouteMap: View {
    let coordinates: [CLLocationCoordinate2D]
    let deviations: [[CLLocationCoordinate2D]]
    let region: MKCoordinateRegion
    let start: CLLocationCoordinate2D
    let end: CLLocationCoordinate2D
    var startColor: Color = .green
    var endColor: Color = .red
    var stops: [RouteStop] = []

    var body: some View {
        Map(initialPosition: .region(region)) {
            if coordinates.count >= 2 {
                MapPolyline(coordinates: coordinates)
                    .stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            // Mark recorded deviations (points kept off the matched road) in orange.
            ForEach(deviations.indices, id: \.self) { i in
                if deviations[i].count >= 2 {
                    MapPolyline(coordinates: deviations[i])
                        .stroke(.orange, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                } else {
                    MapCircle(center: deviations[i][0], radius: 18).foregroundStyle(.orange.opacity(0.7))
                }
            }
            Annotation("Start", coordinate: start) { pin(startColor) }
            ForEach(Array(stops.enumerated()), id: \.element.id) { i, stop in
                Annotation("Stop \(i + 1)", coordinate: stop.coordinate) { stopPin(i + 1) }
            }
            Annotation("End", coordinate: end) { pin(endColor) }
        }
        .mapStyle(.standard(elevation: .flat))
        // Reserve the strip the endpoint labels sit on: without this the labels were painted straight
        // over the map's own End pin and the Apple Maps logo / Legal link (which MapKit requires stay
        // visible). An inset moves both the attribution and the framed camera above the labels.
        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: 78) }
        // `initialPosition` is consumed exactly once, at the map's first layout — `TripRouteMap`
        // keeps its view identity across re-renders (e.g. toggling the favorite star), so a new
        // `region` value after that (Trim Trip cutting a stationary tail, or a stop added via
        // `stopsCard`) was silently ignored: the polyline/pins visibly updated but the camera stayed
        // framed on the pre-edit bounding box. Keying `.id` on the region forces a fresh map identity
        // — and a fresh `initialPosition` read — whenever it genuinely changes, without resetting on
        // every unrelated re-render (the id string stays the same then).
        .id("\(region.center.latitude),\(region.center.longitude),\(region.span.latitudeDelta),\(region.span.longitudeDelta)")
    }

    private func pin(_ color: Color) -> some View {
        ZStack {
            Circle().fill(color).frame(width: 16, height: 16)
            Circle().stroke(.white, lineWidth: 2).frame(width: 16, height: 16)
        }
    }

    private func stopPin(_ number: Int) -> some View {
        Text("\(number)")
            .font(.caption2.weight(.bold)).foregroundStyle(.white)
            .frame(width: 18, height: 18)
            .background(.orange, in: .circle)
            .overlay(Circle().stroke(.white, lineWidth: 1.5))
    }
}

extension MKCoordinateRegion {
    /// A region that encloses all coordinates with a little padding.
    static func enclosing(_ coords: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
        guard let first = coords.first else {
            return .init(center: .init(latitude: 0, longitude: 0),
                         span: .init(latitudeDelta: 1, longitudeDelta: 1))
        }
        var minLat = first.latitude, maxLat = first.latitude
        var minLng = first.longitude, maxLng = first.longitude
        for c in coords {
            minLat = min(minLat, c.latitude); maxLat = max(maxLat, c.latitude)
            minLng = min(minLng, c.longitude); maxLng = max(maxLng, c.longitude)
        }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLng + maxLng) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max(0.005, (maxLat - minLat) * 1.4),
                                    longitudeDelta: max(0.005, (maxLng - minLng) * 1.4))
        return .init(center: center, span: span)
    }
}
