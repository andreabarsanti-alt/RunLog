import Foundation

/// Importer for the Apple Health export: the zip the Health app makes (export.zip, or "dati esportati.zip" on an
/// Italian iPhone), or that zip unzipped. Reads runs and swims with everything the Workout app recorded:
/// GPS route (workout-routes/*.gpx), pauses, the segment markers you set, the km/mile split events,
/// every pool length (time, stroke, SWOLF), and heart rate.
///
/// The main XML is several GB, one element per line: it is streamed line by line (from `unzip -p` for a zip),
/// and only heart-rate records and run/swim workouts are looked at.
enum AppleHealth {
    struct Result {
        var acts: [Activity]
        var skipped: [String: Int]       // other workout types, by name
        var duplicates: Int              // the same session twice in the export (e.g. Runtastic wrote it to Health too)
    }

    static func isExport(_ url: URL) -> Bool { (try? Source(url)) != nil }

    // MARK: source (zip or folder)

    final class Source {
        let zip: URL?
        let folder: URL?             // the apple_health_export folder
        let main: String             // zip entry, or file name inside folder
        private var routesDir: URL?

        init(_ url: URL) throws {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { throw AppError("\(url.path) does not exist.") }
            if isDir.boolValue {
                let inner = url.appendingPathComponent("apple_health_export")
                let f = FileManager.default.fileExists(atPath: inner.path) ? inner : url
                let names = (try? FileManager.default.contentsOfDirectory(atPath: f.path)) ?? []
                guard let m = Self.pickMain(names.map { ($0, Self.size(f.appendingPathComponent($0))) }) else {
                    throw AppError("\(url.lastPathComponent) is not an Apple Health export (no export.xml).")
                }
                zip = nil; folder = f; main = m
            } else {
                guard url.pathExtension.lowercased() == "zip" else { throw AppError("\(url.lastPathComponent) is not a zip file.") }
                let list = try runCommand("/usr/bin/zipinfo", ["-l", url.path])
                guard list.status == 0 else { throw AppError("Cannot read \(url.lastPathComponent): \(list.output.prefix(200))") }
                // zipinfo -l: "-rw-r--r--  2.1 unx 3820669019 tx 123456 defN 26-Dec-06 19:25 apple_health_export/x.xml"
                var entries: [(String, Int)] = []
                for line in list.output.split(separator: "\n") {
                    let f = line.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: true)
                    guard f.count == 10, let size = Int(f[3]) else { continue }
                    entries.append((String(f[9]), size))
                }
                let top = entries.filter { $0.0.split(separator: "/").count == 2 && $0.0.hasPrefix("apple_health_export/") }
                    .map { (String($0.0.split(separator: "/")[1]), $0.1) }
                guard let m = Self.pickMain(top) else { throw AppError("\(url.lastPathComponent) is not an Apple Health export (no export.xml inside).") }
                zip = url; folder = nil; main = "apple_health_export/" + m
            }
        }

        deinit { if let r = routesDir { try? FileManager.default.removeItem(at: r.deletingLastPathComponent()) } }

        /// The main file is export.xml, localised on some iPhones ("dati esportati.xml"); never export_cda.xml.
        static func pickMain(_ files: [(String, Int)]) -> String? {
            let xml = files.filter { $0.0.lowercased().hasSuffix(".xml") && !$0.0.lowercased().hasSuffix("_cda.xml") }
            return xml.first { $0.0 == "export.xml" }?.0 ?? xml.max { $0.1 < $1.1 }?.0
        }
        static func size(_ u: URL) -> Int { ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.intValue ?? 0 }

        var name: String { (zip ?? folder!).lastPathComponent }

        /// Every line of the main XML.
        func forEachLine(_ body: (UnsafeBufferPointer<UInt8>) -> Void) throws {
            if let zip {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
                p.arguments = ["-p", zip.path, main]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                try p.run()
                try AppleHealth.lines(pipe.fileHandleForReading, body)
                p.waitUntilExit()
                guard p.terminationStatus == 0 else { throw AppError("unzip failed reading \(main) (status \(p.terminationStatus)).") }
            } else {
                let fh = try FileHandle(forReadingFrom: folder!.appendingPathComponent(main))
                defer { try? fh.close() }
                try AppleHealth.lines(fh, body)
            }
        }

        /// A route file's text; `ref` as in the XML ("/workout-routes/route_….gpx").
        func route(_ ref: String) -> Data? {
            if let folder { return try? Data(contentsOf: folder.appendingPathComponent(String(ref.drop { $0 == "/" }))) }
            if routesDir == nil {
                // One unzip of all routes into a temporary folder (removed when the import ends).
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("runlog-health-\(UUID().uuidString)")
                try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                _ = try? runCommand("/usr/bin/unzip", ["-q", "-o", zip!.path, "apple_health_export/workout-routes/*", "-d", tmp.path])
                routesDir = tmp.appendingPathComponent("apple_health_export")
            }
            return try? Data(contentsOf: routesDir!.appendingPathComponent(String(ref.drop { $0 == "/" })))
        }
    }

    /// Calls `body` with each line (without the newline), reading 4 MB at a time.
    static func lines(_ fh: FileHandle, _ body: (UnsafeBufferPointer<UInt8>) -> Void) throws {
        var carry: [UInt8] = []
        while let chunk = try fh.read(upToCount: 1 << 22), !chunk.isEmpty {
            chunk.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let p = raw.bindMemory(to: UInt8.self)
                guard let base = p.baseAddress else { return }
                var start = 0
                while start < p.count {
                    guard let nl = memchr(base + start, 10, p.count - start) else {
                        carry.append(contentsOf: p[start...]); break
                    }
                    let end = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(nl))
                    if carry.isEmpty {
                        body(UnsafeBufferPointer(rebasing: p[start..<end]))
                    } else {
                        carry.append(contentsOf: p[start..<end])
                        carry.withUnsafeBufferPointer(body)
                        carry.removeAll(keepingCapacity: true)
                    }
                    start = end + 1
                }
            }
        }
        if !carry.isEmpty { carry.withUnsafeBufferPointer(body) }
    }

    // MARK: byte helpers

    static func find(_ line: UnsafeBufferPointer<UInt8>, _ needle: StaticString, from: Int = 0) -> Int? {
        guard let base = line.baseAddress, line.count > from else { return nil }
        let n = needle.utf8CodeUnitCount
        guard let r = memmem(base + from, line.count - from, needle.utf8Start, n) else { return nil }
        return UnsafeRawPointer(base).distance(to: UnsafeRawPointer(r))
    }

    static func hasPrefix(_ line: UnsafeBufferPointer<UInt8>, at i: Int, _ s: StaticString) -> Bool {
        let n = s.utf8CodeUnitCount
        guard i + n <= line.count, let base = line.baseAddress else { return false }
        return memcmp(base + i, s.utf8Start, n) == 0
    }

    /// Days from 1970-01-01 to a civil date (proleptic Gregorian).
    static func days(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    /// "2026-11-27 08:19:50 +0100" (Health) or "2026-11-27T07:19:51Z" / "…:51.5Z" (GPX) → epoch seconds.
    static func epoch(_ p: UnsafeBufferPointer<UInt8>, at i: Int) -> Double? {
        func int(_ a: Int, _ n: Int) -> Int? {
            var v = 0
            for k in a..<(a + n) {
                guard k < p.count else { return nil }
                let c = Int(p[k]) - 48
                guard c >= 0 && c <= 9 else { return nil }
                v = v * 10 + c
            }
            return v
        }
        guard let y = int(i, 4), let mo = int(i + 5, 2), let d = int(i + 8, 2),
              let h = int(i + 11, 2), let mi = int(i + 14, 2), let s = int(i + 17, 2) else { return nil }
        var t = Double(days(y, mo, d) * 86400 + h * 3600 + mi * 60 + s)
        var k = i + 19
        if k < p.count && p[k] == UInt8(ascii: ".") {
            var f = 0.1; k += 1
            while k < p.count, p[k] >= 48, p[k] <= 57 { t += Double(p[k] - 48) * f; f /= 10; k += 1 }
        }
        if k + 5 < p.count + 1, k < p.count, p[k] == UInt8(ascii: " ") {
            let sign: Double = p[k + 1] == UInt8(ascii: "-") ? -1 : 1
            if let oh = int(k + 2, 2), let om = int(k + 4, 2) { t -= sign * Double(oh * 3600 + om * 60) }
        }
        return t
    }

    static func epoch(_ s: String) -> Double? {
        var u = Array(s.utf8)
        return u.withUnsafeMutableBufferPointer { epoch(UnsafeBufferPointer($0), at: 0) }
    }

    /// The number right after `needle` (e.g. `value="`).
    static func number(_ p: UnsafeBufferPointer<UInt8>, after needle: StaticString) -> Double? {
        guard let i = find(p, needle) else { return nil }
        let start = i + needle.utf8CodeUnitCount
        var buf = [CChar](repeating: 0, count: 32), n = 0
        while start + n < p.count, n < 31, p[start + n] != UInt8(ascii: "\"") { buf[n] = CChar(bitPattern: p[start + n]); n += 1 }
        guard n > 0 else { return nil }
        return strtod(buf, nil)
    }

    /// An attribute value of an XML line, entities decoded.
    static func attr(_ line: String, _ key: String) -> String? {
        guard let r = line.range(of: " \(key)=\"") else { return nil }
        guard let e = line[r.upperBound...].firstIndex(of: "\"") else { return nil }
        let v = line[r.upperBound..<e]
        guard v.contains("&") else { return String(v) }
        return v.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: workouts

    struct Event { var type: String; var t: Double; var dur: Double; var meta: [String: String] = [:] }
    struct Workout {
        var type = "", source = "", start = 0.0, end = 0.0, duration = 0.0
        var meta: [String: String] = [:]
        var events: [Event] = []
        var stats: [String: [String: String]] = [:]   // type -> attributes (sum, average, maximum, unit)
        var routes: [String] = []
        var totalDistance: (Double, String)?          // old exports: attributes on <Workout>
    }

    /// Value with a unit ("985 cm", "25 m", "47 degF") → number in metres for lengths.
    static func metres(_ v: Double, _ unit: String) -> Double? {
        switch unit {
        case "m": return v
        case "km": return v * 1000
        case "cm": return v / 100
        case "mi": return v * 1609.344
        case "yd": return v * 0.9144
        case "ft": return v * 0.3048
        default: return nil
        }
    }
    static func metres(_ s: String?) -> Double? {
        guard let s else { return nil }
        let p = s.split(separator: " ")
        guard p.count == 2, let v = Double(p[0]) else { return nil }
        return metres(v, String(p[1]))
    }

    static func parseWorkout(_ lines: [String]) -> Workout {
        var w = Workout()
        let head = lines[0]
        w.type = (attr(head, "workoutActivityType") ?? "").replacingOccurrences(of: "HKWorkoutActivityType", with: "")
        w.source = attr(head, "sourceName") ?? ""
        w.start = attr(head, "startDate").flatMap(epoch) ?? 0
        w.end = attr(head, "endDate").flatMap(epoch) ?? w.start
        let du = Double(attr(head, "duration") ?? "") ?? 0
        w.duration = (attr(head, "durationUnit") ?? "min") == "min" ? du * 60 : du
        if let td = attr(head, "totalDistance").flatMap(Double.init) { w.totalDistance = (td, attr(head, "totalDistanceUnit") ?? "km") }
        var event: Int?, inRoute = false, skip = 0
        for raw in lines.dropFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let closes = line.hasSuffix("/>")
            if line.hasPrefix("<WorkoutActivity") || line.hasPrefix("<WorkoutZoneGroup") { if !closes { skip += 1 }; continue }
            if line.hasPrefix("</WorkoutActivity") || line.hasPrefix("</WorkoutZoneGroup") { skip = max(0, skip - 1); continue }
            if skip > 0 { continue }
            if line.hasPrefix("<WorkoutEvent") {
                let t = attr(line, "date").flatMap(epoch) ?? 0
                var d = Double(attr(line, "duration") ?? "") ?? 0
                if (attr(line, "durationUnit") ?? "min") == "min" { d *= 60 }
                w.events.append(Event(type: (attr(line, "type") ?? "").replacingOccurrences(of: "HKWorkoutEventType", with: ""), t: t, dur: d))
                event = closes ? nil : w.events.count - 1
            } else if line.hasPrefix("</WorkoutEvent") {
                event = nil
            } else if line.hasPrefix("<MetadataEntry") {
                guard let k = attr(line, "key"), let v = attr(line, "value") else { continue }
                if let e = event { w.events[e].meta[k] = v } else if !inRoute { w.meta[k] = v }
            } else if line.hasPrefix("<WorkoutStatistics") {
                var s: [String: String] = [:]
                for k in ["sum", "average", "maximum", "unit"] { s[k] = attr(line, k) }
                w.stats[(attr(line, "type") ?? "").replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")] = s
            } else if line.hasPrefix("<WorkoutRoute") {
                inRoute = !closes
            } else if line.hasPrefix("</WorkoutRoute") {
                inRoute = false
            } else if line.hasPrefix("<FileReference"), let p = attr(line, "path") {
                w.routes.append(p)
            }
        }
        return w
    }

    // MARK: load

    static func load(_ url: URL, progress: ((String) -> Void)? = nil) throws -> Result {
        let src = try Source(url)
        var hrT: [Double] = [], hrV: [Double] = []
        var workouts: [Workout] = [], skipped: [String: Int] = [:]
        var collecting: [String]? = nil
        var lineCount = 0
        try src.forEachLine { line in
            lineCount += 1
            if lineCount % 2_000_000 == 0 { progress?("Reading \(lineCount / 1_000_000) M lines") }
            var i = 0
            while i < line.count, line[i] == 32 || line[i] == 9 { i += 1 }
            guard i < line.count, line[i] == UInt8(ascii: "<") else { return }
            if collecting != nil {
                collecting!.append(String(decoding: line, as: UTF8.self))
                if hasPrefix(line, at: i, "</Workout>") {
                    let w = parseWorkout(collecting!)
                    workouts.append(w)
                    collecting = nil
                }
                return
            }
            if hasPrefix(line, at: i, "<Record type=\"HKQuantityTypeIdentifierHeartRate\"") {
                if let s = find(line, "startDate=\""), let t = epoch(line, at: s + 11), let v = number(line, after: "value=\"") {
                    hrT.append(t); hrV.append(v)
                }
            } else if hasPrefix(line, at: i, "<Workout ") {
                guard let s = find(line, "workoutActivityType=\"HKWorkoutActivityType") else { return }
                let from = s + 42
                if hasPrefix(line, at: from, "Running\"") || hasPrefix(line, at: from, "Swimming\"") {
                    let text = String(decoding: line, as: UTF8.self)
                    if text.hasSuffix("/>") { workouts.append(parseWorkout([text])) } else { collecting = [text] }
                } else {
                    var e = from
                    while e < line.count, line[e] != UInt8(ascii: "\"") { e += 1 }
                    skipped[String(decoding: UnsafeBufferPointer(rebasing: line[from..<e]), as: UTF8.self), default: 0] += 1
                }
            }
        }
        progress?("Read \(workouts.count) runs and swims, \(hrT.count) heart-rate samples")

        // heart rate sorted by time, for a binary search per workout
        let order = hrT.indices.sorted { hrT[$0] < hrT[$1] }
        hrT = order.map { hrT[$0] }; hrV = order.map { hrV[$0] }
        func lowerBound(_ t: Double) -> Int {
            var lo = 0, hi = hrT.count
            while lo < hi { let m = (lo + hi) / 2; if hrT[m] < t { lo = m + 1 } else { hi = m } }
            return lo
        }

        // duplicates inside the export: same sport, starts within 3 minutes. Keep the richer one.
        func richness(_ w: Workout) -> Int {
            (w.routes.isEmpty ? 0 : 8) + (w.events.contains { $0.type == "Lap" } ? 4 : 0) + (w.source.contains("Watch") ? 2 : 0) + (w.events.isEmpty ? 0 : 1)
        }
        workouts.sort { $0.start < $1.start }
        var kept: [Workout] = [], duplicates = 0
        for w in workouts {
            if let j = kept.lastIndex(where: { $0.type == w.type && abs($0.start - w.start) < 180 }) {
                duplicates += 1
                if richness(w) > richness(kept[j]) { kept[j] = w }
            } else { kept.append(w) }
        }

        var acts: [Activity] = []
        for (n, w) in kept.enumerated() {
            if n % 100 == 0 { progress?("Building sessions \(n)/\(kept.count)") }
            var a = activity(w, src)
            let lo = lowerBound(w.start - 5), hi = lowerBound(w.end + 5)
            if hi > lo {
                a.hrT = (lo..<hi).map { ((hrT[$0] - a.t0) * 10).rounded() / 10 }
                a.hrV = (lo..<hi).map { hrV[$0] }
                if a.hr == nil {
                    let avg: Double = a.hrV.reduce(0, +) / Double(a.hrV.count)
                    a.hr = [Int(avg.rounded()), Int(a.hrV.max() ?? 0)]
                }
            }
            acts.append(a)
        }
        return Result(acts: acts, skipped: skipped, duplicates: duplicates)
    }

    private static var formatters: [String: DateFormatter] = [:]
    private static let formattersLock = NSLock()
    /// Local "yyyy-MM-ddTHH:mm:ss" in a time zone (default: this Mac's). Safe from several threads.
    static func localTime(_ t: Double, _ tz: String?) -> String {
        let zone = tz.flatMap(TimeZone.init(identifier:)) ?? TimeZone.current
        formattersLock.lock(); defer { formattersLock.unlock() }
        let f = formatters[zone.identifier] ?? {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            formatters[zone.identifier] = f
            return f
        }()
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    static let idFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }()

    /// Pause intervals [from, to] in epoch seconds: Pause→Resume and auto-pause (MotionPaused→MotionResumed), merged.
    static func pauses(_ w: Workout) -> [[Double]] {
        var raw: [[Double]] = []
        for (p, r) in [("Pause", "Resume"), ("MotionPaused", "MotionResumed")] {
            var open: Double?
            for e in w.events.sorted(by: { $0.t < $1.t }) {
                if e.type == p, open == nil { open = e.t }
                if e.type == r, let o = open { raw.append([o, e.t]); open = nil }
            }
            if let o = open, w.end > o { raw.append([o, w.end]) }
        }
        raw.sort { $0[0] < $1[0] }
        var out: [[Double]] = []
        for x in raw where x[1] > x[0] {
            if let l = out.last, x[0] <= l[1] { out[out.count - 1][1] = max(l[1], x[1]) } else { out.append(x) }
        }
        return out
    }

    static func activity(_ w: Workout, _ src: Source) -> Activity {
        var a = Activity()
        a.id = idFormat.string(from: Date(timeIntervalSince1970: w.start))
        a.src = "health"
        a.start = localTime(w.start, w.meta["HKTimeZone"])
        a.dur = w.duration > 0 ? w.duration.rounded() : (w.end - w.start).rounded()
        a.elev = metres(w.meta["HKElevationAscended"]).map { ($0 * 10).rounded() / 10 }
        if let h = w.stats["HeartRate"], let avg = h["average"].flatMap(Double.init), let mx = h["maximum"].flatMap(Double.init), avg > 0 {
            a.hr = [Int(avg.rounded()), Int(mx.rounded())]
        }
        let indoor = w.meta["HKIndoorWorkout"] == "1"
        if w.type == "Swimming" {
            a.sport = "swim"
            a.env = w.meta["HKSwimmingLocationType"] == "2" ? "open_water" : "pool"
            if let d = w.stats["DistanceSwimming"], let s = d["sum"].flatMap(Double.init) { a.dist = metres(s, d["unit"] ?? "m") ?? s }
            a.pool = metres(w.meta["HKLapLength"])
        } else {
            a.sport = "run"
            a.env = indoor ? "indoor" : "outdoor"
            if let d = w.stats["DistanceWalkingRunning"], let s = d["sum"].flatMap(Double.init) { a.dist = metres(s, d["unit"] ?? "km") ?? s }
        }
        if a.dist == 0, let (v, u) = w.totalDistance { a.dist = metres(v, u) ?? 0 }
        a.manual = w.meta["HKWasUserEntered"] == "1"

        let pz = pauses(w)
        // route: GPX points, minus those recorded while paused
        var pts: [(t: Double, lat: Double, lon: Double, ele: Double?)] = []
        for ref in w.routes { if let data = src.route(ref) { pts += gpx(data) } }
        // Routes Strava wrote to Health carry one time for every point: keep the shape, in file order.
        if pts.count > 1 && Set(pts.map(\.t)).count * 2 < pts.count {
            a.untimed = true
            a.t0 = w.start
            var d = 0.0
            for (i, p) in pts.enumerated() {
                if i > 0 { d += Analysis.haversine(pts[i - 1].lat, pts[i - 1].lon, p.lat, p.lon) }
                let t = (a.dur * Double(i) / Double(pts.count - 1) * 10).rounded() / 10
                a.wall.append(t); a.moving.append(t); a.d.append(d)
                a.lat.append(p.lat); a.lon.append(p.lon); a.ele.append(p.ele == 0 ? nil : p.ele)
            }
            if a.dist == 0 { a.dist = d }
            pts = []
        }
        pts.sort { $0.t < $1.t }
        // one point per instant (the Watch sometimes logs two in the same second), none while paused
        pts = pts.enumerated().filter { i, p in i == 0 || p.t > pts[i - 1].t }.map(\.element)
        pts = pts.filter { p in !pz.contains { p.t > $0[0] && p.t < $0[1] } }
        if !a.untimed { a.t0 = ((pts.first?.t ?? w.start) * 1000).rounded() / 1000 }
        if pts.count > 1 {
            var d = 0.0, k = 0, paused = 0.0
            var raw: [Double] = []
            for (i, p) in pts.enumerated() {
                if i > 0 {
                    let crossed = pz.contains { $0[0] >= pts[i - 1].t && $0[1] <= p.t }
                    if !crossed { d += Analysis.haversine(pts[i - 1].lat, pts[i - 1].lon, p.lat, p.lon) }
                }
                while k < pz.count && pz[k][1] <= p.t { paused += pz[k][1] - max(pz[k][0], pts[0].t); k += 1 }
                a.wall.append(p.t - a.t0); a.moving.append(max(0, p.t - pts[0].t - paused)); raw.append(d)
                a.lat.append(p.lat); a.lon.append(p.lon); a.ele.append(p.ele)
            }
            // distances scaled to the Watch's total, so splits and totals match what the Watch showed
            let f = a.dist > 0 && d > 0 && abs(a.dist / d - 1) < 0.1 && a.sport == "run" ? a.dist / d : 1
            a.d = raw.map { $0 * f }
            if a.dist == 0 { a.dist = d }
        }
        let rel = { (t: Double) in ((t - a.t0) * 10).rounded() / 10 }
        a.pauses = pz.map { [rel($0[0]), rel($0[1])] }
        a.markers = w.events.filter { $0.type == "Marker" }.map { rel($0.t) }.sorted()
        a.segments = w.events.filter { $0.type == "Segment" }.sorted { $0.t < $1.t }.map { [rel($0.t), ($0.dur * 10).rounded() / 10] }
        if a.sport == "swim" {
            a.laps = w.events.filter { $0.type == "Lap" }.sorted { $0.t < $1.t }.map { e -> [Double] in
                let t: Double = ((e.t - a.t0) * 100).rounded() / 100, dur: Double = (e.dur * 100).rounded() / 100
                let style: Double = Double(e.meta["HKSwimmingStrokeStyle"] ?? "") ?? 0
                let swolf: Double = ((Double(e.meta["HKSWOLFScore"] ?? "") ?? 0) * 10).rounded() / 10
                return [t, dur, style, swolf]
            }
        }
        return a
    }

    /// GPX track points: one <trkpt> per line in Health's route files.
    static func gpx(_ data: Data) -> [(t: Double, lat: Double, lon: Double, ele: Double?)] {
        var out: [(t: Double, lat: Double, lon: Double, ele: Double?)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let all = raw.bindMemory(to: UInt8.self)
            guard let base = all.baseAddress else { return }
            var start = 0
            while start < all.count {
                let nl = memchr(base + start, 10, all.count - start)
                let end = nl.map { UnsafeRawPointer(base).distance(to: UnsafeRawPointer($0)) } ?? all.count
                let line = UnsafeBufferPointer(rebasing: all[start..<end])
                start = end + 1
                guard find(line, "<trkpt") != nil, let lat = number(line, after: "lat=\""), let lon = number(line, after: "lon=\""),
                      let ti = find(line, "<time>"), let t = epoch(line, at: ti + 6) else { continue }
                var ele: Double?
                if let ei = find(line, "<ele>") {
                    var buf = [CChar](repeating: 0, count: 32), n = 0
                    while ei + 5 + n < line.count, n < 31, line[ei + 5 + n] != UInt8(ascii: "<") { buf[n] = CChar(bitPattern: line[ei + 5 + n]); n += 1 }
                    ele = strtod(buf, nil)
                }
                out.append((t, lat, lon, ele))
            }
        }
        return out
    }
}
