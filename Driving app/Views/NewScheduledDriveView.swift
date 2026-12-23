import SwiftUI
import SwiftData
import MapKit

/// Create a scheduled drive. Arrival auto-fills from the predicted travel time (MapKit ETA)
/// between the start and destination, and the drive can repeat.
struct NewScheduledDriveView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query private var vehicles: [Vehicle]
    @Query(sort: \PayerGroup.sortOrder) private var payerGroups: [PayerGroup]
    /// Most-recent schedules first — used to prefill non-location/time details on a new drive.
    @Query(sort: \ScheduledDrive.createdAt, order: .reverse) private var recentDrives: [ScheduledDrive]

    /// When non-nil the form edits this existing drive in place rather than creating a new one.
    private let editing: ScheduledDrive?
    /// The specific occurrence being edited (for a repeating drive), so "change only this one" can
    /// target the right date.
    private let occurrenceDate: Date?

    @State private var showRepeatChoice = false

    /// Which occurrences an edit to a repeating drive applies to.
    private enum EditScope { case all, thisOccurrence }

    @State private var title = ""
    @State private var startAddress = ""
    @State private var endAddress = ""
    @State private var departure = defaultDeparture()
    @State private var repeatRule: RepeatRule = .weekdays
    @State private var category: TripCategory = .work
    @State private var paidBy: String = PayerGroup.selfKey
    @State private var vehicleName: String?
    @State private var notes = ""

    @State private var startCoord: CLLocationCoordinate2D?
    @State private var endCoord: CLLocationCoordinate2D?
    /// Intermediate stops (multi-stop): start → stops → destination.
    @State private var stops: [RouteStop] = []
    @State private var travelSeconds: Int?
    /// The raw MapKit driving-only ETA (seconds), without any dwell time added. Used so the
    /// dwell stepper can adjust the total in real-time without re-fetching from MapKit.
    @State private var drivingSeconds: Int?
    @State private var arrivalOverride: Date?
    @State private var calculating = false
    @State private var routeError: String?
    @State private var didPrefill = false
    /// Bumped on every `recalcETA()` call so a slower, now-superseded fetch (address pickers and the
    /// stop-remove button each fire their own `Task { await recalcETA() }`, with nothing before this
    /// serializing them) recognizes it's stale and discards itself instead of overwriting fresher
    /// results — or, worse, indexing `result.legSeconds` against a `stops` array that has since grown
    /// past what that particular route actually covers.
    @State private var etaRequestID = 0

    init(editing: ScheduledDrive? = nil, occurrenceDate: Date? = nil) {
        self.editing = editing
        self.occurrenceDate = occurrenceDate
        if let d = editing {
            _title = State(initialValue: d.title)
            _startAddress = State(initialValue: d.startAddress)
            _endAddress = State(initialValue: d.endAddress)
            // For a repeating drive opened on a specific occurrence, show THAT occurrence's
            // departure/arrival (not the series anchor), so editing it reads naturally.
            let budget = d.scheduledArrival.timeIntervalSince(d.departure)
            let dep = (d.repeatRule != .none ? occurrenceDate : nil) ?? d.departure
            _departure = State(initialValue: dep)
            _arrivalOverride = State(initialValue: dep.addingTimeInterval(budget))
            _repeatRule = State(initialValue: d.repeatRule)
            _category = State(initialValue: d.category)
            _paidBy = State(initialValue: d.paidByRaw)
            _vehicleName = State(initialValue: d.vehicleName)
            _notes = State(initialValue: d.notes ?? "")
            _startCoord = State(initialValue: d.startCoordinate)
            _endCoord = State(initialValue: d.endCoordinate)
            _stops = State(initialValue: d.stops)
            _travelSeconds = State(initialValue: d.estimatedTravelTime)
            // Seed the driving-only baseline by subtracting any previously-saved dwell so the
            // stepper can adjust totals without a round-trip to MapKit.
            let savedDwell = d.stops.reduce(0) { $0 + $1.dwellMinutes * 60 }
            _drivingSeconds = State(initialValue: max(0, d.estimatedTravelTime - savedDwell))
        }
    }

    private var arrival: Date {
        arrivalOverride ?? departure.addingTimeInterval(TimeInterval(travelSeconds ?? 0))
    }

    /// Start and destination must be meaningfully different — UNLESS there are intermediate stops,
    /// which makes it a valid round trip (Home → Grocery → Home).
    private var sameStartAndEnd: Bool {
        guard let s = startCoord, let e = endCoord else { return false }
        return pickedStops.isEmpty && s.distanceMeters(to: e) < 50
    }

    /// A stop row added (`stops.append(RouteStop(address: "", lat: 0, lng: 0))`) but never given an
    /// address — `drive.stops = pickedStops` (in `apply`/`makeDrive`) silently drops any such row on
    /// save, discarding whatever dwell time was set on it too, with nothing telling the user their
    /// stop never made it in.
    private var hasEmptyStop: Bool { stops.contains { $0.lat == 0 && $0.lng == 0 } }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty
            && startCoord != nil && endCoord != nil && travelSeconds != nil
            && !sameStartAndEnd && !hasEmptyStop
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Drive") {
                    TextField("Title (e.g. Morning Commute)", text: $title)
                    AddressPickerRow(title: "Start", systemImage: "flag.fill",
                                     address: $startAddress, coordinate: $startCoord) {
                        Task { await recalcETA() }
                    }
                    ForEach(Array(stops.enumerated()), id: \.element.id) { index, _ in
                        HStack(spacing: 8) {
                            AddressPickerRow(title: "Stop \(index + 1)",
                                             systemImage: "\(index + 1).circle.fill",
                                             address: stopBinding(index).address,
                                             coordinate: stopBinding(index).coordinate) {
                                Task { await recalcETA() }
                            }
                            Button {
                                stops.remove(at: index)
                                Task { await recalcETA() }
                            } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove stop \(index + 1)")
                        }
                        // Clock-style dwell picker: collapses to a row, expands to a wheel on tap.
                        DwellTimePicker(
                            minutes: dwellBinding(index),
                            stopLabel: "at stop \(index + 1)"
                        )
                        .onChange(of: index < stops.count ? stops[index].dwellMinutes : 0) { _, _ in
                            arrivalOverride = nil
                            if let base = drivingSeconds { travelSeconds = base + totalDwellSeconds }
                        }
                        .padding(.leading, 28)
                    }
                    Button {
                        stops.append(RouteStop(address: "", lat: 0, lng: 0))
                    } label: {
                        Label("Add stop", systemImage: "plus.circle.fill").font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(.blue)
                    AddressPickerRow(title: "Destination", systemImage: "mappin",
                                     address: $endAddress, coordinate: $endCoord) {
                        Task { await recalcETA() }
                    }
                    if calculating {
                        HStack {
                            ProgressView()
                            Text("Calculating travel time…").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let routeError {
                        Label(routeError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if sameStartAndEnd {
                        Label("Start and destination are the same place.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if hasEmptyStop {
                        Label("Pick an address for every stop, or remove it.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }

                Section("Schedule") {
                    DatePicker("Departure", selection: $departure)
                        .onChange(of: departure) { _, _ in arrivalOverride = nil }

                    HStack {
                        Label("Predicted travel", systemImage: "clock.arrow.circlepath")
                        Spacer()
                        Text(travelSeconds.map(travelString) ?? "—")
                            .foregroundStyle(.secondary)
                    }

                    DatePicker("Arrival (auto-filled)", selection: Binding(
                        get: { arrival },
                        set: { arrivalOverride = $0 }
                    ))
                    .disabled(travelSeconds == nil)
                    if travelSeconds != nil {
                        let dwellTotal = totalDwellSeconds
                        Text(dwellTotal > 0
                             ? "Drive time + \(dwellTotal / 60) min at stops. Adjust if you like."
                             : "Auto-filled from the predicted drive time. Adjust if you like.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }

                    Picker("Repeats", selection: $repeatRule) {
                        ForEach(RepeatRule.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                }

                Section("Details") {
                    Picker("Paid by", selection: $paidBy) {
                        // Includes the current selection even if archived since — editing an older
                        // schedule whose payer group has since been removed from pickers otherwise
                        // left this menu with nothing selected at all (its tag matches none of the
                        // rows) and silently swapped `paidBy` to whatever the menu's first row
                        // happened to be the moment the user touched it.
                        ForEach(payerGroups.filter { !$0.isArchived || $0.key == paidBy }) { group in
                            Label(group.name, systemImage: group.icon).tag(group.key)
                        }
                    }
                    Picker("Category", selection: $category) {
                        ForEach(TripCategory.allCases, id: \.self) {
                            Label($0.label, systemImage: $0.icon).tag($0)
                        }
                    }
                    if !vehicles.isEmpty {
                        Picker("Vehicle", selection: $vehicleName) {
                            Text("None").tag(String?.none)
                            ForEach(vehicles) { v in Text(v.name).tag(String?.some(v.name)) }
                        }
                    }
                    TextField("Notes (optional)", text: $notes, axis: .vertical)
                        .lineLimit(2)
                }
            }
            .navigationTitle(editing == nil ? "New Scheduled Drive" : "Edit Scheduled Drive")
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDismissable()
            .onAppear(perform: prefillFromLast)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(editing == nil ? "Save" : "Done") { attemptSave() }.disabled(!canSave)
                }
            }
            .confirmationDialog("This drive repeats", isPresented: $showRepeatChoice, titleVisibility: .visible) {
                Button("Change Only This Drive") { performSave(scope: .thisOccurrence) }
                Button("Change All Future Drives") { performSave(scope: .all) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Apply your changes to just this one occurrence, or to the whole repeating series?")
            }
        }
    }

    /// Bindings into a specific stop, adapting `RouteStop`'s stored lat/lng to the address-picker's
    /// optional-coordinate binding. Bounds-checked so a remove mid-render can't crash.
    private func stopBinding(_ index: Int) -> (address: Binding<String>, coordinate: Binding<CLLocationCoordinate2D?>) {
        let address = Binding<String>(
            get: { index < stops.count ? stops[index].address : "" },
            set: { if index < stops.count { stops[index].address = $0 } }
        )
        let coordinate = Binding<CLLocationCoordinate2D?>(
            get: { index < stops.count && (stops[index].lat != 0 || stops[index].lng != 0) ? stops[index].coordinate : nil },
            set: { newValue in
                guard index < stops.count else { return }
                if let c = newValue { stops[index].lat = c.latitude; stops[index].lng = c.longitude }
                else { stops[index].lat = 0; stops[index].lng = 0 }
            }
        )
        return (address, coordinate)
    }

    /// Stops that have actually been picked (have a coordinate), in order.
    private var pickedStops: [RouteStop] { stops.filter { $0.lat != 0 || $0.lng != 0 } }

    /// Sum of dwell minutes across all stops that have been filled in, converted to seconds.
    private var totalDwellSeconds: Int {
        pickedStops.reduce(0) { $0 + $1.dwellMinutes * 60 }
    }

    /// A binding into `stops[index].dwellMinutes`, bounds-checked so a mid-render remove can't crash.
    private func dwellBinding(_ index: Int) -> Binding<Int> {
        Binding(
            get: { index < stops.count ? stops[index].dwellMinutes : 0 },
            set: { if index < stops.count { stops[index].dwellMinutes = $0 } }
        )
    }

    /// Recompute the predicted travel time across every leg (start → stops → destination).
    /// Driving ETA is stored separately in `drivingSeconds`; dwell time is added on top so the
    /// stepper can adjust totals instantly without hitting MapKit again.
    private func recalcETA() async {
        guard let s = startCoord, let e = endCoord else { return }
        etaRequestID += 1
        let requestID = etaRequestID
        calculating = true
        routeError = nil
        let waypoints = [s] + pickedStops.map(\.coordinate) + [e]
        // Predict with traffic as of the chosen departure time, and let each stop's dwell push the next
        // leg's start later (rush hour at 8am ≠ midday).
        let result = await RouteMatcher.multiLegRoute(through: waypoints, departure: departure,
                                                      dwellSeconds: pickedStops.map { $0.dwellMinutes * 60 })
        // A newer edit (another stop picked, or removed) fired its own `recalcETA()` while this one
        // was in flight — MapKit's completion order doesn't match request order, so without this a
        // slower, now-stale response could land last and silently overwrite the fresher one (wrong
        // predicted travel time saved onto the schedule), or — since `stops` may have grown or
        // shrunk since this request started — index `result.legSeconds` out of bounds and trap.
        guard requestID == etaRequestID else { return }
        calculating = false
        if let result {
            var legIdx = 0
            for i in stops.indices where stops[i].lat != 0 || stops[i].lng != 0 {
                guard legIdx < result.legSeconds.count else { break }
                stops[i].legDriveSeconds = result.legSeconds[legIdx]
                legIdx += 1
            }
            drivingSeconds = result.seconds
            travelSeconds = result.seconds + totalDwellSeconds
            arrivalOverride = nil
        } else {
            routeError = "Couldn't find a driving route through these places. Check the addresses and your connection."
        }
    }

    /// On a brand-new drive, copy the non-location/time details from the most recent schedule so
    /// repeated trips don't have to be reconfigured every time.
    private func prefillFromLast() {
        guard editing == nil, !didPrefill else { return }
        didPrefill = true
        guard let last = recentDrives.first else { return }
        repeatRule = last.repeatRule
        category = last.category
        paidBy = last.paidByRaw
        vehicleName = last.vehicleName
    }

    /// True when we're editing an existing *repeating* drive — the case where the user must choose
    /// whether the change applies to this one occurrence or the whole series.
    private var editingRepeating: Bool { editing?.repeatRule ?? .none != .none }

    /// Save tap: repeating edits ask "this one vs all"; everything else saves straight through.
    private func attemptSave() {
        guard canSave else { return }
        if editingRepeating {
            showRepeatChoice = true
        } else {
            performSave(scope: .all)
        }
    }

    private func performSave(scope: EditScope) {
        guard let s = startCoord, let e = endCoord, let travel = travelSeconds else { return }
        Haptics.success()
        if let drive = editing, scope == .all {
            // Apply to the whole series (or a one-time drive) — edit in place.
            apply(to: drive, s: s, e: e, travel: travel)
        } else if let drive = editing, scope == .thisOccurrence {
            // Change only this occurrence: skip it in the series and drop in a standalone one-time
            // drive carrying the edits. No new data model needed — reuses the skip mechanism.
            let original = (occurrenceDate ?? drive.statusReferenceDeparture())
            drive.skippedOccurrences.append(original)
            let one = makeDrive(s: s, e: e, travel: travel, repeatOverride: RepeatRule.none)
            context.insert(one)
        } else {
            context.insert(makeDrive(s: s, e: e, travel: travel, repeatOverride: nil))
        }
        try? context.save()
        // Best-effort mirror the new/edited drive to the web DB.
        Task { await ScheduledDriveStore.sync(context: context) }
        dismiss()
    }

    private func apply(to drive: ScheduledDrive, s: CLLocationCoordinate2D, e: CLLocationCoordinate2D, travel: Int) {
        drive.title = title
        drive.startAddress = startAddress
        drive.endAddress = endAddress
        drive.startLat = s.latitude; drive.startLng = s.longitude
        drive.endLat = e.latitude; drive.endLng = e.longitude
        let budget = arrival.timeIntervalSince(departure)
        drive.departure = seriesDeparture(for: drive)
        drive.estimatedTravelTime = travel
        drive.scheduledArrival = drive.departure.addingTimeInterval(budget)
        drive.stops = pickedStops
        drive.repeatRule = repeatRule
        drive.category = category
        drive.paidByRaw = paidBy
        drive.vehicleName = vehicleName
        drive.notes = notes.isEmpty ? nil : notes
    }

    /// The series' new first departure. The form shows the occurrence that was opened, not the first
    /// one, so storing the form's date would start the series there and delete every earlier
    /// occurrence. Instead the first departure moves by as many days as the user moved the occurrence,
    /// and takes the new time of day.
    private func seriesDeparture(for drive: ScheduledDrive) -> Date {
        guard drive.repeatRule != .none, repeatRule != .none, let shown = occurrenceDate else { return departure }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: shown), to: cal.startOfDay(for: departure)).day ?? 0
        let time = cal.dateComponents([.hour, .minute], from: departure)
        func moved(_ d: Date) -> Date {
            let day = cal.date(byAdding: .day, value: days, to: d) ?? d
            return cal.date(bySettingHour: time.hour ?? 0, minute: time.minute ?? 0, second: 0, of: day) ?? day
        }
        // Deleted and canceled occurrences are remembered by exact time; move them along, or they
        // would all come back.
        let first = moved(drive.departure)
        if first != drive.departure {
            drive.skippedOccurrences = drive.skippedOccurrences.map(moved)
            drive.canceledOccurrences = drive.canceledOccurrences.map(moved)
        }
        return first
    }

    private func makeDrive(s: CLLocationCoordinate2D, e: CLLocationCoordinate2D, travel: Int, repeatOverride: RepeatRule?) -> ScheduledDrive {
        let drive = ScheduledDrive(
            title: title,
            startAddress: startAddress, endAddress: endAddress,
            startLat: s.latitude, startLng: s.longitude,
            endLat: e.latitude, endLng: e.longitude,
            departure: departure,
            estimatedTravelTime: travel,
            scheduledArrival: arrival,
            repeatRule: repeatOverride ?? repeatRule,
            category: category,
            paidBy: paidBy,
            vehicleName: vehicleName,
            notes: notes.isEmpty ? nil : notes
        )
        drive.stops = pickedStops
        return drive
    }

    private func travelString(_ seconds: Int) -> String { Fmt.duration(seconds) }

    private static func defaultDeparture() -> Date {
        let cal = Calendar.current
        let now = Date()
        // Default to today at 8 AM; if that's already past, use the next round hour.
        let eightToday = cal.date(bySettingHour: 8, minute: 0, second: 0, of: now) ?? now
        if eightToday > now { return eightToday }
        let nextHour = cal.date(byAdding: .hour, value: 1, to: now) ?? now
        return cal.date(bySettingHour: cal.component(.hour, from: nextHour), minute: 0, second: 0, of: now) ?? now
    }
}
