import Foundation

/// One run or swim as stored: header fields plus its raw samples.
struct Activity {
    var id = "", src = "", sport = "run", env = "outdoor", manual = false, start = ""
    var dist = 0.0, dur = 0.0
    var elev: Double?
    var hr: [Int]?                     // [average, max]
    var t0 = 0.0                       // epoch seconds of the first sample
    // GPS samples (same length): wall seconds since t0, device moving seconds, distance m, position, elevation
    var wall: [Double] = [], moving: [Double?] = [], d: [Double] = [], lat: [Double] = [], lon: [Double] = [], ele: [Double?] = []
    // heart rate: seconds since t0, bpm
    var hrT: [Double] = [], hrV: [Double] = []
    // workout events (seconds since t0): pauses [from, to]; segment markers you set; the device's split
    // events [start, duration] (Apple: one chain per km and one per mile; swims: sets)
    var pauses: [[Double]] = [], markers: [Double] = [], segments: [[Double]] = []
    // swims: every length [start since t0, seconds, stroke style, SWOLF]; pool length in metres
    var laps: [[Double]] = []
    var pool: Double?
    // the route has no usable times (Strava wrote some runs to Health that way): map only, no paces or bests
    var untimed = false
    // from Strava: the activity's name and shoes; for an overlay, the session it belongs to ("health_<id>")
    var name: String?, gear: String?, forKey: String?
    var trackFrom: String?             // set when the samples came from another source ("strava")

    var hasTrack: Bool { wall.count > 1 }
    /// Samples with a GPS position (lat/lon are NaN where a sample has distance only).
    var hasGPS: Bool { lat.contains { !$0.isNaN } }
}

/// Activities on disk: one JSON file per activity under <data>/activities/<year>/, one sample per line so
/// git diffs stay small. The file name holds the natural key (source + source id): importing the same export
/// twice finds every activity already there.
///
///     {
///      "id": "...", "src": "runtastic", "sport": "run", "env": "outdoor", "manual": false,
///      "start": "2018-04-22T09:21:15", "dist": 4958, "dur": 2011, "elev": 11, "hr": [150,171],
///      "t0": 1524381676.711,
///      "samples": [
///       [wall_s_since_t0, moving_s|null, dist_m, lat, lon, ele?],
///       ...
///      ],
///      "hr_samples": [[s_since_t0, bpm], ...]
///     }
struct Store {
    let root: URL
    var activitiesDir: URL { root.appendingPathComponent("activities") }

    static func safe(_ s: String) -> String {
        String(s.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "-" })
    }

    func url(for a: Activity) -> URL {
        let date = String(a.start.prefix(10))
        let time = a.start.dropFirst(11).replacingOccurrences(of: ":", with: "").prefix(6)
        return activitiesDir.appendingPathComponent(String(a.start.prefix(4)))
            .appendingPathComponent("\(date)_\(time)_\(Self.safe(a.src))_\(Self.safe(a.id)).json")
    }

    /// '<src>_<id>' from a file name.
    static func key(_ url: URL) -> String {
        let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_", maxSplits: 2)
        return parts.count == 3 ? String(parts[2]) : url.lastPathComponent
    }

    func files() -> [URL] {
        let fm = FileManager.default
        let years = ((try? fm.contentsOfDirectory(at: activitiesDir, includingPropertiesForKeys: nil)) ?? [])
        return years.flatMap { y in
            ((try? fm.contentsOfDirectory(at: y, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: text format

    static func dumps(_ a: Activity) -> String {
        func s(_ v: String) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: [v], options: [.withoutEscapingSlashes]), as: UTF8.self).dropFirst().dropLast().description }
        var head: [(String, String)] = [
            ("id", s(a.id)), ("src", s(a.src)), ("sport", s(a.sport)), ("env", s(a.env)),
            ("manual", a.manual ? "true" : "false"), ("start", s(a.start)),
            ("dist", num(a.dist.rounded(), 0)), ("dur", num(a.dur.rounded(), 0)),
        ]
        if let e = a.elev { head.append(("elev", num(e, 1))) }
        if let h = a.hr { head.append(("hr", "[" + h.map(String.init).joined(separator: ",") + "]")) }
        if let p = a.pool { head.append(("pool", num(p, 2))) }
        if a.untimed { head.append(("untimed", "true")) }
        if let n = a.name { head.append(("name", s(n))) }
        if let g = a.gear { head.append(("gear", s(g))) }
        if let k = a.forKey { head.append(("for", s(k))) }
        func rows(_ r: [[Double]], _ places: Int) -> String { "[" + r.map { "[" + $0.map { num($0, places) }.joined(separator: ",") + "]" }.joined(separator: ",") + "]" }
        if !a.pauses.isEmpty { head.append(("pauses", rows(a.pauses, 1))) }
        if !a.markers.isEmpty { head.append(("markers", "[" + a.markers.map { num($0, 1) }.joined(separator: ",") + "]")) }
        if !a.segments.isEmpty { head.append(("segments", rows(a.segments, 1))) }
        var blocks = head.map { " \(s($0.0)): \($0.1)" }
        if !a.laps.isEmpty {
            blocks.append(" \"laps\": [\n" + a.laps.map { "  [" + $0.map { num($0, 2) }.joined(separator: ",") + "]" }.joined(separator: ",\n") + "\n ]")
        }
        if a.hasTrack {
            blocks.append(" \"t0\": \(num(a.t0, 3))")
            let hasEle = a.ele.contains { $0 != nil }
            var rows: [String] = []
            rows.reserveCapacity(a.wall.count)
            for i in a.wall.indices {
                var r = "[\(num(a.wall[i], 3)),\(a.moving[i].map { num($0, 3) } ?? "null"),\(num(a.d[i], 2)),\(num(a.lat[i], 6)),\(num(a.lon[i], 6))"
                if hasEle { r += "," + (a.ele[i].map { num($0, 1) } ?? "null") }
                rows.append("  " + r + "]")
            }
            blocks.append(" \"samples\": [\n" + rows.joined(separator: ",\n") + "\n ]")
        }
        if !a.hrT.isEmpty {
            let rows = a.hrT.indices.map { "  [\(num(a.hrT[$0], 1)),\(num(a.hrV[$0], 0))]" }
            blocks.append(" \"hr_samples\": [\n" + rows.joined(separator: ",\n") + "\n ]")
        }
        return "{\n" + blocks.joined(separator: ",\n") + "\n}\n"
    }

    static func load(_ url: URL) throws -> Activity {
        guard let o = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw AppError("Not an activity: \(url.lastPathComponent)")
        }
        func dbl(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        var a = Activity()
        a.id = o["id"] as? String ?? ""
        a.src = o["src"] as? String ?? ""
        a.sport = o["sport"] as? String ?? "run"
        a.env = o["env"] as? String ?? "outdoor"
        a.manual = o["manual"] as? Bool ?? false
        a.start = o["start"] as? String ?? ""
        a.dist = dbl(o["dist"]) ?? 0
        a.dur = dbl(o["dur"]) ?? 0
        a.elev = dbl(o["elev"])
        a.hr = (o["hr"] as? [NSNumber])?.map(\.intValue)
        a.pool = dbl(o["pool"])
        a.untimed = o["untimed"] as? Bool ?? false
        a.name = o["name"] as? String; a.gear = o["gear"] as? String; a.forKey = o["for"] as? String
        func rows(_ k: String) -> [[Double]] { ((o[k] as? [[Any]]) ?? []).map { $0.map { dbl($0) ?? 0 } } }
        a.pauses = rows("pauses"); a.segments = rows("segments"); a.laps = rows("laps")
        a.markers = ((o["markers"] as? [NSNumber]) ?? []).map(\.doubleValue)
        a.t0 = dbl(o["t0"]) ?? 0
        if let rows = o["samples"] as? [[Any]] {
            for r in rows where r.count >= 5 {
                a.wall.append(dbl(r[0]) ?? 0); a.moving.append(dbl(r[1])); a.d.append(dbl(r[2]) ?? 0)
                a.lat.append(dbl(r[3]) ?? .nan); a.lon.append(dbl(r[4]) ?? .nan); a.ele.append(r.count > 5 ? dbl(r[5]) : nil)
            }
        }
        if let rows = o["hr_samples"] as? [[NSNumber]] {
            for r in rows where r.count >= 2 { a.hrT.append(r[0].doubleValue); a.hrV.append(r[1].doubleValue) }
        }
        return a
    }

    // MARK: overlays

    /// What another source adds to a session (name, shoes, and samples or heart rate when better), kept apart
    /// in <data>/<source>/<session key>.json so re-importing any source never loses another's part.
    /// Applied in this order (a later one wins where both add the same thing).
    static let overlaySources = ["smashrun", "strava"]
    func overlayURL(_ key: String, source: String) -> URL {
        root.appendingPathComponent(source).appendingPathComponent(key + ".json")
    }
    func overlayURLs(_ key: String) -> [URL] {
        Self.overlaySources.map { overlayURL(key, source: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The session with its overlay applied. Watch events (pauses, markers, splits, lengths) stay the session's;
    /// they are shifted to the overlay's time origin when its samples replace the session's.
    static func applyOverlay(_ o: Activity, to a: inout Activity) {
        a.name = o.name ?? a.name; a.gear = o.gear ?? a.gear
        let useSamples = o.hasTrack, useHR = o.hrT.count > 2 * a.hrT.count
        guard useSamples || useHR else { return }
        // a session without samples (Nike's totals in Health) has no t0: its events count from its start (the id)
        let base = a.t0 > 0 ? a.t0 : (AppleHealth.idFormat.date(from: a.id)?.timeIntervalSince1970 ?? o.t0)
        let shift = base - o.t0
        if useSamples {
            let ownPauses = !a.pauses.isEmpty
            if shift != 0 {
                a.pauses = a.pauses.map { $0.map { $0 + shift } }
                a.markers = a.markers.map { $0 + shift }
                a.segments = a.segments.map { [$0[0] + shift, $0[1]] }
                a.laps = a.laps.map { l in var l = l; l[0] += shift; return l }
                a.hrT = a.hrT.map { $0 + shift }
            }
            a.t0 = o.t0
            a.wall = o.wall; a.d = o.d; a.lat = o.lat; a.lon = o.lon; a.ele = o.ele
            if ownPauses {      // the Watch's pauses decide moving time
                a.moving = a.wall.map { w in max(0, w - a.pauses.reduce(0.0) { $0 + max(0, min(w, $1[1]) - $1[0]) }) }
            } else { a.moving = o.moving; a.pauses = o.pauses }
            a.untimed = false
            a.trackFrom = o.src
        }
        if useHR {
            let k = o.t0 - (useSamples ? o.t0 : base)
            a.hrT = o.hrT.map { $0 + k }; a.hrV = o.hrV
            if a.hr == nil { a.hr = o.hr }
        }
    }

    func writeOverlays(_ list: [Activity]) throws -> (written: Int, same: Int) {
        var w = 0, same = 0
        for o in list {
            guard let k = o.forKey else { continue }
            let url = overlayURL(k, source: o.src), text = Self.dumps(o)
            if (try? String(contentsOf: url, encoding: .utf8)) == text { same += 1; continue }
            try writeAtomically(text, to: url); w += 1
        }
        return (w, same)
    }

    // MARK: import

    struct MergeResult: Encodable { var new = 0, updated = 0, same = 0 }

    /// Write imported activities. New key: written. Same key and same text: untouched. Same key, other text
    /// (a re-export, or a better importer): replaced; activities hold no edits of yours (those live in
    /// personal-bests.json), so the import is the truth. Idempotent.
    func merge(_ acts: [Activity]) throws -> MergeResult {
        var existing: [String: URL] = [:]
        for f in files() { existing[Self.key(f)] = f }
        var r = MergeResult()
        for a in acts {
            let url = url(for: a)
            let text = Self.dumps(a)
            let old = existing[Self.key(url)]
            if let old, old == url, (try? String(contentsOf: old, encoding: .utf8)) == text { r.same += 1; continue }
            if let old, old != url { try? FileManager.default.removeItem(at: old) }
            if old == nil { r.new += 1 } else { r.updated += 1 }
            try writeAtomically(text, to: url)
        }
        return r
    }
}

/// Personal-best exclusions: your decisions, kept in personal-bests.json (in git, synced).
struct Exclusion: Codable, Hashable {
    var activity: String
    var distance: String        // a distance key such as "5K", or "all" for every distance
    var date: String
    var note: String?
}

struct Records: Codable {
    var excluded: [Exclusion] = []

    static func url(_ root: URL) -> URL { root.appendingPathComponent("personal-bests.json") }

    static func load(_ root: URL) -> Records {
        guard let d = try? Data(contentsOf: url(root)), let r = try? JSON.decoder.decode(Records.self, from: d) else { return Records() }
        return r
    }

    func save(_ root: URL) throws {
        var r = self
        r.excluded.sort { ($0.activity, $0.distance) < ($1.activity, $1.distance) }
        try writeAtomically(try JSON.string(r, pretty: true) + "\n", to: Self.url(root))
    }
}
