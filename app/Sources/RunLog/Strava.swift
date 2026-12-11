import Foundation

/// Importer for the Strava archive (strava.com → Settings → My Account → Request Your Archive): a folder or
/// zip with activities.csv and activities/*.fit.gz | *.fit | *.gpx | *.gpx.gz.
///
/// Strava's files are its own rebuild of what reached it (for an Apple Watch: what Health handed over), so
/// Health stays the source of truth. Strava fills what Health misses: see API.importStrava.
enum Strava {
    struct Item {
        var act: Activity                 // the Strava activity as a RunLog session (src "strava")
        var startEpoch: Double            // UTC
        var hasFile: Bool
    }
    struct Result { var items: [Item]; var skipped: [String: Int] }

    // MARK: archive

    /// The archive folder (with activities.csv); a zip is unzipped into a temporary folder.
    static func folder(_ url: URL) throws -> (URL, cleanup: () -> Void) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { throw AppError("\(url.path) does not exist.") }
        if isDir.boolValue {
            guard fm.fileExists(atPath: url.appendingPathComponent("activities.csv").path) else {
                throw AppError("\(url.lastPathComponent) is not a Strava archive (no activities.csv).")
            }
            return (url, {})
        }
        let tmp = fm.temporaryDirectory.appendingPathComponent("runlog-strava-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let r = try runCommand("/usr/bin/unzip", ["-q", "-o", url.path, "activities.csv", "activities/*", "-d", tmp.path])
        guard r.status == 0, fm.fileExists(atPath: tmp.appendingPathComponent("activities.csv").path) else {
            try? fm.removeItem(at: tmp)
            throw AppError("\(url.lastPathComponent) is not a Strava archive (no activities.csv).")
        }
        return (tmp, { try? fm.removeItem(at: tmp) })
    }

    static func isExport(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return isDir.boolValue ? FileManager.default.fileExists(atPath: url.appendingPathComponent("activities.csv").path) : url.pathExtension == "zip"
    }

    /// RFC 4180 CSV.
    static func csv(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false
        var it = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        while let c = pending ?? it.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    if let n = it.next() { if n == "\"" { field.unicodeScalars.append("\"") } else { quoted = false; pending = n } } else { quoted = false }
                } else { field.unicodeScalars.append(c) }
            } else if c == "\"" { quoted = true }
            else if c == "," { row.append(field); field = "" }
            else if c == "\n" { row.append(field); rows.append(row); row = []; field = "" }
            else if c != "\r" { field.unicodeScalars.append(c) }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows
    }

    /// activities.csv dates, UTC, in the account's language: "24 nov 2024, 07:39:54" or "Nov 24, 2024, 7:39:54 AM".
    static func csvDate(_ s: String) -> Double? {
        let months = ["gen": 1, "jan": 1, "feb": 2, "mar": 3, "apr": 4, "mag": 5, "may": 5, "giu": 6, "jun": 6, "lug": 7, "jul": 7,
                      "ago": 8, "aug": 8, "set": 9, "sep": 9, "ott": 10, "oct": 10, "nov": 11, "dic": 12, "dec": 12]
        let t = s.lowercased().replacingOccurrences(of: ",", with: " ").split(separator: " ").map(String.init)
        guard t.count >= 4 else { return nil }
        var day = 0, mon = 0, year = 0
        if let d = Int(t[0]), let m = months[String(t[1].prefix(3))] { day = d; mon = m }
        else if let m = months[String(t[0].prefix(3))], let d = Int(t[1]) { day = d; mon = m }
        else { return nil }
        guard let y = Int(t[2]) else { return nil }
        year = y
        let hms = t[3].split(separator: ":").compactMap { Int($0) }
        guard hms.count == 3 else { return nil }
        var h = hms[0]
        if t.count > 4 { if t[4] == "pm" && h < 12 { h += 12 }; if t[4] == "am" && h == 12 { h = 0 } }
        return Double(AppleHealth.days(year, mon, day) * 86400 + h * 3600 + hms[1] * 60 + hms[2])
    }

    // MARK: load

    static func load(_ root: URL, progress: ((String) -> Void)? = nil) throws -> Result {
        let text = try String(contentsOf: root.appendingPathComponent("activities.csv"), encoding: .utf8)
        let rows = csv(text)
        guard rows.count > 1 else { return Result(items: [], skipped: [:]) }
        // Strava's column order is fixed; the header is in the account's language.
        // 0 id, 1 date, 2 name, 3 type, 11 gear, 12 file name, 15 elapsed s, 16 moving s, 17 distance m
        let runTypes: Set<String> = ["run", "corsa", "trail run", "corsa su sentiero", "virtual run", "corsa virtuale"]
        let swimTypes: Set<String> = ["swim", "nuotata", "nuoto"]
        var items: [Item] = [], skipped: [String: Int] = [:]
        let lock = NSLock()
        let body = Array(rows.dropFirst()).filter { $0.count > 17 }
        DispatchQueue.concurrentPerform(iterations: body.count) { k in
            let r = body[k]
            let type = r[3].lowercased()
            let sport: String
            if runTypes.contains(type) { sport = "run" } else if swimTypes.contains(type) { sport = "swim" }
            else { lock.lock(); skipped[r[3], default: 0] += 1; lock.unlock(); return }
            var a = Activity()
            a.id = r[0]; a.src = "strava"; a.sport = sport
            a.name = r[2].isEmpty ? nil : r[2]
            a.gear = r[11].isEmpty ? nil : r[11]
            a.dist = Double(r[17]) ?? 0
            a.dur = (Double(r[16]) ?? Double(r[15]) ?? 0).rounded()
            var start = csvDate(r[1]) ?? 0
            var hasFile = false
            if !r[12].isEmpty, let data = read(root.appendingPathComponent(r[12])) {
                let f = r[12].lowercased()
                let s = f.contains(".fit") ? fit(data) : gpx(data)
                if let s, s.start > 0 {
                    hasFile = true
                    start = s.start
                    apply(s, to: &a)
                }
            }
            if sport == "swim" { a.env = a.hasTrack ? "open_water" : "pool" } else { a.env = "outdoor" }
            a.start = AppleHealth.localTime(start, nil)
            lock.lock(); items.append(Item(act: a, startEpoch: start, hasFile: hasFile)); lock.unlock()
        }
        items.sort { $0.startEpoch < $1.startEpoch }
        progress?("Read \(items.count) Strava runs and swims")
        return Result(items: items, skipped: skipped)
    }

    static func read(_ url: URL) -> Data? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return url.pathExtension.lowercased() == "gz" ? gunzip(d) : d
    }

    /// gzip = header + raw DEFLATE + trailer; Foundation's .zlib algorithm is raw DEFLATE.
    static func gunzip(_ d: Data) -> Data? {
        let b = [UInt8](d)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var p = 10
        if flags & 4 != 0 { p += 2 + Int(b[p]) + Int(b[p + 1]) << 8 }
        if flags & 8 != 0 { while p < b.count && b[p] != 0 { p += 1 }; p += 1 }
        if flags & 16 != 0 { while p < b.count && b[p] != 0 { p += 1 }; p += 1 }
        if flags & 2 != 0 { p += 2 }
        guard p < b.count - 8 else { return nil }
        return try? (Data(b[p..<(b.count - 8)]) as NSData).decompressed(using: .zlib) as Data
    }

    // MARK: streams

    /// What a file holds: samples with absolute times (seconds), GPS optional; pauses from the timer events.
    struct Stream {
        var start = 0.0
        var t: [Double] = [], d: [Double?] = [], lat: [Double?] = [], lon: [Double?] = [], ele: [Double?] = [], hr: [Double?] = []
        var pauses: [[Double]] = []
        var poolLength: Double?
        var sport: Int?
    }

    /// Samples into the activity: distance from the file when it has it, else along the GPS.
    static func apply(_ s: Stream, to a: inout Activity) {
        a.t0 = s.start
        let paused = s.pauses
        // Distance: Strava's FIT interleaves GPS records (no distance) with sensor records (the Watch's distance,
        // no GPS). With a distance series, a GPS-only record gets the distance interpolated in time between its
        // neighbours (two series mixed would zigzag); without one (GPX), distance runs along the GPS.
        let withD = s.t.indices.filter { s.d[$0] != nil }
        var dist = [Double?](repeating: nil, count: s.t.count)
        if withD.count * 4 > s.t.count {
            var k = 0
            for i in s.t.indices {
                if let v = s.d[i] { dist[i] = v; continue }
                while k + 1 < withD.count && s.t[withD[k + 1]] < s.t[i] { k += 1 }
                let j0 = withD[k]
                guard s.t[j0] <= s.t[i], k + 1 < withD.count else { continue }
                let j1 = withD[k + 1], span = s.t[j1] - s.t[j0]
                guard span > 0, span <= 30 else { continue }
                dist[i] = s.d[j0]! + (s.d[j1]! - s.d[j0]!) * (s.t[i] - s.t[j0]) / span
            }
        } else {
            var cum = 0.0, last: Int?
            for i in s.t.indices {
                guard let la = s.lat[i], let lo = s.lon[i] else { continue }
                if let l = last { cum += Analysis.haversine(s.lat[l]!, s.lon[l]!, la, lo) }
                last = i; dist[i] = cum
            }
        }
        for i in s.t.indices {
            guard let dv = dist[i] else { continue }
            let w = s.t[i] - s.start
            if let lw = a.wall.last, w <= lw { continue }
            if let ld = a.d.last, dv < ld { continue }
            let p = paused.reduce(0.0) { $0 + max(0, min(s.t[i], $1[1]) - $1[0]) }
            a.wall.append(w); a.moving.append(max(0, w - p)); a.d.append(dv)
            a.lat.append(s.lat[i] ?? .nan); a.lon.append(s.lon[i] ?? .nan); a.ele.append(s.ele[i])
        }
        for i in s.t.indices { if let h = s.hr[i], h > 0 { a.hrT.append(((s.t[i] - s.start) * 10).rounded() / 10); a.hrV.append(h) } }
        if !a.hrV.isEmpty {
            let avg: Double = a.hrV.reduce(0, +) / Double(a.hrV.count)
            a.hr = [Int(avg.rounded()), Int(a.hrV.max() ?? 0)]
        }
        a.pauses = paused.map { [(($0[0] - s.start) * 10).rounded() / 10, (($0[1] - s.start) * 10).rounded() / 10] }
        if a.dist == 0, let l = a.d.last { a.dist = l }
        a.pool = s.poolLength
    }

    /// Strava GPX: one element per line, a point spans several lines.
    static func gpx(_ data: Data) -> Stream? {
        let text = String(decoding: data, as: UTF8.self)
        var s = Stream()
        var rest = text[...]
        func tag(_ block: Substring, _ name: String) -> Substring? {
            guard let a = block.range(of: "<\(name)>"), let b = block.range(of: "</\(name)>", range: a.upperBound..<block.endIndex) else { return nil }
            return block[a.upperBound..<b.lowerBound]
        }
        func attr(_ block: Substring, _ name: String) -> Double? {
            guard let a = block.range(of: " \(name)=\"") else { return nil }
            guard let e = block[a.upperBound...].firstIndex(of: "\"") else { return nil }
            return Double(block[a.upperBound..<e])
        }
        while let a = rest.range(of: "<trkpt") {
            guard let b = rest.range(of: "</trkpt>", range: a.upperBound..<rest.endIndex) else { break }
            let block = rest[a.lowerBound..<b.upperBound]
            rest = rest[b.upperBound...]
            guard let la = attr(block, "lat"), let lo = attr(block, "lon"), let ts = tag(block, "time"), let t = AppleHealth.epoch(String(ts)) else { continue }
            s.t.append(t); s.lat.append(la); s.lon.append(lo); s.d.append(nil)
            s.ele.append(tag(block, "ele").flatMap { Double($0) })
            s.hr.append(tag(block, "gpxtpx:hr").flatMap { Double($0) })
        }
        guard let first = s.t.first else { return nil }
        // a GPX without real times (every point the same second) is no use here
        if Set(s.t).count * 2 < s.t.count { return nil }
        s.start = first
        return s
    }

    // MARK: FIT

    /// FIT messages as [field number: value] (integers only; arrays and strings are skipped).
    static func fitMessages(_ data: Data) -> [(num: Int, f: [Int: Int64])] {
        let b = [UInt8](data)
        guard b.count > 14 else { return [] }
        let hs = Int(b[0])
        let size = Int(b[4]) | Int(b[5]) << 8 | Int(b[6]) << 16 | Int(b[7]) << 24
        var p = hs
        let end = min(b.count, hs + size)
        struct Def { var num: Int; var big: Bool; var fields: [(Int, Int, UInt8)]; var dev: Int }
        var defs: [Int: Def] = [:]
        var lastTs: Int64 = 0
        var out: [(Int, [Int: Int64])] = []
        func uint(_ at: Int, _ n: Int, _ big: Bool) -> UInt64 {
            var v: UInt64 = 0
            for k in 0..<n { v |= UInt64(b[at + (big ? n - 1 - k : k)]) << (8 * UInt64(k)) }
            return v
        }
        while p < end {
            let h = b[p]; p += 1
            var lt: Int, ts: Int64? = nil
            if h & 0x80 != 0 {
                lt = Int((h >> 5) & 3)
                let off = Int64(h & 0x1f)
                var t = (lastTs & ~0x1f) + off
                if off < (lastTs & 0x1f) { t += 0x20 }
                lastTs = t; ts = t
            } else if h & 0x40 != 0 {
                lt = Int(h & 0xf)
                guard p + 5 <= end else { break }
                let big = b[p + 1] == 1
                let num = Int(uint(p + 2, 2, big))
                let nf = Int(b[p + 4]); p += 5
                guard p + 3 * nf <= end else { break }
                let fields: [(Int, Int, UInt8)] = (0..<nf).map { (k: Int) -> (Int, Int, UInt8) in let q = p + 3 * k; return (Int(b[q]), Int(b[q + 1]), b[q + 2]) }
                p += 3 * nf
                var dev = 0
                if h & 0x20 != 0 {
                    let nd = Int(b[p]); p += 1
                    for k in 0..<nd { dev += Int(b[p + 3 * k + 1]) }
                    p += 3 * nd
                }
                defs[lt] = Def(num: num, big: big, fields: fields, dev: dev)
                continue
            } else {
                lt = Int(h & 0xf)
            }
            guard let d = defs[lt] else { break }
            var msg: [Int: Int64] = [:]
            for (fnum, sz, bt) in d.fields {
                guard p + sz <= end else { p = end; break }
                let base = bt & 0x1f
                let typeSize: Int
                switch base { case 0, 1, 2, 10, 13: typeSize = 1; case 3, 4, 11: typeSize = 2; case 5, 6, 8, 12: typeSize = 4; case 9, 14, 15, 16: typeSize = 8; default: typeSize = 0 }
                if typeSize == sz && base != 8 && base != 9 && base != 13 {
                    let u = uint(p, sz, d.big)
                    let invalid: UInt64 = [1: 0x7f, 3: 0x7fff, 5: 0x7fffffff, 14: 0x7fffffffffffffff][base]
                        ?? ([10, 11, 12, 16].contains(base) ? 0 : (sz == 8 ? UInt64.max : (UInt64(1) << (8 * UInt64(sz))) - 1))
                    if u != invalid {
                        if [1, 3, 5, 14].contains(base) {
                            let shift = UInt64(64 - 8 * sz)
                            msg[fnum] = Int64(bitPattern: u << shift) >> Int64(shift)
                        } else { msg[fnum] = Int64(bitPattern: u) }
                    }
                }
                p += sz
            }
            p += d.dev
            if let t = msg[253] { lastTs = t } else if let ts { msg[253] = ts }
            out.append((d.num, msg))
        }
        return out
    }

    static let fitEpoch = 631065600.0     // 1989-12-31 00:00 UTC

    static func fit(_ data: Data) -> Stream? {
        let msgs = fitMessages(data)
        var s = Stream()
        var stopAt: Double?
        for (num, m) in msgs {
            switch num {
            case 20:   // record
                guard let ts = m[253] else { continue }
                s.t.append(Double(ts) + fitEpoch)
                if let la = m[0], let lo = m[1], la != 0 || lo != 0 {
                    s.lat.append(Double(la) * 180 / 2147483648); s.lon.append(Double(lo) * 180 / 2147483648)
                } else { s.lat.append(nil); s.lon.append(nil) }
                s.d.append(m[5].map { Double($0) / 100 })
                let alt = m[78] ?? m[2]
                s.ele.append(alt.map { (Double($0) / 5 - 500) * 10 / 10 })
                s.hr.append(m[3].map(Double.init))
            case 21:   // event: timer stop / start
                guard m[0] == 0, let ts = m[253] else { continue }
                let t = Double(ts) + fitEpoch
                if m[1] == 1 || m[1] == 4 { if stopAt == nil { stopAt = t } }
                else if m[1] == 0, let st = stopAt { if t > st { s.pauses.append([st, t]) }; stopAt = nil }
            case 18:   // session
                if let st = m[2] { s.start = Double(st) + fitEpoch }
                if let sp = m[5] { s.sport = Int(sp) }
                if let pl = m[44], pl > 0 { s.poolLength = Double(pl) / 100 }
            default: break
            }
        }
        guard !s.t.isEmpty else { return nil }
        // samples in time order
        let order = s.t.indices.sorted { s.t[$0] < s.t[$1] }
        s.t = order.map { s.t[$0] }; s.d = order.map { s.d[$0] }; s.lat = order.map { s.lat[$0] }
        s.lon = order.map { s.lon[$0] }; s.ele = order.map { s.ele[$0] }; s.hr = order.map { s.hr[$0] }
        if s.start == 0 { s.start = s.t[0] }
        return s
    }
}
