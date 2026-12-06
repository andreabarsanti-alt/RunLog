import Foundation

/// What the page gets for each activity (no samples).
struct Summary: Codable {
    var id: String, src: String, sport: String, env: String
    var manual: Bool
    var start: String
    var dist: Double, dur: Double
    var elev: Double?
    var hr: [Int]?
    var be: [String: [Double]]?          // best time per distance: [seconds, start_m, end_m]
    var beWatch: [String]?               // distances in `be` that come from the Watch's km splits (GPS lost)
    var iv: Analysis.Intervals?
    var glitches: Int?
    var hasTrack: Bool
    var pool: Double?
    var laps: Int?                       // pool swims: number of lengths
    var swolf: Double?                   // pool swims: average SWOLF
    var segs: Int?                       // runs: segments you marked on the Watch
    var untimed: Bool?                   // route without times: map only
    var file: String                     // path relative to the data folder
}

/// Analysis results per activity file, kept in <data>/cache/ (not in git) so a launch only analyses
/// files that changed.
struct IndexCache: Codable {
    struct Entry: Codable { var stamp: String; var summary: Summary; var track: [[Double]]? }
    var version: Int
    var entries: [String: Entry]
}

final class API: @unchecked Sendable {
    let root: URL
    let git: Git
    let store: Store
    let webDir: URL?
    var onChange: (() -> Void)?
    /// Ask the user for a folder (runs on the main thread; set by the app). nil in the command line.
    var chooseFolder: ((_ message: String, _ prompt: String, _ create: Bool, _ files: Bool) -> URL?)?

    private var cache: [String: IndexCache.Entry]?
    private let cacheLock = NSLock()

    init(root: URL, webDir: URL? = nil) {
        self.root = root
        git = Git(root: root)
        store = Store(root: root)
        self.webDir = webDir
    }

    // MARK: index

    var cacheURL: URL { root.appendingPathComponent("cache/index.json") }

    func invalidate() { cacheLock.lock(); cache = nil; cacheLock.unlock() }

    static func summarize(_ a: Activity, file: String) -> IndexCache.Entry {
        var e = summarizeTrack(a, file: file)
        // GPS lost for part of the run (or no route): the longer distances from the Watch's own km splits
        let st = a.hasTrack && !a.untimed ? Analysis.clean(a) : nil
        let w = Analysis.watchSplitEfforts(a, trackDistance: st?.d.last ?? 0)
        for (k, v) in w.sorted(by: { $0.key < $1.key }) where e.summary.be?[k] == nil {
            e.summary.be = e.summary.be ?? [:]
            e.summary.be![k] = v
            e.summary.beWatch = (e.summary.beWatch ?? []) + [k]
        }
        return e
    }

    private static func summarizeTrack(_ a: Activity, file: String) -> IndexCache.Entry {
        var s = Summary(id: a.id, src: a.src, sport: a.sport, env: a.env, manual: a.manual, start: a.start,
                        dist: a.dist, dur: a.dur, elev: a.elev, hr: a.hr, hasTrack: a.hasTrack, pool: a.pool, file: file)
        var track: [[Double]]?
        if a.untimed { s.untimed = true; return IndexCache.Entry(stamp: "", summary: s, track: Analysis.heatTrack(a)) }
        if a.hasTrack {
            let st = Analysis.clean(a)
            if a.sport == "run" && a.env == "outdoor" && !a.manual {
                s.be = Analysis.bestEfforts(st)
                s.iv = Analysis.intervals(st)
            }
            if !st.breaks.isEmpty { s.glitches = st.breaks.count }
            track = Analysis.heatTrack(a)
        }
        if a.sport == "swim", a.env == "pool", !a.laps.isEmpty {
            s.laps = a.laps.count
            let sw = a.laps.map { $0.count > 3 ? $0[3] : 0 }.filter { $0 > 0 }
            if !sw.isEmpty { s.swolf = (sw.reduce(0, +) / Double(sw.count) * 10).rounded() / 10 }
            if let p = a.pool { s.be = Analysis.swimBestEfforts(laps: a.laps, pool: p) }
        }
        if !a.markers.isEmpty { s.segs = a.markers.count + 1 }
        return IndexCache.Entry(stamp: "", summary: s, track: track)
    }

    /// Every activity's analysis, recomputing only files that changed since the cache was written.
    func entries() -> [IndexCache.Entry] {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let c = cache { return c.values.sorted { $0.summary.start < $1.summary.start } }
        var old: [String: IndexCache.Entry] = [:]
        if let d = try? Data(contentsOf: cacheURL), let c = try? JSONDecoder().decode(IndexCache.self, from: d),
           c.version == Analysis.version { old = c.entries }
        let files = store.files()
        let base = root.standardizedFileURL.path + "/"
        let rel = files.map { $0.standardizedFileURL.path.replacingOccurrences(of: base, with: "") }
        let stamps = files.map { f -> String in
            let a = try? FileManager.default.attributesOfItem(atPath: f.path)
            return "\((a?[.size] as? NSNumber)?.intValue ?? 0)-\(Int((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))"
        }
        var result = [IndexCache.Entry?](repeating: nil, count: files.count)
        var todo: [Int] = []
        for i in files.indices {
            if let e = old[rel[i]], e.stamp == stamps[i] { result[i] = e } else { todo.append(i) }
        }
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: todo.count) { k in
            let i = todo[k]
            guard let a = try? Store.load(files[i]) else { return }
            var e = Self.summarize(a, file: rel[i])
            e.stamp = stamps[i]
            lock.lock(); result[i] = e; lock.unlock()
        }
        var map: [String: IndexCache.Entry] = [:]
        for i in files.indices { if let e = result[i] { map[rel[i]] = e } }
        if !todo.isEmpty || map.count != old.count {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let d = try? JSONEncoder().encode(IndexCache(version: Analysis.version, entries: map)) { try? d.write(to: cacheURL, options: .atomic) }
        }
        cache = map
        return map.values.sorted { $0.summary.start < $1.summary.start }
    }

    func entry(_ id: String) -> IndexCache.Entry? { entries().first { $0.summary.id == id } }

    // MARK: views

    struct State: Encodable {
        var version: String
        var dataRoot: String
        var git: Git.Status
        var activities: Int
        var readonly: Bool
        var runDistances: [[String]]
        var swimDistances: [[String]]
        var generated: String
    }

    func state(readonly: Bool = false) -> State {
        State(version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
              dataRoot: root.path, git: readonly ? Git.Status(repo: false) : git.status(), activities: entries().count,
              readonly: readonly,
              runDistances: Analysis.runDistances.map { [$0.key, num($0.m, 1)] },
              swimDistances: Analysis.swimDistances.map { [$0.key, num($0.m, 1)] },
              generated: isoNow())
    }

    struct Detail: Encodable {
        var summary: Summary
        var points: [[Double?]]       // [dist_m, moving_s, lat, lon, pace_s_per_km, ele, hr]
        var splits: [[Double]]        // [end_m, seconds]
        var splitsFrom: String        // "watch" (the Workout app's own km splits) or "gps"
        var segments: [[Double]]?     // segments you marked: [start_m, end_m, seconds]
        var laps: [[Double]]?         // pool lengths: [start_s, seconds, stroke, swolf]
        var hr: [[Double]]?           // heart rate without a track: [seconds since start, bpm]
        var movingTime: Double?
        var hrSeries: Bool
    }

    func detail(_ id: String) throws -> Detail {
        guard let e = entry(id) else { throw AppError("No activity \(id)") }
        let a = try Store.load(root.appendingPathComponent(e.summary.file))
        let watch = Analysis.watchSplits(a)
        var d = Detail(summary: e.summary, points: [], splits: watch ?? [], splitsFrom: watch == nil ? "gps" : "watch",
                       laps: a.laps.isEmpty ? nil : a.laps, movingTime: nil, hrSeries: !a.hrT.isEmpty)
        guard a.hasTrack else {
            if !a.hrT.isEmpty { d.hr = a.hrT.indices.map { [a.hrT[$0], a.hrV[$0]] } }
            return d
        }
        let st = Analysis.clean(a)
        d.points = Analysis.points(a, st)
        if a.untimed { d.points = d.points.map { var p = $0; p[1] = nil; p[4] = nil; return p }; return d }
        if watch == nil, a.sport == "run" { d.splits = Analysis.splits(st) }
        d.segments = Analysis.userSegments(a, st)
        d.movingTime = st.t.last
        return d
    }

    func tracks() -> [String: [[Double]]] {
        var out: [String: [[Double]]] = [:]
        for e in entries() { if let t = e.track, t.count > 1 { out[e.summary.id] = t } }
        return out
    }

    // MARK: changes

    func label(_ id: String) -> String {
        guard let s = entry(id)?.summary else { return id }
        return "\(s.start.prefix(10)) \(num(s.dist / 1000, 1)) km \(s.sport)"
    }

    func exclude(activity: String, distance: String, note: String?) throws {
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        var r = Records.load(root)
        guard !r.excluded.contains(where: { $0.activity == activity && $0.distance == distance }) else { return }
        r.excluded.append(Exclusion(activity: activity, distance: distance, date: String(isoNow().prefix(10)),
                                    note: note?.isEmpty == false ? note : nil))
        try r.save(root)
        git.commit("Exclude \(label(activity)) from \(distance == "all" ? "all personal bests" : distance + " personal bests")")
    }

    func restore(activity: String, distance: String) throws {
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        var r = Records.load(root)
        r.excluded.removeAll { $0.activity == activity && $0.distance == distance }
        try r.save(root)
        git.commit("Restore \(label(activity)) to \(distance == "all" ? "personal bests" : distance + " personal bests")")
    }

    struct ImportResult: Encodable {
        var source: String; var folder: String; var merge: Store.MergeResult; var skipped: [String: Int]; var committed: Bool
        var duplicates: Int = 0       // the same session already there from another source, or twice in the export
    }

    /// Local start ("2019-09-26T07:51:00") as seconds, for comparing starts across sources.
    static func localSeconds(_ s: String) -> Double? {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: String(s.prefix(19)))?.timeIntervalSince1970
    }

    func importHealth(_ url: URL, progress: ((String) -> Void)? = nil) throws -> ImportResult {
        let r = try AppleHealth.load(url, progress: progress)
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        // A session already there from another source (Runtastic wrote its runs to Health too): keep that one.
        var others: [String: [Double]] = [:]
        for e in entries() where e.summary.src != "health" {
            if let t = Self.localSeconds(e.summary.start) { others[e.summary.sport, default: []].append(t) }
        }
        let fresh = r.acts.filter { a in
            guard let t = Self.localSeconds(a.start) else { return true }
            return !(others[a.sport] ?? []).contains { abs($0 - t) < 180 }
        }
        let m = try store.merge(fresh)
        let made = git.commit("Import Apple Health export \(url.lastPathComponent): \(m.new) new, \(m.updated) updated")
        invalidate()
        return ImportResult(source: "health", folder: url.path, merge: m, skipped: r.skipped, committed: made,
                            duplicates: r.duplicates + r.acts.count - fresh.count)
    }

    func importRuntastic(_ folder: URL) throws -> ImportResult {
        let (acts, skipped) = try Runtastic.load(folder)
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        let m = try store.merge(acts)
        let made = git.commit("Import Runtastic export \(folder.lastPathComponent): \(m.new) new, \(m.updated) updated")
        invalidate()
        return ImportResult(source: "runtastic", folder: folder.path, merge: m, skipped: skipped, committed: made)
    }

    // MARK: static export

    /// A copy of the page with every answer it needs frozen into data.js: opens from disk (or a phone)
    /// without the app. Read-only.
    func export(to dir: URL) throws -> String {
        guard let web = webDir else { throw AppError("The page files were not found.") }
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for item in ["index.html", "app.js", "vendor"] {
            let dst = dir.appendingPathComponent(item)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: web.appendingPathComponent(item), to: dst)
        }
        var parts: [String] = []
        func add(_ path: String, _ json: String) {
            let key = String(decoding: (try? JSONSerialization.data(withJSONObject: path, options: [.fragmentsAllowed])) ?? Data("\"\"".utf8), as: UTF8.self)
            parts.append("\(key):\(json)")
        }
        let enc = JSON.encoder(pretty: false)
        func j<T: Encodable>(_ v: T) throws -> String { String(decoding: try enc.encode(v), as: UTF8.self) }
        add("/api/state", try j(state(readonly: true)))
        add("/api/activities", try j(entries().map(\.summary)))
        add("/api/tracks", try j(tracks()))
        add("/api/records", try j(Records.load(root)))
        for e in entries() { add("/api/activity/\(e.summary.id)", try j(try detail(e.summary.id))) }
        let js = "window.STATIC = {\n" + parts.joined(separator: ",\n") + "\n};\n"
        try Data(js.replacingOccurrences(of: "</", with: "<\\/").utf8).write(to: dir.appendingPathComponent("data.js"))
        return dir.appendingPathComponent("index.html").path
    }

    // MARK: requests

    func handle(method: String, path: String, body: [String: Any]) throws -> String {
        let p = path.split(separator: "/").map { $0.removingPercentEncoding ?? String($0) }
        guard p.first == "api" else { throw AppError("Unknown request \(path)") }
        let r = Array(p.dropFirst())
        let ok = try JSON.string(["ok": true])
        let enc = JSON.encoder(pretty: false)
        func j<T: Encodable>(_ v: T) throws -> String { String(decoding: try enc.encode(v), as: UTF8.self) }
        switch (method, r.first ?? "", r.count) {
        case ("GET", "state", 1): return try j(state())
        case ("GET", "activities", 1): return try j(entries().map(\.summary))
        case ("GET", "tracks", 1): return try j(tracks())
        case ("GET", "activity", 2): return try j(try detail(r[1]))
        case ("GET", "records", 1): return try j(Records.load(root))
        case ("POST", "records", 2) where r[1] == "exclude":
            try exclude(activity: body["activity"] as? String ?? "", distance: body["distance"] as? String ?? "all",
                        note: body["note"] as? String)
            onChange?(); return ok
        case ("POST", "records", 2) where r[1] == "restore":
            try restore(activity: body["activity"] as? String ?? "", distance: body["distance"] as? String ?? "all")
            onChange?(); return ok
        case ("POST", "sync", 1):
            let report = try git.sync()
            invalidate(); onChange?()
            return try j(["report": report])
        case ("POST", "import", 2) where r[1] == "runtastic":
            var folder = (body["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if folder == nil { folder = chooseFolder?("Choose the Runtastic export folder (it contains Sport-sessions)", "Import", false, false) }
            guard let f = folder else { return try j(["cancelled": true]) }
            let res = try importRuntastic(f)
            onChange?()
            return try j(res)
        case ("POST", "import", 2) where r[1] == "health":
            var file = (body["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if file == nil { file = chooseFolder?("Choose the Apple Health export: the zip from the Health app (export.zip), or its unzipped folder", "Import", false, true) }
            guard let f = file else { return try j(["cancelled": true]) }
            let res = try importHealth(f)
            onChange?()
            return try j(res)
        case ("POST", "export", 1):
            var dir = (body["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if dir == nil {
                dir = chooseFolder?("Choose where to put the RunLog export (a folder named RunLog export is made there)", "Export Here", true, false)?
                    .appendingPathComponent("RunLog export")
            }
            guard let d = dir else { return try j(["cancelled": true]) }
            return try j(["path": try export(to: d)])
        default:
            throw AppError("Unknown request \(method) \(path)")
        }
    }
}
