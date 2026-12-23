import SwiftUI
import MapKit
import Charts
import Combine

/// Flightradar24-style replay: the camera follows a heading-aware marker along the track while a
/// rich telemetry bar (speed, heading, distance, clock) and a live speed strip update underneath.
struct RoutePlaybackView: View {
    let trip: DriveTrip
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var index: Double = 0
    @State private var playing = false
    @State private var rate: Double = 8
    @State private var follow = true
    @State private var graphMetric: GraphMetric = .speed
    /// The telemetry panel is a native detented sheet (Apple-Maps style) — always presented while
    /// playback is open. Detents give smooth, interruptible drag-to-resize for free.
    @State private var showPanel = true
    @State private var selectedDetent: PresentationDetent = .height(188)
    @State private var cameraPosition: MapCameraPosition

    /// Collapsed: just readouts + scrubber + transport. Expanded: adds sub-telemetry + graph.
    private let collapsedDetent = PresentationDetent.height(188)
    private let expandedDetent = PresentationDetent.fraction(0.52)
    private var isExpanded: Bool { selectedDetent == expandedDetent }

    /// What the bottom chart plots.
    enum GraphMetric: String, CaseIterable, Identifiable {
        case speed, altitude
        var id: String { rawValue }
        var label: String { self == .speed ? "Speed" : "Altitude" }
        var unit: String { self == .speed ? "mph" : "ft" }
        var icon: String { self == .speed ? "speedometer" : "mountain.2.fill" }
        var color: Color { self == .speed ? .green : .purple }
        func value(_ s: SpeedSample) -> Double { self == .speed ? s.mph : s.alt }
    }

    private let points: [TrackPoint]
    private let coords: [CLLocationCoordinate2D]
    /// The whole route, built once: MapKit keeps an overlay it is handed again unchanged.
    private let routeLine: MKPolyline
    /// The part already driven, up to `drivenIndex`. Rebuilt a couple of times a second; the short stretch
    /// from there to the marker is drawn separately, so a frame costs a few points instead of the whole trip.
    @State private var drivenLine = MKPolyline()
    @State private var drivenIndex = 0
    private let cumulativeMiles: [Double]
    private let headings: [Double]
    private let samples: [SpeedSample]
    private let totalSeconds: Double
    /// 30 fps so the marker glides between recorded points instead of snapping to each one.
    private static let fps = 30.0
    private let timer = Timer.publish(every: 1.0 / fps, on: .main, in: .common).autoconnect()

    struct SpeedSample: Identifiable, Equatable { let id: Int; let t: Double; let mph: Double; let alt: Double }

    init(trip: DriveTrip) {
        self.trip = trip
        let pts = trip.orderedPoints
        self.points = pts
        let coords = pts.map(\.coordinate)
        self.coords = coords
        self.routeLine = MKPolyline(coordinates: coords, count: coords.count)

        var cum: [Double] = pts.isEmpty ? [] : [0]
        for i in 1..<max(pts.count, 1) where i < pts.count {
            cum.append((cum.last ?? 0) + coords[i - 1].distanceMeters(to: coords[i]) / 1609.34)
        }
        self.cumulativeMiles = cum

        var hs = [Double](repeating: 0, count: pts.count)
        for i in pts.indices {
            let a = coords[max(0, i - 1)]
            let b = coords[min(pts.count - 1, i + (i == 0 ? 1 : 0))]
            hs[i] = RoutePlaybackView.bearing(from: a, to: b)
        }
        self.headings = hs

        let start = pts.first?.t ?? trip.date
        self.samples = Downsample.indices(count: pts.count, limit: 300) { pts[$0].speed }.map {
            SpeedSample(id: $0, t: pts[$0].t.timeIntervalSince(start), mph: pts[$0].speed, alt: pts[$0].altitude)
        }
        self.totalSeconds = pts.last.map { $0.t.timeIntervalSince(start) } ?? 0

        let center = pts.first?.coordinate ?? trip.startCoordinate
        _cameraPosition = State(initialValue: .camera(MapCamera(centerCoordinate: center, distance: 2200, heading: 0, pitch: 0)))
    }

    private var i: Int { min(points.count - 1, max(0, Int(index))) }
    private var current: TrackPoint? { points.indices.contains(i) ? points[i] : nil }

    /// Fractional progress between point `i` and `i+1`, for smooth interpolation.
    private var frac: Double { index - floor(index) }

    /// Marker position interpolated between adjacent recorded points so motion is continuous.
    private var markerCoordinate: CLLocationCoordinate2D? {
        guard points.indices.contains(i) else { return nil }
        guard i + 1 < points.count else { return coords[i] }
        let a = coords[i], b = coords[i + 1]
        let f = frac
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * f,
                                      longitude: a.longitude + (b.longitude - a.longitude) * f)
    }

    private var markerHeading: Double {
        let h0 = headings[safe: i] ?? 0
        guard i + 1 < headings.count else { return h0 }
        return Self.interpolateAngle(h0, headings[i + 1], frac)
    }

    /// Interpolated trip miles, for a continuously-updating distance readout.
    private var currentMiles: Double {
        let m0 = cumulativeMiles[safe: i] ?? 0
        guard i + 1 < cumulativeMiles.count else { return m0 }
        return m0 + (cumulativeMiles[i + 1] - m0) * frac
    }

    /// Interpolated speed, so the mph readout doesn't visibly step.
    private var currentSpeed: Double {
        let s0 = points[safe: i]?.speed ?? 0
        guard i + 1 < points.count else { return s0 }
        return s0 + (points[i + 1].speed - s0) * frac
    }

    var body: some View {
        // `followButton` used to be an `.overlay` attached to the RESULT of `.ignoresSafeArea()`, so
        // its alignment container was the expanded full-screen frame, not the safe area — its top
        // edge ended up in the status-bar/Dynamic-Island band, under this view's own inline nav bar.
        // A `ZStack` applies `.ignoresSafeArea()` only to the map layer, leaving the button in the
        // normal (safe-area-respecting) coordinate space, matching every other map screen in the app
        // (e.g. `LiveTrackingView`, whose recenter button is a sibling ZStack layer for the same
        // reason).
        ZStack(alignment: .topTrailing) {
            map.ignoresSafeArea()
            followButton
        }
            .navigationTitle("Route Playback")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .onReceive(timer) { _ in tick() }
            #if DEBUG
            // Screenshot runs can't tap: start playing with the panel open.
            .onAppear {
                if ProcessInfo.processInfo.environment["UITEST_PLAY"] == "1" { playing = true; selectedDetent = expandedDetent }
            }
            #endif
            .onChange(of: index) { _, _ in
                updateDrivenLine()
                if follow { recenter() }
            }
            // Pause playback when the device locks or the app is backgrounded, so the marker
            // doesn't silently run to the end while the screen is off.
            .onChange(of: scenePhase) { _, phase in if phase != .active { playing = false } }
            .sheet(isPresented: $showPanel) {
                telemetryPanel
                    .presentationDetents([collapsedDetent, expandedDetent], selection: $selectedDetent)
                    .presentationDragIndicator(.visible)
                    .presentationBackgroundInteraction(.enabled)
                    .presentationBackground {
                        Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 38))
                    }
                    .interactiveDismissDisabled()
                    .presentationContentInteraction(.resizes)
            }
    }

    // MARK: - Map

    private var map: some View {
        Map(position: $cameraPosition) {
            if points.count >= 2 {
                MapPolyline(routeLine)
                    .stroke(.blue.opacity(0.22), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                if drivenLine.pointCount >= 2 {
                    MapPolyline(drivenLine)
                        .stroke(.blue, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                }
                if drivenIndex <= i {
                    MapPolyline(coordinates: Array(coords[drivenIndex...i]) + [markerCoordinate ?? coords[i]])
                        .stroke(.blue, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                }
            }
            if let c = markerCoordinate {
                Annotation("", coordinate: c) { marker }
            }
        }
        .mapStyle(.standard(elevation: .flat))
        // Hide the default MapKit controls (the scale bar in particular collided with the clock
        // and notch since the map ignores the safe area); distance is shown in the telemetry bar.
        .mapControls { }
        // `recenter()` hard-writes the camera on every `index` change — up to 30/s while playing
        // (`tick()`) — so any pinch/pan/rotate the user made during playback was reverted within
        // ~33ms with no way to actually inspect the map while a replay runs; toggling `follow` off
        // was the only escape, and that ALSO immediately re-frames the camera to the whole route
        // (`followButton`'s action), losing wherever the user was just looking. Mirrors
        // `LiveTrackingView.mapLayer`'s identical fix: breaking the follow lock on user-initiated
        // pan/zoom, re-engaged only by explicitly tapping the follow button again.
        .simultaneousGesture(DragGesture(minimumDistance: 6).onChanged { _ in
            if follow { follow = false }
        })
        .simultaneousGesture(MagnifyGesture().onChanged { _ in
            if follow { follow = false }
        })
    }

    private var marker: some View {
        ZStack {
            Circle().fill(.blue.opacity(0.2)).frame(width: 40, height: 40)
            Circle().fill(.white).frame(width: 28, height: 28).shadow(radius: 2)
            Image(systemName: "location.north.fill")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.blue)
                .rotationEffect(.degrees(markerHeading))
        }
    }

    private var followButton: some View {
        Button {
            follow.toggle()
            if follow { recenter() }
            else { cameraPosition = .region(.enclosing(coords)) }
        } label: {
            Image(systemName: follow ? "location.fill" : "location")
                .font(.title3)
                .foregroundStyle(follow ? .white : .blue)
                .padding(12)
                .glassEffect(follow ? .regular.tint(.blue).interactive() : .regular.interactive(), in: .circle)
        }
        .padding(.trailing, 18)
        .padding(.top, 8)
    }

    // MARK: - Telemetry panel (native detented sheet)

    /// Content ordered so the essentials (readouts, scrubber, transport) show at the collapsed
    /// detent, and the sub-telemetry + graph are revealed as you drag the sheet up.
    private var telemetryPanel: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    bigReadout(String(format: "%.0f", currentSpeed), "mph", .green)
                    Divider().frame(height: 36)
                    bigReadout(headingText, "heading", .blue)
                    Divider().frame(height: 36)
                    bigReadout(String(format: "%.1f", currentMiles), "miles", .orange)
                    Divider().frame(height: 36)
                    bigReadout(clockString, "clock", .secondary)
                }

                if points.count > 1 {
                    Slider(value: $index, in: 0...Double(points.count - 1)) { editing in
                        if editing { playing = false }
                    }
                    .tint(.blue)
                }

                HStack(spacing: 28) {
                    Button { index = 0 } label: { Image(systemName: "backward.end.fill").font(.title3) }
                    Button {
                        if i >= points.count - 1 { index = 0 }
                        playing.toggle()
                    } label: {
                        Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 46))
                    }
                    rateMenu
                }
                .foregroundStyle(.blue)

                if isExpanded {
                    Divider()
                    subTelemetry
                    graphHeader
                    speedStrip
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 20)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private var rateMenu: some View {
        // Speed picker — updates `rate` live, so playback speed changes mid-playback.
        Menu {
            ForEach([1.0, 2.0, 4.0, 8.0, 16.0, 32.0], id: \.self) { r in
                Button { rate = r } label: {
                    Label("\(Int(r))×", systemImage: rate == r ? "checkmark" : "")
                }
            }
        } label: {
            Text("\(Int(rate))×").font(.subheadline.weight(.semibold)).foregroundStyle(.blue)
                .frame(width: 44, height: 30)
                .glassEffect(.regular, in: .capsule)
        }
    }

    /// Dropdown to choose which metric the chart plots, plus the live value.
    private var graphHeader: some View {
        HStack {
            Menu {
                Picker("Graph", selection: $graphMetric.animation()) {
                    ForEach(GraphMetric.allCases) { m in
                        Label(m.label, systemImage: m.icon).tag(m)
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: graphMetric.icon).font(.caption2)
                    Text(graphMetric.label).font(.caption.weight(.semibold))
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(graphMetric.color)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(graphMetric.color.opacity(0.12), in: .capsule)
            }
            Spacer()
            Text(String(format: "%.0f %@", graphMetric == .speed ? currentSpeed : (current?.altitude ?? 0), graphMetric.unit))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
        }
    }

    private var speedStrip: some View {
        PlaybackChart(samples: samples, metric: graphMetric, totalSeconds: totalSeconds)
            .equatable()   // the chart itself never changes while playing; only the line over it moves
            .overlay {
                GeometryReader { geo in
                    if let c = current, let start = points.first?.t, totalSeconds > 0 {
                        Rectangle().fill(.blue).frame(width: 2)
                            .position(x: geo.size.width * c.t.timeIntervalSince(start) / totalSeconds,
                                      y: geo.size.height / 2)
                    }
                }
            }
            .frame(height: 46)
    }

    private var subTelemetry: some View {
        HStack(spacing: 16) {
            subItem("mountain.2.fill", String(format: "%.0f ft", current?.altitude ?? 0), "altitude")
            subItem("location.north.line.fill", String(format: "%.0f°", headings[safe: i] ?? 0), "course")
            subItem("scope", String(format: "±%.0f m", current?.accuracy ?? 0), "accuracy")
        }
        .frame(maxWidth: .infinity)
    }

    private func subItem(_ icon: String, _ value: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.caption2).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(value).font(.caption.weight(.semibold))
                Text(label).font(.system(size: 9)).foregroundStyle(.tertiary)
            }
        }
    }

    private func bigReadout(_ value: String, _ unit: String, _ tint: Color) -> some View {
        VStack(spacing: 1) {
            Text(value).font(.system(.title3, design: .rounded, weight: .bold))
                .foregroundStyle(tint == .secondary ? .primary : tint)
                // No `lineLimit` meant a value that doesn't fit its ~1/4-of-the-row share WRAPPED
                // instead of truncating — most visibly `clockString`'s 12-hour "10:45 AM" in a US
                // locale, which reliably wraps to two lines at this row's per-column width. The
                // `.firstTextBaseline`-aligned row then grows taller only for that one column,
                // dropping its caption below its three siblings' and shoving the collapsed sheet's
                // already-tight content down.
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(unit).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Logic

    private func tick() {
        guard playing, points.count > 1 else { return }
        index += rate / Self.fps
        if index >= Double(points.count - 1) {
            index = Double(points.count - 1)
            playing = false
        }
    }

    private func updateDrivenLine() {
        // About twice a second of playback at any speed, and at once when scrubbing backwards.
        guard i < drivenIndex || i - drivenIndex >= max(20, Int(rate) / 2) else { return }
        drivenIndex = i
        drivenLine = MKPolyline(coordinates: coords, count: i + 1)
    }

    private func recenter() {
        guard let c = markerCoordinate else { return }
        cameraPosition = .camera(MapCamera(centerCoordinate: c, distance: 2200, heading: 0, pitch: 0))
    }

    private var headingText: String {
        let h = headings[safe: i] ?? 0
        let dirs = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return dirs[Int((h + 22.5) / 45) % 8]
    }

    private var clockString: String {
        guard let c = current else { return "--" }
        return c.t.formatted(.dateTime.hour().minute())
    }

    /// Shortest-path angular interpolation (handles the 360°→0° wraparound).
    static func interpolateAngle(_ a: Double, _ b: Double, _ t: Double) -> Double {
        var diff = (b - a).truncatingRemainder(dividingBy: 360)
        if diff > 180 { diff -= 360 }
        if diff < -180 { diff += 360 }
        return (a + diff * t + 360).truncatingRemainder(dividingBy: 360)
    }

    static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let lat1 = a.latitude * .pi / 180, lat2 = b.latitude * .pi / 180
        let dLon = (b.longitude - a.longitude) * .pi / 180
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let deg = atan2(y, x) * 180 / .pi
        return (deg + 360).truncatingRemainder(dividingBy: 360)
    }
}

private struct PlaybackChart: View, Equatable {
    let samples: [RoutePlaybackView.SpeedSample]
    let metric: RoutePlaybackView.GraphMetric
    let totalSeconds: Double

    var body: some View {
        Chart {
            ForEach(samples) { s in
                AreaMark(x: .value("t", s.t), y: .value(metric.label, metric.value(s)))
                    .foregroundStyle(.linearGradient(colors: [metric.color.opacity(0.45), metric.color.opacity(0.03)],
                                                     startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("t", s.t), y: .value(metric.label, metric.value(s)))
                    .foregroundStyle(metric.color)
                    .interpolationMethod(.monotone)
            }
        }
        // Edge to edge, so the "now" line drawn over it lines up.
        .chartXScale(domain: 0...max(totalSeconds, 1))
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
