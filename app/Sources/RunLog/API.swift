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
    var beWhole: [String]?               // distances in `be` estimated from the whole run's average pace
    var iv: Analysis.Intervals?
    var prog: Analysis.Progression?      // runs: pace building steadily (then easing off)
    var glitches: Int?
    var hasTrack: Bool
    var pool: Double?
    var laps: Int?                       // pool swims: number of lengths
    var swolf: Double?                   // pool swims: average SWOLF
    var segs: Int?                       // runs: segments you marked on the Watch
    var untimed: Bool?                   // route without times: map only
    var name: String?                    // from Strava
    var gear: String?                    // from Strava (shoes)
    var trackFrom: String?               // "strava" when Strava's samples replaced the session's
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
        e.summary.name = a.name; e.summary.gear = a.gear; e.summary.trackFrom = a.trackFrom
        // Every distance takes the best evidence there is: the exact fastest stretch of the track (or lengths),
        // or a bound from the Watch's km splits, or from the session's average pace — whichever is fastest.
        // The average-pace bound only stands in for a missing track: with a timed track covering the session, the
        // track itself is the better evidence (the totals can disagree with it: Nike's distance vs the GPS).
        let tracked = (a.hasTrack && !a.untimed ? Analysis.clean(a).d.last ?? 0 : 0) >= 0.9 * a.dist
        let watch = Analysis.watchSplitEfforts(a), whole = tracked ? [:] : Analysis.wholeRunEfforts(a)
        for k in Set(watch.keys).union(whole.keys).sorted() {
            let own = e.summary.be?[k]?[0] ?? .infinity
            let w = watch[k]?[0] ?? .infinity, h = whole[k]?[0] ?? .infinity
            guard min(w, h) < own else { continue }
            e.summary.be = e.summary.be ?? [:]
            if w <= h { e.summary.be![k] = watch[k]!; e.summary.beWatch = (e.summary.beWatch ?? []) + [k] }
            else { e.summary.be![k] = whole[k]!; e.summary.beWhole = (e.summary.beWhole ?? []) + [k] }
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
                s.iv = Analysis.userSegments(a, st).flatMap { Analysis.segmentIntervals($0) } ?? Analysis.intervals(st)
                if s.iv == nil { s.prog = Analysis.progression(st) }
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
        func stamp(_ f: URL) -> String? {
            guard let a = try? FileManager.default.attributesOfItem(atPath: f.path) else { return nil }
            return "\((a[.size] as? NSNumber)?.intValue ?? 0)-\(Int((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0))"
        }
        // a session's stamp covers its overlays too
        let stamps = files.map { f -> String in
            (stamp(f) ?? "") + Store.overlaySources.map { s in stamp(store.overlayURL(Store.key(f), source: s)).map { "+\(s)" + $0 } ?? "" }.joined()
        }
        var result = [IndexCache.Entry?](repeating: nil, count: files.count)
        var todo: [Int] = []
        for i in files.indices {
            if let e = old[rel[i]], e.stamp == stamps[i] { result[i] = e } else { todo.append(i) }
        }
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: todo.count) { k in
            let i = todo[k]
            guard let a = try? self.loadMerged(files[i]) else { return }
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

    /// A session with what other sources (Smashrun, Strava) add to it (see Store.applyOverlay).
    func loadMerged(_ url: URL) throws -> Activity {
        var a = try Store.load(url)
        for o in store.overlayURLs(Store.key(url)) { if let ov = try? Store.load(o) { Store.applyOverlay(ov, to: &a) } }
        return a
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
        let a = try loadMerged(root.appendingPathComponent(e.summary.file))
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

    struct StravaResult: Encodable {
        var source = "strava"; var folder: String
        var matched = 0                 // Strava activities that are sessions already here
        var track = 0                   // …whose samples Strava improves (no route, route without times, GPS lost)
        var heartRate = 0               // …given heart rate they lacked or had sparsely
        var named = 0                   // …given a name or shoes
        var overlays: Int; var unchanged: Int
        var merge: Store.MergeResult    // Strava-only activities, added as sessions
        var skipped: [String: Int]
        var committed: Bool
    }

    /// Start of a session as epoch seconds (Health ids are the UTC start; other sources: local start).
    static func epochStart(_ s: Summary) -> Double? {
        if s.src == "health", let d = AppleHealth.idFormat.date(from: s.id) { return d.timeIntervalSince1970 }
        guard let local = localSeconds(s.start) else { return nil }
        return local - Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: local)))
    }

    /// Timed samples cover this share of the session's distance.
    static func coverage(_ a: Activity, of dist: Double) -> Double {
        guard a.hasTrack, !a.untimed, dist > 0 else { return 0 }
        return (Analysis.clean(a).d.last ?? 0) / dist
    }

    /// Strava archive: for each session already here (matched by start within 3 min, same sport), keep what
    /// Strava adds in an overlay: name and shoes always; samples when the session's own cover < 90 % of the run
    /// and Strava's ≥ 90 % (outdoor runs, open-water swims); heart rate when the session has under half as many
    /// samples. Strava-only
    /// activities become sessions.
    func importStrava(_ url: URL, progress: ((String) -> Void)? = nil) throws -> StravaResult {
        let (dir, cleanup) = try Strava.folder(url)
        defer { cleanup() }
        let r = try Strava.load(dir, progress: progress)
        return try importOverlays(r, src: "strava", from: url,
                                  message: { "Import Strava archive \(url.lastPathComponent): \($0.matched) matched (\($0.track) better tracks, \($0.heartRate) heart rate), \($0.merge.new) Strava-only" })
    }

    /// A Smashrun export (Nike Run Club runs as TCX files): matched and overlaid like the Strava archive.
    func importSmashrun(_ url: URL, progress: ((String) -> Void)? = nil) throws -> StravaResult {
        let (dir, cleanup) = try Smashrun.folder(url)
        defer { cleanup() }
        let r = try Smashrun.load(dir, progress: progress)
        return try importOverlays(r, src: "smashrun", from: url,
                                  message: { "Import Smashrun export \(url.lastPathComponent): \($0.matched) matched (\($0.track) better tracks, \($0.heartRate) heart rate), \($0.merge.new) Smashrun-only" })
    }

    /// Another source's activities onto the sessions: what each adds goes into an overlay
    /// (<data>/<src>/<session key>.json); what matches nothing becomes a session of its own.
    func importOverlays(_ r: Strava.Result, src: String, from url: URL, message: (StravaResult) -> String) throws -> StravaResult {
        let l = DataLock.of(root); l.lock(); defer { l.unlock() }
        var targets: [(start: Double, e: IndexCache.Entry)] = []
        for e in entries() where e.summary.src != src {
            if let t = Self.epochStart(e.summary) { targets.append((t, e)) }
        }
        var used = Set<String>()
        var overlays: [Activity] = [], standalone: [Activity] = []
        var res = StravaResult(source: src, folder: url.path, overlays: 0, unchanged: 0, merge: Store.MergeResult(), skipped: r.skipped, committed: false)
        // Matching, in three passes: starts within 3 min; then time ranges overlapping by half the shorter
        // (a race recorded apart from the warm-up); then, for an entry typed in on Strava (no file), the only
        // session of that sport on that day.
        func span(_ s: Summary, _ start: Double) -> (Double, Double) { (start, start + s.dur) }
        var matchOf: [Int: (start: Double, e: IndexCache.Entry)] = [:]
        for pass in 0..<3 {
            for (k, it) in r.items.enumerated() where matchOf[k] == nil {
                let pool = targets.filter { $0.e.summary.sport == it.act.sport && !used.contains($0.e.summary.file) }
                var pick: (start: Double, e: IndexCache.Entry)?
                switch pass {
                case 0:
                    pick = pool.filter { abs($0.start - it.startEpoch) < 180 }.min { abs($0.start - it.startEpoch) < abs($1.start - it.startEpoch) }
                case 1:
                    let a0 = it.startEpoch, a1 = it.startEpoch + max(it.act.dur, it.act.wall.last ?? 0)
                    pick = pool.first { t in
                        let (b0, b1) = span(t.e.summary, t.start)
                        let ov = min(a1, b1) - max(a0, b0)
                        return ov > 0 && ov >= 0.5 * min(a1 - a0, b1 - b0)
                    }
                default:
                    guard !it.hasFile else { continue }
                    let day = String(it.act.start.prefix(10))
                    let same = pool.filter { $0.e.summary.start.hasPrefix(day) }
                    if same.count == 1 { pick = same[0] }
                }
                if let p = pick { matchOf[k] = p; used.insert(p.e.summary.file) }
            }
        }
        for (k, it) in r.items.enumerated() {
            guard let best = matchOf[k] else {
                if it.hasFile || it.act.dist > 0 { standalone.append(it.act) }
                continue
            }
            res.matched += 1
            let file = root.appendingPathComponent(best.e.summary.file)
            guard let a = try? Store.load(file) else { continue }
            var o = Activity()
            o.id = it.act.id; o.src = src; o.sport = it.act.sport; o.env = a.env; o.start = it.act.start
            o.dist = it.act.dist; o.dur = it.act.dur
            // Smashrun rounds a run's start to the minute (all its times move with it); the session's start is exact
            var item = it.act
            if src == "smashrun", abs(best.start - it.startEpoch) < 60 { item.t0 = best.start }
            o.name = it.act.name; o.gear = it.act.gear; o.forKey = Store.key(file)
            let ref = max(a.dist, it.act.dist)
            let canTrack = a.env == "outdoor" && !a.manual || a.env == "open_water"
            if canTrack && Self.coverage(a, of: ref) < 0.9 && Self.coverage(item, of: ref) >= 0.9 {
                o.t0 = item.t0
                o.wall = it.act.wall; o.moving = it.act.moving; o.d = it.act.d; o.lat = it.act.lat; o.lon = it.act.lon; o.ele = it.act.ele
                o.pauses = it.act.pauses
                res.track += 1
            }
            if it.act.hrT.count > 2 * a.hrT.count {      // none, or much sparser than this source's
                o.t0 = item.t0; o.hrT = it.act.hrT; o.hrV = it.act.hrV; o.hr = it.act.hr
                res.heartRate += 1
            }
            if o.name != nil || o.gear != nil { res.named += 1 }
            overlays.append(o)
        }
        let w = try store.writeOverlays(overlays)
        res.overlays = w.written; res.unchanged = w.same
        res.merge = try store.merge(standalone)
        res.committed = git.commit(message(res))
        invalidate()
        return res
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

    var openURL: ((URL) -> Void)?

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
        case ("GET", "update", 1): return try j(Update.check())
        case ("POST", "update", 2) where r[1] == "install":
            let u = Update.check()
            guard u.newer else { throw AppError(u.error ?? "Already up to date.") }
            Update.relaunch(try Update.install(u))
            return ok
        case ("POST", "open", 1):
            // only the app's own GitHub pages
            guard let s = body["url"] as? String, s.hasPrefix("https://github.com/\(Update.repo)/"), let u = URL(string: s) else { throw AppError("Not an app page") }
            DispatchQueue.main.async { self.openURL?(u) }
            return ok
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
        case ("POST", "import", 2) where r[1] == "strava":
            var file = (body["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if file == nil { file = chooseFolder?("Choose the Strava archive: the export_… folder (with activities.csv) or its zip", "Import", false, true) }
            guard let f = file else { return try j(["cancelled": true]) }
            let res = try importStrava(f)
            onChange?()
            return try j(res)
        case ("POST", "import", 2) where r[1] == "smashrun":
            var file = (body["path"] as? String).map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            if file == nil { file = chooseFolder?("Choose the Smashrun export: the folder of .tcx files, or its zip", "Import", false, true) }
            guard let f = file else { return try j(["cancelled": true]) }
            let res = try importSmashrun(f)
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
