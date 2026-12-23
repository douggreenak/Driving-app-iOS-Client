import Foundation
import CoreLocation

/// A single recorded GPS fix. Plain value type (not a SwiftData model) so it is cheap to
/// append at high frequency while driving and easy to serialize for crash-safe logging.
struct RecordedPoint: Codable, Equatable {
    var t: Date
    var lat: Double
    var lng: Double
    /// Instantaneous speed in mph (>= 0; 0 if the fix had no valid speed).
    var speed: Double
    /// Course over ground in degrees, or -1 if invalid.
    var course: Double
    /// Horizontal accuracy in meters.
    var accuracy: Double
    /// Altitude in feet above sea level.
    var altitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lng)
    }

    init(t: Date, coordinate: CLLocationCoordinate2D, speed: Double, course: Double, accuracy: Double, altitude: Double = 0) {
        self.t = t
        self.lat = coordinate.latitude
        self.lng = coordinate.longitude
        self.speed = speed
        self.course = course
        self.accuracy = accuracy
        self.altitude = altitude
    }

    enum CodingKeys: String, CodingKey { case t, lat, lng, speed, course, accuracy, altitude }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = try c.decode(Date.self, forKey: .t)
        lat = try c.decode(Double.self, forKey: .lat)
        lng = try c.decode(Double.self, forKey: .lng)
        speed = try c.decode(Double.self, forKey: .speed)
        course = try c.decode(Double.self, forKey: .course)
        accuracy = try c.decode(Double.self, forKey: .accuracy)
        // Tolerate crash logs written before altitude existed.
        altitude = try c.decodeIfPresent(Double.self, forKey: .altitude) ?? 0
    }
}

/// Picks which samples of a long series to chart.
enum Downsample {
    /// At most about `limit` indices in order, keeping the first, the last, and the lowest and highest
    /// value of every stretch, so short stops and top speeds stay visible.
    static func indices(count: Int, limit: Int, value: (Int) -> Double) -> [Int] {
        guard count > limit, limit >= 4 else { return Array(0..<max(count, 0)) }
        let buckets = (limit - 2) / 2
        var out = [0]
        for b in 0..<buckets {
            let lo = 1 + b * (count - 2) / buckets, hi = 1 + (b + 1) * (count - 2) / buckets
            guard lo < hi else { continue }
            var low = lo, high = lo
            for i in lo..<hi {
                if value(i) < value(low) { low = i }
                if value(i) > value(high) { high = i }
            }
            out.append(min(low, high))
            if low != high { out.append(max(low, high)) }
        }
        out.append(count - 1)
        return out
    }
}

/// The one rule for whether the hop between two fixes is real driving or a GPS glitch.
enum TrackMath {
    /// Judged by the speed the hop implies (up to ~60 m/s, 134 mph, plus slack for fix error), not by a
    /// flat 500 m: that dropped every real gap over 500 m — about 15 s without signal on a highway —
    /// from distance and fuel, while accepting a 400 m jump within one second.
    nonisolated static func isPlausible(meters: Double, seconds: TimeInterval) -> Bool {
        meters <= 60 * max(seconds, 1) + 50
    }

    /// Metres between two consecutive fixes, or nil for a glitch.
    nonisolated static func step(from a: RecordedPoint, to b: RecordedPoint) -> Double? {
        let m = CLLocation(latitude: a.lat, longitude: a.lng)
            .distance(from: CLLocation(latitude: b.lat, longitude: b.lng))
        return isPlausible(meters: m, seconds: b.t.timeIntervalSince(a.t)) ? m : nil
    }
}

extension CLLocationCoordinate2D {
    func distanceMeters(to other: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: latitude, longitude: longitude)
            .distance(from: CLLocation(latitude: other.latitude, longitude: other.longitude))
    }

    /// A coordinate is "usable" when it's a real fix, not the (0, 0) Null Island placeholder some
    /// call sites use for an unset stop (e.g. a `RouteStop` created before its address is picked)
    /// and not otherwise malformed. Routing to/through an unusable coordinate is how a "nonexistent"
    /// path gets drawn — MapKit will happily return a route to the middle of the Atlantic.
    var isUsableCoordinate: Bool {
        CLLocationCoordinate2DIsValid(self) && !(abs(latitude) < 0.001 && abs(longitude) < 0.001)
    }

    /// Same place, allowing for floating-point/geocoding jitter — used to tell whether a route
    /// response still describes the leg target we're currently driving toward, or was requested
    /// for one we've since left (arrived, changed, or advanced past).
    func isApproximately(_ other: CLLocationCoordinate2D, toleranceMeters: Double = 15) -> Bool {
        distanceMeters(to: other) <= toleranceMeters
    }
}

/// Resolves a coordinate to a saved-place label ("Home", "Work") when one is bookmarked nearby,
/// so the UI can show the friendly name instead of a raw street address.
enum PlaceNamer {
    /// "To Home", "To Costco", "To 3569 S Cushman St" — the automatic title for a trip, built from the
    /// destination: a saved place's label when the drive ends at one, else the street part of the
    /// address (never the whole "street, city, state, zip" string).
    static func autoTitle(end: CLLocationCoordinate2D, endAddress: String, in places: [SavedPlace]) -> String {
        let place = name(for: end, fallback: "", in: places)
        if !place.isEmpty { return "To \(place)" }
        let short = endAddress.split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return short.isEmpty ? "Drive" : "To \(short)"
    }

    /// The label of the nearest saved place within `maxMeters` of `coordinate`, else `fallback`
    /// (the reverse-geocoded address).
    static func name(for coordinate: CLLocationCoordinate2D, fallback: String,
                     in places: [SavedPlace], maxMeters: Double = 160) -> String {
        var best: (label: String, dist: Double)?
        for place in places {
            let d = place.coordinate.distanceMeters(to: coordinate)
            if d <= maxMeters, best == nil || d < best!.dist { best = (place.label, d) }
        }
        return best?.label ?? fallback
    }
}

/// Simple local-tangent-plane projection so we can do fast planar geometry (point-to-segment
/// projection for map matching) at city/region scale without expensive geodesic math.
nonisolated struct LocalPlane {
    let refLat: Double
    let refLng: Double
    private let mPerDegLat: Double
    private let mPerDegLng: Double

    init(reference: CLLocationCoordinate2D) {
        refLat = reference.latitude
        refLng = reference.longitude
        mPerDegLat = 111_320
        mPerDegLng = 111_320 * cos(reference.latitude * .pi / 180)
    }

    /// Project to meters east/north of the reference point.
    func xy(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
        ((c.longitude - refLng) * mPerDegLng, (c.latitude - refLat) * mPerDegLat)
    }

    func coordinate(x: Double, y: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: refLat + y / mPerDegLat,
                               longitude: refLng + x / mPerDegLng)
    }
}

enum Polyline {
    /// Encode coordinates as a Google-style encoded polyline (precision 5), suitable for the
    /// web backend's `routeEncoded` field.
    static func encode(_ coords: [CLLocationCoordinate2D]) -> String {
        var result = ""
        var prevLat = 0, prevLng = 0
        for c in coords {
            let lat = Int((c.latitude * 1e5).rounded())
            let lng = Int((c.longitude * 1e5).rounded())
            result += encode(lat - prevLat)
            result += encode(lng - prevLng)
            prevLat = lat
            prevLng = lng
        }
        return result
    }

    private static func encode(_ value: Int) -> String {
        var v = value < 0 ? ~(value << 1) : (value << 1)
        var out = ""
        while v >= 0x20 {
            out.append(Character(UnicodeScalar((0x20 | (v & 0x1f)) + 63)!))
            v >>= 5
        }
        out.append(Character(UnicodeScalar(v + 63)!))
        return out
    }
}

extension DriveTrip {
    /// The trip's own title, or "To <destination>" when it has none (older trips, or ones the cloud
    /// restored without a name). Display only — never written back over stored data.
    func displayTitle(places: [SavedPlace]) -> String {
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { return n }
        return PlaceNamer.autoTitle(end: endCoordinate, endAddress: endAddress, in: places)
    }
}
