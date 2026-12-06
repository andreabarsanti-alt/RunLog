import Foundation

/// Importer for an adidas Running (Runtastic) data export folder (the one with Sport-sessions/).
enum Runtastic {
    /// sport_type_id -> (sport, environment)
    static let sports: [String: (String, String)] = [
        "1": ("run", "outdoor"),
        "14": ("run", "indoor"),      // treadmill
        "18": ("swim", "pool"),
    ]

    static func isExport(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("Sport-sessions").path)
    }

    private static func json(_ url: URL) -> Any? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    private static let localFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// Every run or swim in the export. `skipped`: other sport types, by id.
    static func load(_ root: URL) throws -> (acts: [Activity], skipped: [String: Int]) {
        let sess = root.appendingPathComponent("Sport-sessions")
        guard isExport(root) else { throw AppError("\(root.lastPathComponent) is not a Runtastic export (no Sport-sessions folder).") }
        let files = ((try? FileManager.default.contentsOfDirectory(at: sess, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var acts: [Activity] = [], skipped: [String: Int] = [:]
        func dbl(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }

        for f in files {
            guard let o = json(f) as? [String: Any], let startMs = dbl(o["start_time"]) else { continue }
            let sid = (o["sport_type_id"] as? String) ?? (o["sport_type_id"] as? NSNumber)?.stringValue ?? "?"
            guard let (sport, env) = sports[sid] else { skipped[sid, default: 0] += 1; continue }
            var feat: [String: [String: Any]] = [:]
            for x in (o["features"] as? [[String: Any]]) ?? [] {
                if let t = x["type"] as? String { feat[t] = x["attributes"] as? [String: Any] ?? [:] }
            }
            let tm = feat["track_metrics"] ?? [:], initial = feat["initial_values"] ?? [:]
            var a = Activity()
            a.id = o["id"] as? String ?? f.deletingPathExtension().lastPathComponent
            a.src = "runtastic"
            a.sport = sport; a.env = env
            a.manual = (o["tracking_method"] as? String) == "manual"
            let offset = dbl(o["start_time_timezone_offset"]) ?? 0
            a.start = localFormat.string(from: Date(timeIntervalSince1970: (startMs + offset) / 1000))
            a.dist = dbl(tm["distance"]) ?? dbl(initial["distance"]) ?? dbl(o["distance"]) ?? 0
            a.dur = ((dbl(o["duration"]) ?? 0) / 1000).rounded()
            a.elev = dbl(tm["elevation_gain"])

            let gps = sess.appendingPathComponent("GPS-data").appendingPathComponent(f.lastPathComponent)
            if env == "outdoor", var pts = json(gps) as? [[String: Any]] {
                pts = pts.filter { $0["latitude"] is NSNumber && $0["timestamp"] is NSNumber }
                pts.sort { dbl($0["timestamp"])! < dbl($1["timestamp"])! }
                if pts.count > 1 {
                    a.t0 = dbl(pts[0]["timestamp"])!.rounded() / 1000     // ms -> s
                    for p in pts {
                        a.wall.append(dbl(p["timestamp"])! / 1000 - a.t0)
                        a.moving.append(dbl(p["duration"]).map { $0 / 1000 })
                        a.d.append(dbl(p["distance"]) ?? a.d.last ?? 0)
                        a.lat.append(dbl(p["latitude"])!); a.lon.append(dbl(p["longitude"]) ?? 0)
                        a.ele.append(dbl(p["altitude"]))
                    }
                }
            }
            let hrf = sess.appendingPathComponent("Heart-rate-data").appendingPathComponent(f.lastPathComponent)
            if let hs = json(hrf) as? [[String: Any]] {
                let rows = hs.compactMap { h -> (Double, Double)? in
                    guard let ts = dbl(h["timestamp"]), let v = dbl(h["heart_rate"]), v > 0 else { return nil }
                    return (ts / 1000, v)
                }.sorted { $0.0 < $1.0 }
                if !rows.isEmpty {
                    if a.t0 == 0 { a.t0 = rows[0].0 }
                    a.hrT = rows.map { $0.0 - a.t0 }; a.hrV = rows.map { $0.1 }
                    let avg: Double = a.hrV.reduce(0, +) / Double(a.hrV.count)
                    let mx: Double = a.hrV.max() ?? 0
                    a.hr = [Int(avg.rounded()), Int(mx)]
                }
            }
            acts.append(a)
        }
        return (acts, skipped)
    }
}
