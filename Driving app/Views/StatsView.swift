import SwiftUI
import SwiftData
import Charts

/// The insights home (Flighty-for-cars). Pure, local-first stats computed from recorded `DriveTrip`s,
/// plus the network-backed gas-spending summary (cached + stale-while-revalidate). Users can reorder
/// and hide cards. Lives on its own tab, split out from the operational Drive tab.
struct StatsView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \DriveTrip.date, order: .reverse) private var allTrips: [DriveTrip]
    @Query private var settingsList: [UserSettings]
    @Query private var vehicles: [Vehicle]
    @Query(sort: \SavedPlace.sortOrder) private var savedPlaces: [SavedPlace]
    @Query(sort: \PayerGroup.sortOrder) private var payerGroups: [PayerGroup]
    @Environment(\.tabActivityToken) private var activityToken

    private var fuelPrice: Double { settingsList.first?.fuelPricePerGallon ?? 3.75 }

    @State private var memo = StatsMemo()
    @State private var gas: APIStats?
    @State private var lastUpdated: Date?
    @State private var isRefreshing = false
    @State private var showingEditLayout = false

    // Persisted layout: the card order and which cards are hidden.
    @AppStorage("dashboard.order") private var savedOrder = ""
    @AppStorage("dashboard.hidden") private var savedHidden = ""

    private var orderedWidgets: [StatCard] { StatCard.parseOrder(savedOrder) }
    private var hiddenWidgets: Set<StatCard> { StatCard.parseHidden(savedHidden) }

    var body: some View {
        NavigationStack {
            ScrollView { scrollContent }
                .background(.black)
                .navigationTitle("Stats")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showingEditLayout = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel("Edit stats layout")
                    }
                }
                .sheet(isPresented: $showingEditLayout) { StatsLayoutEditor() }
                // `loadGas()` only ever refreshed `/api/stats` (the "Gas spending" card) — every other
                // card on this page (totals, "Who's paying", records, by-car, by-category, monthly,
                // latest trip) is computed from `@Query allTrips`, whose only source of server-side
                // edits (category/notes/favorite/payer changed on the web dashboard) is
                // `TripStore.pullRemoteEdits` — which pull-to-refresh here never called. Those cards
                // only ever caught up if some OTHER screen (Trips) happened to pull the edit in first,
                // which then propagated here for free via the shared `@Query`. Matches this tab
                // exactly: pull-to-refresh does nothing, but leaving and coming back (via Trips) does.
                .refreshable { await TripStore.pullRemoteEdits(context: context, force: true); await loadGas() }
                // `.task(id:)` so this refetches on every tab revisit / app-foreground, not just the
                // first time this view is created (a bare `.task` doesn't refire on a tab switch).
                .task(id: activityToken) { await TripStore.pullRemoteEdits(context: context); await loadGas() }
        }
    }

    private var scrollContent: some View {
        // Compute the (potentially large) stats roll-up once per render instead of once per section.
        let fillUps = Dictionary(vehicles.compactMap { v in v.lastFilledUp.map { (v.name, $0) } },
                                 uniquingKeysWith: { a, _ in a })
        // Recomputed only when the trips (or fill-up dates) actually change — not on every redraw
        // (the gas load, the refresh spinner, a tab flip each used to re-run the whole roll-up).
        var h = Hasher()
        h.combine(allTrips.count)
        // Every field `DrivingStats` reads; one left out shows old numbers after an edit to it.
        for t in allTrips {
            h.combine(t.date); h.combine(t.endDate); h.combine(t.duration); h.combine(t.distance)
            h.combine(t.categoryRaw); h.combine(t.paidByRaw); h.combine(t.vehicleName)
            h.combine(t.estimatedGallons); h.combine(t.maxSpeed); h.combine(t.scheduledArrival)
        }
        for (k, v) in fillUps.sorted(by: { $0.key < $1.key }) { h.combine(k); h.combine(v) }
        let stats = memo.stats(token: h.finalize()) { DrivingStats(trips: allTrips, fillUps: fillUps) }
        let widgets = orderedWidgets.filter { !hiddenWidgets.contains($0) && isAvailable($0, stats) }
        return VStack(spacing: 20) {
            if allTrips.isEmpty { emptyState }
            ForEach(widgets, id: \.self) { widget in
                widgetView(widget, stats: stats)
            }
            LastUpdatedBanner(lastUpdated: lastUpdated, isRefreshing: isRefreshing)
        }
        .padding(.horizontal).padding(.bottom, 20)
    }

    /// Whether a card has data to show right now (independent of the user hiding it).
    private func isAvailable(_ widget: StatCard, _ stats: DrivingStats) -> Bool {
        switch widget {
        case .hero, .paidBy, .records, .routes, .patterns: return !allTrips.isEmpty
        case .byCar:    return !stats.byCar.isEmpty
        case .monthly:  return stats.monthly.count > 1
        case .category: return !stats.byCategory.isEmpty
        case .onTime:   return stats.scheduledCount > 0
        case .gas:      return true
        case .recent:   return allTrips.first != nil
        }
    }

    @ViewBuilder
    private func widgetView(_ widget: StatCard, stats: DrivingStats) -> some View {
        switch widget {
        case .hero:     heroStats(stats)
        case .paidBy:   paidBySection(stats)
        case .records:  recordsStrip(stats)
        case .routes:   TopRoutesCard(trips: allTrips, places: savedPlaces)
        case .patterns: PatternsCard(trips: allTrips, places: savedPlaces)
        case .byCar:    byCarSection(stats)
        case .monthly:  monthlySection(stats)
        case .category: categorySection(stats)
        case .onTime:   onTimeSection(stats)
        case .gas:      gasSection
        case .recent:   if let trip = allTrips.first { recentTripSection(trip) }
        }
    }

    // MARK: - Hero totals (Flighty-style)

    private func heroStats(_ stats: DrivingStats) -> some View {
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 12) {
            HeroTile(icon: "road.lanes", tint: .blue, value: format(stats.totalMiles), unit: "miles driven",
                     sub: String(format: "%.0f mi avg / trip", stats.avgDriveMiles))
            HeroTile(icon: "clock.fill", tint: .orange, value: DrivingStats.duration(stats.totalSeconds), unit: "time driving",
                     sub: String(format: "%.0f mph avg", stats.avgMph))
            HeroTile(icon: "fuelpump.fill", tint: .green, value: String(format: "%.1f", stats.totalGallons), unit: "gal burned",
                     sub: stats.avgMpg > 0 ? String(format: "%.0f MPG effective", stats.avgMpg) : "—")
            HeroTile(icon: "flag.checkered", tint: .purple, value: "\(stats.driveCount)", unit: stats.driveCount == 1 ? "drive logged" : "drives logged",
                     sub: stats.byCar.count.things("car"))
        }
    }

    // MARK: - Who's paying (the core feature)

    private func paidBySection(_ stats: DrivingStats) -> some View {
        let price = fuelPrice
        let total = max(stats.totalCost(pricePerGallon: price), 0.01)
        // Every payer that appears in the trip history, resolved to its group — includes an archived
        // (removed-from-pickers) group so its historical spending isn't silently dropped, but never
        // shows one with zero drives (e.g. a brand-new, never-used group).
        let keys = Set(payerGroups.map(\.key)).union(stats.byPayer.keys)
        let order = Dictionary(uniqueKeysWithValues: payerGroups.enumerated().map { ($1.key, $0) })
        let payers = keys
            .map { PayerGroup.resolve(key: $0, in: payerGroups) }
            .filter { stats.drives(for: $0.key) > 0 }
            .sorted { (order[$0.key] ?? .max) < (order[$1.key] ?? .max) }
        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Who's paying for gas", "dollarsign.circle.fill")
            ForEach(payers) { payer in
                let cost = stats.cost(for: payer.key, pricePerGallon: price)
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(payer.name, systemImage: payer.icon)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(payer.color)
                        Spacer()
                        Text(cost, format: .currency(code: "USD"))
                            .font(.system(.title3, design: .rounded, weight: .bold))
                    }
                    GeometryReader { geo in
                        Capsule().fill(payer.color.gradient)
                            .frame(width: max(6, geo.size.width * CGFloat(cost / total)), height: 8)
                    }
                    .frame(height: 8)
                    Text("\(stats.drives(for: payer.key)) drives · \(format(stats.miles(for: payer.key))) mi · \(String(format: "%.1f", stats.gallons(for: payer.key))) gal")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text("Estimated at \(fuelPrice, format: .currency(code: "USD"))/gal — set the price in Settings.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - Records

    private func recordsStrip(_ stats: DrivingStats) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader("Records", "trophy.fill")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(stats.records, id: \.title) { r in
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: r.icon).font(.title3).foregroundStyle(.yellow)
                            Text(r.value).font(.system(.title3, design: .rounded, weight: .bold))
                            Text(r.title).font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(width: 110, alignment: .leading)
                        .padding()
                        .background(Color(.systemGray6), in: .rect(cornerRadius: 14))
                    }
                }
            }
        }
    }

    // MARK: - Time spent in different cars

    private func byCarSection(_ stats: DrivingStats) -> some View {
        let maxSeconds = stats.byCar.map(\.seconds).max() ?? 1
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Time in each car", "car.2.fill")
            ForEach(stats.byCar) { car in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(car.name).font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(DrivingStats.duration(car.seconds)) · \(format(car.miles)) mi")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    GeometryReader { geo in
                        Capsule().fill(.blue.gradient)
                            .frame(width: max(6, geo.size.width * CGFloat(car.seconds) / CGFloat(maxSeconds)), height: 8)
                    }
                    .frame(height: 8)
                    Text("\(car.count) drive\(car.count == 1 ? "" : "s") · \(String(format: "%.1f", car.gallons)) gal")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - Monthly activity

    private func monthlySection(_ stats: DrivingStats) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader("Miles per month", "chart.bar.fill")
            Chart(stats.monthly) { m in
                BarMark(x: .value("month", m.monthStart, unit: .month), y: .value("miles", m.miles))
                    .foregroundStyle(.blue.gradient)
                    .cornerRadius(4)
            }
            .chartXAxis { AxisMarks(values: .stride(by: .month)) { _ in AxisValueLabel(format: .dateTime.month(.narrow)) } }
            .frame(height: 150)
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - By category

    private func categorySection(_ stats: DrivingStats) -> some View {
        let maxMiles = stats.byCategory.map(\.miles).max() ?? 1
        return VStack(alignment: .leading, spacing: 10) {
            sectionHeader("By category", "square.grid.2x2.fill")
            ForEach(stats.byCategory) { c in
                HStack(spacing: 10) {
                    Image(systemName: c.category.icon).foregroundStyle(.blue).frame(width: 22)
                    Text(c.category.label).font(.subheadline)
                    Spacer()
                    Text("\(format(c.miles)) mi").font(.caption).foregroundStyle(.secondary)
                }
                GeometryReader { geo in
                    Capsule().fill(.blue.opacity(0.7))
                        .frame(width: max(6, geo.size.width * CGFloat(c.miles / maxMiles)), height: 6)
                }
                .frame(height: 6)
            }
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - On-time performance

    private func onTimeSection(_ stats: DrivingStats) -> some View {
        HStack(spacing: 16) {
            ZStack {
                Circle().stroke(.green.opacity(0.2), lineWidth: 8)
                Circle().trim(from: 0, to: stats.onTimePercent / 100)
                    .stroke(.green, style: StrokeStyle(lineWidth: 8, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(stats.onTimePercent))%").font(.headline.weight(.bold))
                    // The container below is hard-fixed at 64×64 with no room to grow; at large
                    // Dynamic Type sizes `.headline` alone needs far more width than that for "100%",
                    // drawing straight out of the ring and into the text stacked next to it. `HeroTile`
                    // right below already guards its own big numbers this way — this one didn't.
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            .frame(width: 64, height: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text("On-time performance").font(.subheadline.weight(.semibold))
                Text("\(stats.onTimeCount) of \(stats.scheduledCount.things("scheduled drive")) on time")
                    .font(.caption).foregroundStyle(.secondary)
                if let avg = stats.avgDelaySeconds {
                    Text(avg > 60 ? "Avg \(Fmt.duration(avg)) delayed" : avg < -60 ? "Avg \(Fmt.duration(-avg)) early" : "On schedule")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(avg > 60 ? .orange : .green)
                }
            }
            Spacer()
        }
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - Gas (network, cached + freshness)

    private var gasSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("Gas spending", "dollarsign.circle.fill")
            if let g = gas {
                Text(g.totalSpent, format: .currency(code: "USD"))
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                if g.totalSpent > 0 {
                    // The backend's own per-payer breakdown (`selfPaid`/`parentsPaid`) is a fixed
                    // two-bucket schema that can't reflect a 3rd+ custom payer group, so it's
                    // deliberately not shown here — the "Who's paying for gas" card above already
                    // covers this, computed locally and fully dynamic across every group.
                    Text("See \"Who's paying for gas\" above for the breakdown by payer.")
                        .font(.caption2).foregroundStyle(.tertiary)
                } else {
                    Text("No fuel purchases logged yet").font(.subheadline).foregroundStyle(.secondary)
                }
            } else if isRefreshing {
                HStack(spacing: 10) { ProgressView(); Text("Loading gas log…").font(.subheadline).foregroundStyle(.secondary) }
            } else {
                Text("Gas log unavailable").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 16))
    }

    // MARK: - Latest trip / empty

    private var emptyState: some View {
        ContentUnavailableView("No drives yet", systemImage: "car.fill",
            description: Text("Track a drive and your stats will show up here."))
            .frame(maxWidth: .infinity).padding(.vertical, 30)
    }

    private func recentTripSection(_ trip: DriveTrip) -> some View {
        NavigationLink {
            TripDetailView(trip: trip)
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Latest Trip").font(.headline)
                    Spacer()
                    if trip.delaySeconds != nil {
                        StatusChip(status: .forTrip(delaySeconds: trip.delaySeconds), compact: true)
                    }
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(PlaceNamer.name(for: trip.startCoordinate, fallback: trip.startAddress, in: savedPlaces)).font(.subheadline.weight(.medium)).lineLimit(1)
                        Label(PlaceNamer.name(for: trip.endCoordinate, fallback: trip.endAddress, in: savedPlaces), systemImage: "airplane.arrival").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(String(format: "%.1f mi", trip.distance)).font(.subheadline.weight(.semibold))
                        Text(trip.date, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding().background(Color(.systemGray6), in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String, _ icon: String) -> some View {
        Label(title, systemImage: icon).font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func format(_ miles: Double) -> String {
        miles >= 1000 ? String(format: "%.0f", miles) : String(format: "%.1f", miles)
    }

    // MARK: - Gas load (stale-while-revalidate + freshness)

    private func loadGas() async {
        if gas == nil, let cached = Self.cachedGas() {
            gas = cached.stats
            lastUpdated = cached.date
        }
        isRefreshing = true
        do {
            let fresh = try await APIClient.fetchStats()
            gas = fresh
            lastUpdated = .now
            Self.cacheGas(fresh, at: .now)
        } catch { /* keep cached */ }
        isRefreshing = false
    }

    private static let gasCacheKey = "dashboard.cachedGas"
    private static let gasDateKey = "dashboard.cachedGasDate"

    private static func cachedGas() -> (stats: APIStats, date: Date)? {
        guard let data = UserDefaults.standard.data(forKey: gasCacheKey),
              let stats = try? JSONDecoder().decode(APIStats.self, from: data) else { return nil }
        let date = UserDefaults.standard.object(forKey: gasDateKey) as? Date ?? .now
        return (stats, date)
    }

    private static func cacheGas(_ stats: APIStats, at date: Date) {
        if let data = try? JSONEncoder().encode(stats) {
            UserDefaults.standard.set(data, forKey: gasCacheKey)
            UserDefaults.standard.set(date, forKey: gasDateKey)
        }
    }
}

private struct HeroTile: View {
    let icon: String, tint: Color, value: String, unit: String, sub: String
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon).font(.title3.weight(.medium)).foregroundStyle(tint)
            Text(value).font(.system(.title, design: .rounded, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
            Text(unit).font(.subheadline).foregroundStyle(.secondary)
            Text(sub).font(.caption2).foregroundStyle(.tertiary)
        }
        // `maxWidth` alone left `maxHeight` unconstrained, so in the 2-column `LazyVGrid` a tile
        // whose `unit`/`sub` text happens to wrap (large Dynamic Type, or just a longer string —
        // "50 MPG effective" vs. "—") grew taller than its row neighbor, whose shorter gray card then
        // sat vertically centered in the taller row instead of matching it — visibly ragged card
        // heights across the grid.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding()
        .background(Color(.systemGray6), in: .rect(cornerRadius: 14))
    }
}

// MARK: - Editable stats layout

/// A rearrangeable/hideable card on the Stats tab. Declaration order is the default layout.
enum StatCard: String, CaseIterable, Identifiable {
    case hero, paidBy, records, routes, patterns, byCar, monthly, category, onTime, gas, recent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hero:     "Totals"
        case .paidBy:   "Who's Paying"
        case .records:  "Records"
        case .routes:   "Top Routes"
        case .patterns: "Patterns"
        case .byCar:    "Time in Each Car"
        case .monthly:  "Miles Per Month"
        case .category: "By Category"
        case .onTime:   "On-Time Performance"
        case .gas:      "Gas Spending"
        case .recent:   "Latest Trip"
        }
    }

    var icon: String {
        switch self {
        case .hero:     "chart.bar.fill"
        case .paidBy:   "dollarsign.circle.fill"
        case .records:  "trophy.fill"
        case .routes:   "arrow.triangle.swap"
        case .patterns: "calendar.badge.clock"
        case .byCar:    "car.fill"
        case .monthly:  "chart.xyaxis.line"
        case .category: "tag.fill"
        case .onTime:   "clock.fill"
        case .gas:      "fuelpump.fill"
        case .recent:   "map.fill"
        }
    }

    /// Parse the saved order, appending any cards missing from it (e.g. added in a newer build)
    /// at the end so new cards still appear.
    static func parseOrder(_ raw: String) -> [StatCard] {
        let saved = raw.split(separator: ",").compactMap { StatCard(rawValue: String($0)) }
        return saved + allCases.filter { !saved.contains($0) }
    }

    static func parseHidden(_ raw: String) -> Set<StatCard> {
        Set(raw.split(separator: ",").compactMap { StatCard(rawValue: String($0)) })
    }
}

/// Reorder (drag) and show/hide (eye) the Stats cards. Changes persist immediately.
struct StatsLayoutEditor: View {
    @AppStorage("dashboard.order") private var savedOrder = ""
    @AppStorage("dashboard.hidden") private var savedHidden = ""
    @Environment(\.dismiss) private var dismiss

    @State private var order: [StatCard] = []
    @State private var hidden: Set<StatCard> = []

    var body: some View {
        NavigationStack {
            List {
                Text("Drag to reorder · tap the eye to show or hide")
                    .font(.caption).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                ForEach(order) { widget in
                    row(widget)
                }
                .onMove { indices, dest in
                    order.move(fromOffsets: indices, toOffset: dest)
                    persist()
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit Stats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onAppear {
                order = StatCard.parseOrder(savedOrder)
                hidden = StatCard.parseHidden(savedHidden)
            }
        }
    }

    @ViewBuilder
    private func row(_ widget: StatCard) -> some View {
        let isHidden = hidden.contains(widget)
        HStack(spacing: 12) {
            Image(systemName: widget.icon).foregroundStyle(.blue).frame(width: 24)
            Text(widget.title)
            Spacer()
            Button {
                Haptics.selection()
                if isHidden { hidden.remove(widget) } else { hidden.insert(widget) }
                persist()
            } label: {
                Image(systemName: isHidden ? "eye.slash" : "eye")
                    .foregroundStyle(isHidden ? Color.secondary : Color.green)
            }
            .buttonStyle(.plain)
        }
        .opacity(isHidden ? 0.5 : 1)
    }

    private func persist() {
        savedOrder = order.map(\.rawValue).joined(separator: ",")
        savedHidden = hidden.map(\.rawValue).joined(separator: ",")
    }
}


/// Holds the last computed `DrivingStats` so a redraw with unchanged trips doesn't recompute it.
/// A plain class on purpose: updating it during `body` must not itself trigger another render.
final class StatsMemo {
    private var token: Int?
    private var value: DrivingStats?
    func stats(token: Int, compute: () -> DrivingStats) -> DrivingStats {
        if let value, self.token == token { return value }
        let v = compute()
        self.token = token; self.value = v
        return v
    }
}
