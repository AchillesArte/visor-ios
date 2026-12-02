/// svc11004 messages before compression, version 26, little-endian: 1 and 11 JSON, 2 to 10 syncers led by clock and
/// Timestamp, 0 a piece. Ported from core/protocol/Constellation.kt.
public enum Constellation {
    public static let VERSION = 26
    public static let TYPE_PIECE = 0
    public static let TYPE_INIT = 1
    public static let TYPE_ROUTE_OPTIONS = 2
    public static let TYPE_ROUTE_RESULT = 3
    public static let TYPE_LOCATION = 4
    public static let TYPE_NAVIGATION_OPTIONS = 5
    public static let TYPE_ROUTE_PROGRESS = 6
    public static let TYPE_NOTIFICATION = 7
    public static let TYPE_ACTIVE_ROUTE = 8
    public static let TYPE_NAVIGATOR_STATE = 9
    public static let TYPE_OPTIONS = 11
    public static let SOURCE_PHONE = 9

    // NavigatorState.
    public static let STARTED = 0
    public static let ON_ROUTE = 1
    public static let OFF_ROUTE = 2
    public static let REROUTING = 4
    public static let ARRIVED = 5
    public static let STOPPED = 6

    // TravelMode.
    public static let DRIVING = 0
    public static let WALKING = 1
    public static let BICYCLING = 2

    private static let NOTIFICATION_MANEUVER = 1
    private static let PRIORITY_HIGH = 1
    private static let ERROR_NO_ROUTE = 1

    private static let OPTIONS = [
        "receiveLocation", "receiveRouteOptions", "receiveRouteResult", "receiveNavigationOptions", "receiveNavigatorState",
        "receiveActiveRoute", "receiveRouteProgress", "receiveNotification", "receiveDebugOptions",
    ]
    private static let WANTED: Set<String> = ["receiveRouteOptions", "receiveNavigationOptions"]

    public struct Stamp: Equatable, Hashable {
        public let value: Int64
        public let sub: Int64
        public init(_ value: Int64, _ sub: Int64) { self.value = value; self.sub = sub }
    }

    public struct Geo: Equatable {
        public let lat: Double
        public let lng: Double
        public init(lat: Double, lng: Double) { self.lat = lat; self.lng = lng }
    }

    /// A fix: degrees, metres, ns since the epoch, and the optionals Android may give.
    public struct Fix: Equatable {
        public var latitude: Double
        public var longitude: Double
        public var altitude: Double?
        public var timeNs: Int64
        public var course: Double? = nil
        public var speed: Double? = nil
        public var horizontalAccuracy: Double? = nil
        public var verticalAccuracy: Double? = nil
        public var courseAccuracy: Double? = nil
        public var speedAccuracy: Double? = nil
    }

    /// Type 2. `options` is the RouteOptions record as the Display wrote it, nil when it clears its route.
    public struct RouteRequest: Equatable {
        public let stamp: Stamp
        public let options: [UInt8]?
        public let waypoints: [Geo]
        public let travelMode: Int
    }

    /// Type 5: a start, on the route the Display picked if it names one, or a stop.
    public struct NavigationRequest: Equatable {
        public let stamp: Stamp
        public let start: Bool
        public let routeId: String?
    }

    public struct Maneuver: Equatable {
        public var type: Int
        public var spoken: String
        public var full: String
        public var short: String
        public var action: String
        public var street: String?
        public var startIndex: Int
        public var endIndex: Int
        public var metres: Double
        public var seconds: Double
        public var travelMode: Int
    }

    /// One route of one section. `geometry` is a Google polyline at precision 6.
    public struct Route: Equatable {
        public var id: String
        public var options: [UInt8]
        public var maneuvers: [Maneuver]
        public var origin: Geo
        public var destination: Geo
        public var metres: Double
        public var seconds: Double
        public var geometry: String
        public var createdMs: Int64
    }

    public struct Metrics: Equatable {
        public var fraction: Double
        public var travelled: Double
        public var remaining: Double
        public var secondsLeft: Double
    }

    public struct Progress: Equatable {
        public var routeId: String
        public var route: Metrics
        public var maneuverIndex: Int
        public var maneuver: Metrics
        public var snapped: Fix
        public var snappedIndex: Int
    }

    /// The init: the versions, and the options that ask for the Display's route requests and trips.
    public static func initMessage() -> [UInt8] {
        let opts = OPTIONS.map { "\"\($0)\":\(WANTED.contains($0))" }.joined(separator: ",")
        return Array("{\"min_version\":1,\"current_version\":\(VERSION),\"channel_options\":{\(opts)}}".utf8)
    }

    /// A CLocation: the fix, then no error.
    public static func location(clockMs: Int64, stamp: Stamp, fix: Fix) -> [UInt8] {
        var o = head(clockMs, stamp); o.u8(1); o.fix(fix); o.u8(0); return o.b
    }

    /// A CRouteResult for the request of `request`: done, with `route`, or with `error`.
    public static func routeResult(clockMs: Int64, stamp: Stamp, request: Stamp, route: Route?, error: String?) -> [UInt8] {
        var o = head(clockMs, stamp); o.stamp(request); o.u8(0)
        if let route { o.u8(1); o.count(1); o.route(route) } else { o.u8(0) }
        if let error { o.u8(1); o.u32(ERROR_NO_ROUTE); o.str(error) } else { o.u8(0) }
        return o.b
    }

    /// A CActiveRoute for the trip of `trip`; no route once it ends.
    public static func activeRoute(clockMs: Int64, stamp: Stamp, trip: Stamp, route: Route?) -> [UInt8] {
        var o = head(clockMs, stamp); o.stamp(trip)
        if let route { o.route(route) } else { o.u8(0) }
        return o.b
    }

    /// A CNavigatorState, with no trace id.
    public static func navigatorState(clockMs: Int64, stamp: Stamp, trip: Stamp, state: Int) -> [UInt8] {
        var o = head(clockMs, stamp); o.stamp(trip); o.u8(0); o.u32(state); return o.b
    }

    public static func routeProgress(clockMs: Int64, stamp: Stamp, trip: Stamp, p: Progress) -> [UInt8] {
        var o = head(clockMs, stamp); o.stamp(trip); o.u8(1); o.str(p.routeId)
        o.metrics(p.route); o.u32(0); o.metrics(p.route)
        o.u32(p.maneuverIndex); o.metrics(p.maneuver)
        o.fix(p.snapped); o.u32(p.snappedIndex); o.u8(0)
        return o.b
    }

    /// A CNotification of type MANEUVER.
    public static func maneuverNotice(clockMs: Int64, stamp: Stamp, trip: Stamp, m: Maneuver, id: String) -> [UInt8] {
        var o = head(clockMs, stamp); o.stamp(trip); o.u32(NOTIFICATION_MANEUVER); o.u8(1); o.maneuver(m); o.u8(0); o.str(id)
        return o.b
    }

    /// The Timestamp of any syncer message, readable when the rest is not.
    public static func stampOf(_ body: [UInt8]) throws -> Stamp {
        var i = In(body); try i.skip(8); return try i.stamp()
    }

    public static func routeRequest(_ body: [UInt8]) throws -> RouteRequest {
        var i = In(body)
        try i.skip(8)
        let stamp = try i.stamp()
        if try i.flag() { try i.place() }
        if !(try i.flag()) { return RouteRequest(stamp: stamp, options: nil, waypoints: [], travelMode: WALKING) }
        let start = i.at
        let n = try i.count()
        var waypoints: [Geo] = []
        for _ in 0..<n { waypoints.append(try i.waypoint()) }
        _ = try i.u32()
        let mode = try i.u32()
        for _ in 0..<6 { try i.ostr() }
        // roadNames, reassurance and its distance, requestTimestamp, maxDistance, its short circuit, includeManeuvers,
        // maxRoutes, productSurface, routeTime, a string list, transitVehicles.
        _ = try i.u32()
        _ = try i.u8()
        try i.of64()
        try i.skip(16)
        try i.skip(2)
        _ = try i.u32()
        _ = try i.u32()
        if try i.flag() {
            _ = try i.u32()
            if try i.flag() { try i.skip(8) }
        }
        let strings = try i.count()
        for _ in 0..<strings { _ = try i.str() }
        try i.skip(4 * (try i.count()))
        return RouteRequest(stamp: stamp, options: Array(body[start..<i.at]), waypoints: waypoints, travelMode: mode)
    }

    public static func navigationRequest(_ body: [UInt8]) throws -> NavigationRequest {
        var i = In(body)
        try i.skip(8)
        let stamp = try i.stamp()
        if !(try i.flag()) { return NavigationRequest(stamp: stamp, start: false, routeId: nil) }
        // NavigationOptions: seven doubles, the snapping buffer, a request id.
        if try i.flag() {
            try i.skip(7 * 8 + 4)
            try i.ostr()
        }
        return NavigationRequest(stamp: stamp, start: true, routeId: try i.flag() ? try i.str() : nil)
    }

    private static func head(_ clockMs: Int64, _ stamp: Stamp) -> Out {
        var o = Out(); o.u64(clockMs); o.stamp(stamp); return o
    }

    /// The writer. Kotlin `ByteArrayOutputStream.write(int)` keeps the low byte, as `u8` does.
    struct Out {
        var b: [UInt8] = []
        mutating func u8(_ v: Int) { b.append(UInt8(truncatingIfNeeded: v)) }
        mutating func u32(_ v: Int) { let x = UInt32(truncatingIfNeeded: v); for i in 0..<4 { b.append(UInt8(truncatingIfNeeded: x >> (8 * UInt32(i)))) } }
        mutating func u64(_ v: Int64) { let x = UInt64(bitPattern: v); for i in 0..<8 { b.append(UInt8(truncatingIfNeeded: x >> (8 * UInt64(i)))) } }
        mutating func f64(_ v: Double) { u64(Int64(bitPattern: v.bitPattern)) }
        mutating func of64(_ v: Double?) { if let v { u8(1); f64(v) } else { u8(0) } }
        mutating func ou32(_ v: Int?) { if let v { u8(1); u32(v) } else { u8(0) } }
        mutating func raw(_ bytes: [UInt8]) { b += bytes }
        mutating func stamp(_ s: Stamp) { u64(s.value); u64(s.sub) }
        /// Kotlin's loop on an Int: a negative count writes its low byte once.
        mutating func count(_ n: Int) {
            var v = Int32(truncatingIfNeeded: n)
            while v >= 0x80 { b.append(UInt8(v & 0x7f | 0x80)); v = Int32(bitPattern: UInt32(bitPattern: v) >> 7) }
            b.append(UInt8(truncatingIfNeeded: v))
        }
        mutating func str(_ s: String) { let bytes = Array(s.utf8); count(bytes.count); raw(bytes) }
        mutating func ostr(_ s: String?) { if let s { u8(1); str(s) } else { u8(0) } }

        mutating func fix(_ f: Fix) {
            f64(f.latitude); f64(f.longitude); of64(f.altitude); u64(f.timeNs); u32(SOURCE_PHONE)
            for v in [f.course, nil, f.speed, f.horizontalAccuracy, f.verticalAccuracy, f.courseAccuracy, nil, f.speedAccuracy, nil] { of64(v) }
        }
        mutating func metrics(_ m: Metrics) { f64(m.fraction); f64(m.travelled); f64(m.remaining); f64(m.secondsLeft) }
        mutating func waypoint(_ g: Geo) {
            f64(g.lat); f64(g.lng); of64(nil); of64(nil); of64(nil); u32(0); ostr(nil); ostr(nil); ostr(nil)
        }
        mutating func maneuver(_ m: Maneuver) {
            u32(m.type); str(m.spoken); str(m.full); str(m.short); str(m.action); ostr(m.street); ostr(m.street)
            u32(m.startIndex); u32(m.endIndex); ou32(nil); f64(m.metres); f64(m.seconds); ou32(m.travelMode); u32(PRIORITY_HIGH)
            ostr(nil); u8(0); u8(0)
        }
        // With its presence byte. No roads, intersections, reassurances, times or alerts; coverage UNKNOWN.
        mutating func route(_ r: Route) {
            u8(1); str(r.id); raw(r.options)
            count(1); count(r.maneuvers.count)
            for m in r.maneuvers { maneuver(m) }
            waypoint(r.origin); waypoint(r.destination); f64(r.metres); f64(r.seconds); ostr(nil)
            f64(r.metres); f64(r.seconds); str(r.geometry)
            count(0); count(0); count(0)
            u64(r.createdMs); u32(0); str("")
            u8(0); u8(0); count(0)
        }
    }

    /// A reader that throws on a short body.
    struct In {
        let b: [UInt8]
        var at = 0
        init(_ b: [UInt8]) { self.b = b }

        static let short = ProtocolError.format("short constellation message")
        static let badCount = ProtocolError.format("bad constellation count")

        mutating func u8() throws -> Int {
            guard at < b.count else { throw In.short }
            defer { at += 1 }
            return Int(b[at])
        }
        mutating func flag() throws -> Bool { (try u8() & 1) != 0 }
        /// Kotlin Int: the four bytes as a signed 32-bit value.
        mutating func u32() throws -> Int {
            var v: UInt32 = 0
            for i in 0..<4 { v |= UInt32(try u8()) << (8 * UInt32(i)) }
            return Int(Int32(bitPattern: v))
        }
        mutating func u64() throws -> Int64 {
            var v: UInt64 = 0
            for i in 0..<8 { v |= UInt64(try u8()) << (8 * UInt64(i)) }
            return Int64(bitPattern: v)
        }
        mutating func f64() throws -> Double { Double(bitPattern: UInt64(bitPattern: try u64())) }
        mutating func stamp() throws -> Stamp { let v = try u64(); return Stamp(v, try u64()) }
        mutating func skip(_ n: Int) throws {
            guard n >= 0, at + n <= b.count else { throw In.short }
            at += n
        }
        mutating func count() throws -> Int {
            var v: Int64 = 0
            var shift: Int64 = 0
            while true {
                let x = try u8()
                v |= Int64(x & 0x7f) << shift
                if x < 0x80 { break }
                shift += 7
                if shift > 35 { throw In.badCount }
            }
            // Every item takes a byte at least.
            if v > Int64(b.count - at) { throw In.badCount }
            return Int(v)
        }
        mutating func str() throws -> String {
            let n = try count()
            defer { at += n }
            return kotlinDecodeToString(Array(b[at..<at + n]))
        }
        mutating func ostr() throws { if try flag() { _ = try str() } }
        mutating func of64() throws { if try flag() { try skip(8) } }
        mutating func ou32() throws { if try flag() { try skip(4) } }
        mutating func geo() throws -> Geo { let g = Geo(lat: try f64(), lng: try f64()); try of64(); return g }
        // Geo, level, course, type, place id, name, address.
        mutating func waypoint() throws -> Geo {
            let g = try geo(); try of64(); try of64(); _ = try u32(); for _ in 0..<3 { try ostr() }; return g
        }
        // PlacesResultItem, after its presence byte: read past, nothing kept.
        mutating func place() throws {
            _ = try str(); _ = try str(); try ostr(); _ = try geo()
            for _ in 0..<(try count()) { for _ in 0..<3 { _ = try str() } }
            if try flag() { _ = try geo() }
            for _ in 0..<(try count()) { _ = try u32(); _ = try str(); try ou32(); try ou32() }
            try ou32()
            if try flag() { try of64(); try ou32(); try of64(); try ou32() }
            for _ in 0..<(try count()) {
                _ = try u32(); _ = try str()
                if try flag() { _ = try u32(); _ = try str() }
            }
            try ou32(); try ostr(); try ostr()
            if try flag() { _ = try str(); _ = try str() }
            if try flag() { for _ in 0..<6 { try ostr() } }
        }
    }
}
