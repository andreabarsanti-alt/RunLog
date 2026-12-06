import Foundation

/// Smashrun export: one TCX file per run (`smashrun-<date>-<id>.tcx`), here the Nike Run Club runs of
/// 2019–2021 that reached Health with totals only. Each file has the run's GPS, distance, time and heart rate
/// every few seconds, and the run's notes (the workout). Read into the same items as the Strava archive, so the
/// same matching and overlays apply (src "smashrun", overlays in <data>/smashrun/).
enum Smashrun {
    /// A folder holding smashrun-*.tcx files (or a zip of one).
    static func isExport(_ dir: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.lowercased().hasSuffix(".tcx") }
    }

    /// The folder with the .tcx files; a zip is unzipped into a temporary folder (files may sit in a subfolder).
    static func folder(_ url: URL) throws -> (URL, cleanup: () -> Void) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { throw AppError("\(url.path) does not exist.") }
        if isDir.boolValue {
            guard isExport(url) else { throw AppError("\(url.lastPathComponent) has no .tcx files (not a Smashrun export).") }
            return (url, {})
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent("runlog-smashrun-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let r = try runCommand("/usr/bin/unzip", ["-q", "-o", "-j", url.path, "*.tcx", "-d", tmp.path])
        guard r.status == 0, isExport(tmp) else {
            try? fm.removeItem(at: tmp)
            throw AppError("\(url.lastPathComponent) has no .tcx files (not a Smashrun export).")
        }
        return (tmp, { try? fm.removeItem(at: tmp) })
    }

    static func load(_ root: URL, progress: ((String) -> Void)? = nil) throws -> Strava.Result {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".tcx") }.sorted()
        guard !files.isEmpty else { throw AppError("No .tcx files in \(root.path).") }
        var items: [Strava.Item] = [], skipped: [String: Int] = [:]
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: files.count) { k in
            guard let data = FileManager.default.contents(atPath: root.appendingPathComponent(files[k]).path),
                  let (a, start) = activity(data, file: files[k]) else {
                lock.lock(); skipped["unreadable", default: 0] += 1; lock.unlock(); return
            }
            lock.lock(); items.append(Strava.Item(act: a, startEpoch: start, hasFile: a.hasTrack || !a.d.isEmpty)); lock.unlock()
        }
        items.sort { $0.startEpoch < $1.startEpoch }
        progress?("Read \(items.count) Smashrun runs")
        return Strava.Result(items: items, skipped: skipped)
    }

    /// One TCX file. Pauses: gaps of more than 10 s between points (Nike's auto-pause records nothing).
    static func activity(_ data: Data, file: String) -> (Activity, Double)? {
        let text = String(decoding: data, as: UTF8.self)
        func tag(_ block: Substring, _ name: String) -> Substring? {
            guard let a = block.range(of: "<\(name)>"), let b = block.range(of: "</\(name)>", range: a.upperBound..<block.endIndex) else { return nil }
            return block[a.upperBound..<b.lowerBound]
        }
        let all = text[...]
        guard let act = all.range(of: "<Activity Sport=\"") else { return nil }
        let sportName = all[act.upperBound...].prefix { $0 != "\"" }
        guard sportName.lowercased().hasPrefix("run") else { return nil }

        var s = Strava.Stream()
        var rest = all
        while let a = rest.range(of: "<Trackpoint>") {
            guard let b = rest.range(of: "</Trackpoint>", range: a.upperBound..<rest.endIndex) else { break }
            let block = rest[a.upperBound..<b.lowerBound]
            rest = rest[b.upperBound...]
            guard let ts = tag(block, "Time"), let t = AppleHealth.epoch(String(ts)) else { continue }
            s.t.append(t)
            s.lat.append(tag(block, "LatitudeDegrees").flatMap { Double($0) })
            s.lon.append(tag(block, "LongitudeDegrees").flatMap { Double($0) })
            s.ele.append(tag(block, "AltitudeMeters").flatMap { Double($0) })
            s.d.append(tag(block, "DistanceMeters").flatMap { Double($0) })
            s.hr.append(tag(block, "HeartRateBpm").flatMap { tag($0, "Value") }.flatMap { Double($0) })
        }
        let lapStart = all.range(of: "<Lap StartTime=\"").map { all[$0.upperBound...].prefix { $0 != "\"" } }
        guard let start = s.t.first ?? lapStart.flatMap({ AppleHealth.epoch(String($0)) }) else { return nil }
        s.start = start
        for i in s.t.indices.dropFirst() where s.t[i] - s.t[i - 1] > 10 {
            s.pauses.append([s.t[i - 1], s.t[i]])
        }

        var a = Activity()
        a.id = AppleHealth.idFormat.string(from: Date(timeIntervalSince1970: start))
        a.src = "smashrun"; a.sport = "run"
        a.env = s.lat.contains { $0 != nil } ? "outdoor" : "indoor"
        // the whole file's totals (several laps when there are)
        var dur = 0.0, dist = 0.0
        var laps = all
        while let l = laps.range(of: "<Lap ") {
            let lapRest = laps[l.upperBound...]
            if let v = tag(lapRest, "TotalTimeSeconds").flatMap({ Double($0) }) { dur += v }
            if let v = tag(lapRest, "DistanceMeters").flatMap({ Double($0) }) { dist += v }
            laps = lapRest
            if let e = laps.range(of: "</Lap>") { laps = laps[e.upperBound...] } else { break }
        }
        a.dur = dur.rounded(); a.dist = dist
        if let n = tag(all, "Notes") {
            let note = n.replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !note.isEmpty { a.name = note }
        }
        if !s.t.isEmpty { Strava.apply(s, to: &a) }
        a.start = AppleHealth.localTime(start, nil)
        return (a, start)
    }
}
