import Foundation

/// Source-independent analysis. Every importer stores samples (wall time, device moving time, distance,
/// position); everything here works from those.
enum Analysis {
    /// Bump when results change, so cached results are recomputed.
    static let version = 17

    static let runDistances: [(key: String, m: Double)] = [
        ("400m", 400), ("800m", 800), ("1K", 1000), ("1600m", 1600), ("3K", 3000),
        ("5K", 5000), ("10K", 10000), ("Half", 21097.5), ("Marathon", 42195),
    ]
    static let swimDistances: [(key: String, m: Double)] = [
        ("50m", 50), ("100m", 100), ("200m", 200), ("400m", 400), ("800m", 800), ("1500m", 1500),
    ]
    static let maxRunSpeed = 7.0     // m/s over a whole best-effort window
    static let maxSwimSpeed = 2.0    // m/s (50 m in 25 s): faster means a miscounted length
    static let maxStepSpeed = 6.5    // m/s between two GPS points; faster = glitch or vehicle…
    static let glitchMin = 25.0      // …except a 1-second step shorter than this (m): 1 Hz jitter
    static let standardReps: [Double] = [100, 150, 200, 250, 300, 400, 500, 600, 800, 1000, 1200,
                                         1500, 1600, 2000, 2500, 3000, 4000, 5000]

    // MARK: stream

    /// Moving time t and distance d per sample. `breaks`: sample indices where a glitch was dropped.
    struct Stream { var t: [Double] = []; var d: [Double] = []; var breaks: Set<Int> = [] }

    /// Time comes from the wall clock; a gap longer than `pauseGap` counts as a pause when the device's moving
    /// time (or, without one, the distance) says so. Device moving time alone is not trusted: Runtastic's runs
    /// backwards or freezes in some recordings. A step faster than maxStepSpeed is a glitch: its distance is
    /// dropped and no best effort may span it.
    static func clean(_ a: Activity, pauseGap: Double = 15) -> Stream {
        var s = Stream()
        let n = a.wall.count
        guard n > 0 else { return s }
        s.t.reserveCapacity(n); s.d.reserveCapacity(n)
        s.t.append(0); s.d.append(0)
        var t = 0.0, d = 0.0
        for i in 1..<n {
            let wdt = a.wall[i] - a.wall[i - 1]
            var dd = max(0, a.d[i] - a.d[i - 1])
            var dt: Double
            if wdt > pauseGap {
                if let m1 = a.moving[i], let m0 = a.moving[i - 1] {
                    let mdt = m1 - m0
                    dt = mdt < 0.5 * wdt ? min(wdt, max(0, mdt)) : wdt
                } else {
                    dt = dd / wdt < 0.5 ? 0 : wdt
                }
            } else {
                dt = max(0, wdt)
            }
            // 1 Hz tracks (Apple Watch) jitter by a few metres in a second: noise absorbed by the window checks,
            // not a jump to cut the run at. Sparser tracks (Runtastic) keep the strict rule.
            let jitter = wdt <= 3 && dd <= glitchMin
            if dd > 0 && !jitter && (dt <= 0 || dd / dt > maxStepSpeed) { s.breaks.insert(i); dd = 0 }
            t += dt; d += dd
            s.t.append(t); s.d.append(d)
        }
        return s
    }

    // MARK: best efforts

    /// Fastest time over each distance anywhere in the activity: [key: [seconds, start_m, end_m]].
    /// Two-pointer sweep with the start interpolated so the window is exactly D; never across a glitch.
    static func bestEfforts(_ s: Stream, distances: [(key: String, m: Double)] = runDistances) -> [String: [Double]] {
        var cuts = [0] + s.breaks.sorted() + [s.d.count]
        cuts = Array(Set(cuts)).sorted()
        var out: [String: [Double]] = [:]
        for c in 0..<(cuts.count - 1) {
            let lo = cuts[c], hi = cuts[c + 1]
            guard hi - lo >= 2 else { continue }
            for (key, D) in distances where s.d[hi - 1] - s.d[lo] >= D {
                var best: [Double]?
                var i = lo
                for j in (lo + 1)..<hi {
                    while i + 1 < j && s.d[j] - s.d[i + 1] >= D { i += 1 }
                    if s.d[j] - s.d[i] < D { continue }
                    let target = s.d[j] - D
                    let seg = s.d[i + 1] - s.d[i]
                    let f = seg > 0 ? (target - s.d[i]) / seg : 0
                    let ts = s.t[i] + f * (s.t[i + 1] - s.t[i])
                    let secs = s.t[j] - ts
                    if secs <= 0 || D / secs > maxRunSpeed { continue }
                    if best == nil || secs < best![0] { best = [(secs * 10).rounded() / 10, target.rounded(), s.d[j].rounded()] }
                }
                if let b = best, out[key] == nil || b[0] < out[key]![0] { out[key] = b }
            }
        }
        return out
    }

    /// Pool swims: best time over k consecutive lengths, timed from the start of the first length to the end of
    /// the last (a rest in between counts): [key: [seconds, start_m, end_m]]. laps: [start_s, seconds, …].
    static func swimBestEfforts(laps: [[Double]], pool: Double) -> [String: [Double]] {
        var out: [String: [Double]] = [:]
        // older watchOS wrote lengths without durations: no times to trust
        guard pool > 0, !laps.contains(where: { $0[1] <= 0 }) else { return out }
        for (key, D) in swimDistances {
            let k = Int((D / pool).rounded())
            guard k > 0, Double(k) * pool == D, laps.count >= k else { continue }
            var best = Double.infinity, at = 0
            for i in 0...(laps.count - k) {
                let t = laps[i + k - 1][0] + laps[i + k - 1][1] - laps[i][0]
                if t > 0 && t < best && D / t <= maxSwimSpeed { best = t; at = i }
            }
            if best.isFinite { out[key] = [(best * 10).rounded() / 10, Double(at) * pool, Double(at + k) * pool] }
        }
        return out
    }

    // MARK: Watch events

    /// Seconds between two wall times (since t0) minus the pauses in between.
    static func movingSeconds(_ a: Activity, _ from: Double, _ to: Double) -> Double {
        var t = to - from
        for p in a.pauses { t -= max(0, min(to, p[1]) - max(from, p[0])) }
        return max(0, t)
    }

    /// The Watch's own km splits: the chain of Segment events (each starts where the previous ends) with one
    /// segment per km. The Workout app also writes a mile chain, told apart by its count. [[end_m, seconds]].
    static func watchSplits(_ a: Activity) -> [[Double]]? {
        guard a.sport == "run", a.segments.count >= 2, a.dist > 0 else { return nil }
        var chains: [[[Double]]] = []
        for seg in a.segments {
            if let i = chains.firstIndex(where: { abs($0.last![0] + $0.last![1] - seg[0]) < 3 }) { chains[i].append(seg) } else { chains.append([seg]) }
        }
        let want = Int((a.dist / 1000).rounded(.up))
        guard let c = chains.filter({ abs($0.count - want) <= 1 }).max(by: { $0.count < $1.count }), c.count >= 2 else { return nil }
        return c.enumerated().map { i, seg in
            // each segment is one km; only a last segment past the last whole km is the partial rest
            // (the Watch does not always write that one)
            let end = min(a.dist, Double(i + 1) * 1000)
            return [end.rounded(), (movingSeconds(a, seg[0], seg[0] + seg[1]) * 10).rounded() / 10]
        }.filter { $0[1] > 0 }
    }

    /// Which sessions get personal bests at all: outdoor runs and pool swims (indoor and typed-in runs and
    /// open-water swims count toward total distance only).
    static func countsForBests(_ a: Activity) -> Bool {
        a.sport == "run" ? a.env == "outdoor" && !a.manual : a.env == "pool"
    }

    /// Bounds from the Watch's km splits: a km split is an exact 1K; inside a km the pace is taken as even, so
    /// shorter distances get the fastest km's pace and longer ones the fastest run of whole kms — each an upper
    /// bound for the true fastest stretch.
    static func watchSplitEfforts(_ a: Activity) -> [String: [Double]] {
        guard a.sport == "run", countsForBests(a), let sp = watchSplits(a), sp.count >= 2 else { return [:] }
        var s = Stream(t: [0], d: [0])
        for x in sp { s.t.append(s.t.last! + x[1]); s.d.append(x[0]) }
        return bestEfforts(s)
    }

    /// Bounds from the session's average pace, for every distance up to its length: the fastest stretch inside
    /// a session is never slower than the session's average (rests included).
    static func wholeRunEfforts(_ a: Activity) -> [String: [Double]] {
        guard countsForBests(a), a.dist > 0, a.dur > 0 else { return [:] }
        var out: [String: [Double]] = [:]
        let (list, cap) = a.sport == "run" ? (runDistances, maxRunSpeed) : (swimDistances, maxSwimSpeed)
        for (key, D) in list where D <= a.dist {
            let t = a.dur * D / a.dist
            if D / t <= cap { out[key] = [(t * 10).rounded() / 10, 0, D] }
        }
        return out
    }

    /// The segments you marked on the Watch (double tap): from the start to the first marker, between markers,
    /// and from the last to the end. [[start_m, end_m, seconds]]; distances from the GPS track.
    static func userSegments(_ a: Activity, _ s: Stream) -> [[Double]]? {
        guard !a.markers.isEmpty, a.hasTrack, let last = a.wall.last else { return nil }
        func distAt(_ t: Double) -> Double {
            var lo = 0, hi = a.wall.count - 1
            if t <= a.wall[0] { return 0 }
            if t >= last { return s.d[hi] }
            while hi - lo > 1 { let m = (lo + hi) / 2; if a.wall[m] <= t { lo = m } else { hi = m } }
            let f = (t - a.wall[lo]) / max(1e-9, a.wall[hi] - a.wall[lo])
            return s.d[lo] + f * (s.d[hi] - s.d[lo])
        }
        let bounds = [0.0] + a.markers.filter { $0 > 0 && $0 < last } + [last]
        let out = (0..<(bounds.count - 1)).map { i -> [Double] in
            [distAt(bounds[i]).rounded(), distAt(bounds[i + 1]).rounded(), (movingSeconds(a, bounds[i], bounds[i + 1]) * 10).rounded() / 10]
        }.filter { $0[2] >= 1 }
        return out.count > 1 ? out : nil
    }

    // MARK: resampling and pace

    /// Distance at every whole second of moving time.
    static func resample(_ s: Stream) -> [Double] {
        guard let tmax = s.t.last, s.t.count > 1 else { return s.d }
        var out: [Double] = []
        out.reserveCapacity(Int(tmax) + 1)
        var j = 0
        for sec in 0...Int(tmax) {
            let x = Double(sec)
            while j + 1 < s.t.count && s.t[j + 1] < x { j += 1 }
            if j + 1 >= s.t.count { out.append(s.d.last!); continue }
            let (t0, t1) = (s.t[j], s.t[j + 1])
            let f = t1 > t0 ? min(1, max(0, (x - t0) / (t1 - t0))) : 0
            out.append(s.d[j] + f * (s.d[j + 1] - s.d[j]))
        }
        return out
    }

    /// Speed (m/s) at every second, averaged over ±h seconds.
    static func smoothSpeed(_ D: [Double], h: Int) -> [Double] {
        let n = D.count
        return (0..<n).map { k in
            let a = max(0, k - h), b = min(n - 1, k + h)
            return b > a ? (D[b] - D[a]) / Double(b - a) : 0
        }
    }

    static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        guard !s.isEmpty else { return 0 }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    // MARK: intervals

    struct Intervals: Codable {
        var label: String
        var reps: [[Double]]        // [start_m, end_m, seconds, rep length (snapped, m)]
        var recS: Double?           // median recovery between reps, seconds
        var contrast: Double        // rep speed / jog speed
        var fromSegs: Bool?         // reps are the segments you marked on the Watch
    }

    /// Reps grouped by length (±tolerance) and labelled "4 × 400 m + 3 × 1 km"; each rep gets its group's
    /// snapped length as a 4th value. Groups shorter than `minGroup` are left out (counted as other surges).
    static func groupReps(_ rows: [[Double]], tolerance: Double, minGroup: Int) -> (label: String, kept: [[Double]])? {
        var groups: [(med: Double, reps: [[Double]])] = []
        for r in rows.sorted(by: { ($0[1] - $0[0]) < ($1[1] - $1[0]) }) {
            let dist = r[1] - r[0]
            if let g = groups.last, abs(dist - g.med) / g.med <= tolerance {
                groups[groups.count - 1].reps.append(r)
                groups[groups.count - 1].med = median(groups[groups.count - 1].reps.map { $0[1] - $0[0] })
            } else {
                groups.append((dist, [r]))
            }
        }
        let main = groups.filter { $0.reps.count >= minGroup }
        guard !main.isEmpty else { return nil }
        // groups that snap to the same length are one (6 × ~200 m + 6 × 200 m is 12 × 200 m)
        var snapped: [(m: Double, exact: Bool, reps: [[Double]])] = []
        for g in main {
            let (m, exact) = snapRep(g.med)
            if let i = snapped.firstIndex(where: { $0.m == m }) { snapped[i].reps += g.reps; snapped[i].exact = snapped[i].exact || exact }
            else { snapped.append((m, exact, g.reps)) }
        }
        var parts: [String] = [], kept: [[Double]] = []
        for g in snapped.sorted(by: { ($0.reps.map { $0[0] }.min() ?? 0) < ($1.reps.map { $0[0] }.min() ?? 0) }) {
            parts.append((g.reps.count > 1 ? "\(g.reps.count) × " : "") + "\(g.exact ? "" : "~")\(fmtDist(g.m))")
            kept += g.reps.map { [$0[0], $0[1], $0[2], g.m] }
        }
        kept.sort { $0[0] < $1[0] }
        let others = rows.count - kept.count
        if others > 0 { parts.append("\(others) other surge\(others > 1 ? "s" : "")") }
        return (parts.joined(separator: " + "), kept)
    }

    /// Reps from the segments you marked on the Watch (exact boundaries, when you mark each rep and recovery):
    /// segments split fast/slow at Otsu's threshold on their speeds, neighbouring fast ones joined (a marker in
    /// the middle of a rep). Accepted with ≥ 3 fast blocks, none first or last, ≥ 20 % faster than the
    /// recoveries. Every rep is kept: a ladder (1200-1000-800-…) is a session too.
    static func segmentIntervals(_ segs: [[Double]], minContrast: Double = 1.2, minReps: Int = 3) -> Intervals? {
        let segs = segs.filter { $0[1] > $0[0] && $0[2] > 0 }
        guard segs.count >= 2 * minReps + 1 else { return nil }
        let speed = segs.map { ($0[1] - $0[0]) / $0[2] }
        guard let thr = otsu(speed) else { return nil }
        var blocks: [[Double]] = [], slow: [Double] = [], recs: [Double] = []
        var prevFast = false
        for (i, sg) in segs.enumerated() {
            let fast = speed[i] > thr
            if fast {
                if prevFast { blocks[blocks.count - 1][1] = sg[1]; blocks[blocks.count - 1][2] += sg[2] } else { blocks.append(sg) }
            } else {
                slow.append(speed[i])
                if i > 0 && i < segs.count - 1 && !blocks.isEmpty { recs.append(sg[2]) }
            }
            prevFast = fast
        }
        guard blocks.count >= minReps, !slow.isEmpty, speed[0] <= thr, speed[segs.count - 1] <= thr else { return nil }
        let fastSpeed = median(blocks.map { ($0[1] - $0[0]) / $0[2] })
        let contrast = fastSpeed / median(slow)
        guard contrast >= minContrast, let (label, kept) = groupReps(blocks, tolerance: 0.1, minGroup: 1) else { return nil }
        return Intervals(label: label, reps: kept, recS: recs.isEmpty ? nil : median(recs).rounded(),
                         contrast: (contrast * 100).rounded() / 100, fromSegs: true)
    }

    static func otsu(_ v: [Double], bins: Int = 60) -> Double? {
        guard let lo = v.min(), let hi = v.max(), hi - lo > 1e-6 else { return nil }
        let w = (hi - lo) / Double(bins)
        var hist = [Int](repeating: 0, count: bins)
        for x in v { hist[min(bins - 1, Int((x - lo) / w))] += 1 }
        let total = Double(v.count)
        let sumAll = hist.enumerated().reduce(0.0) { $0 + (Double($1.offset) + 0.5) * Double($1.element) }
        var best = -1.0, thr: Double?, wb = 0.0, sb = 0.0
        for i in 0..<bins {
            wb += Double(hist[i])
            if wb == 0 || wb == total { continue }
            sb += (Double(i) + 0.5) * Double(hist[i])
            let mb = sb / wb, mf = (sumAll - sb) / (total - wb)
            let between = wb * (total - wb) * (mb - mf) * (mb - mf)
            if between > best { best = between; thr = lo + Double(i + 1) * w }
        }
        return thr
    }

    static func snapRep(_ dist: Double) -> (Double, Bool) {
        let near = standardReps.min { abs($0 - dist) < abs($1 - dist) }!
        if abs(near - dist) / near <= 0.10 { return (near, true) }
        return ((dist / 50).rounded() * 50, false)
    }

    static func fmtDist(_ m: Double) -> String {
        m >= 1000 && m.truncatingRemainder(dividingBy: 100) == 0 ? "\(num(m / 1000, 1)) km" : "\(num(m, 0)) m"
    }

    /// Fuzzy interval detection from the pace profile alone:
    /// 1. speed smoothed over ±8 s of moving time;
    /// 2. fast/slow split with Otsu's threshold on *running* speeds (walk breaks and stops, below 65 % of the
    ///    median, left out: otherwise a steady run with walk breaks looks like intervals);
    /// 3. fast blocks merged across dips ≤ 10 s, kept if ≥ 40 s;
    /// 4. accepted when reps are ≥ 20 % faster than the jog between them, take ≤ 55 % of the run, and at least
    ///    3 reps share a length within ±15 % (snapped to standard rep lengths).
    static func intervals(_ s: Stream, halfWindow: Int = 8, minRepS: Int = 40, mergeGapS: Int = 10,
                          minContrast: Double = 1.2, maxFastShare: Double = 0.55, tolerance: Double = 0.15,
                          minReps: Int = 3) -> Intervals? {
        guard s.t.count >= 10, (s.t.last ?? 0) >= 300 else { return nil }
        let D = resample(s)
        let n = D.count
        let speed = smoothSpeed(D, h: halfWindow)
        let moving = speed.filter { $0 > 0.8 }
        guard moving.count >= 120 else { return nil }
        let walk = 0.65 * median(moving)
        let running = moving.filter { $0 >= walk }
        guard let thr = otsu(running) else { return nil }

        var blocks: [(Int, Int)] = []
        var start: Int?
        for k in 0...n {
            let v = k < n ? speed[k] : 0
            if v > thr && start == nil { start = k }
            else if v <= thr, let st = start { blocks.append((st, k)); start = nil }
        }
        var merged: [(Int, Int)] = []
        for b in blocks {
            if let last = merged.last, b.0 - last.1 <= mergeGapS { merged[merged.count - 1].1 = b.1 } else { merged.append(b) }
        }
        let reps = merged.filter { $0.1 - $0.0 >= minRepS }
        guard reps.count >= minReps else { return nil }

        var inRep = [Bool](repeating: false, count: n)
        var fast: [Double] = []
        for (a, b) in reps { for k in a..<b { inRep[k] = true; fast.append(speed[k]) } }
        let slow = (0..<n).filter { !inRep[$0] && speed[$0] >= walk }.map { speed[$0] }
        guard !slow.isEmpty else { return nil }
        let contrast = median(fast) / median(slow)
        guard contrast >= minContrast, Double(fast.count) / Double(running.count) <= maxFastShare else { return nil }

        let rows = reps.map { [D[$0.0].rounded(), D[min($0.1, n - 1)].rounded(), Double($0.1 - $0.0)] }
        guard let (label, kept) = groupReps(rows, tolerance: tolerance, minGroup: minReps) else { return nil }
        let rec = (0..<(reps.count - 1)).map { Double(reps[$0 + 1].0 - reps[$0].1) }
        return Intervals(label: label, reps: kept,
                         recS: rec.isEmpty ? nil : median(rec).rounded(), contrast: (contrast * 100).rounded() / 100)
    }

    // MARK: progressions

    struct Progression: Codable {
        var label: String
        var startM: Double, peakM: Double, endM: Double   // ramp from start to peak, then (maybe) easing off
        var fromS: Double, toS: Double                    // fitted pace at the start and at the peak, s/km
        var r2: Double                                    // how straight the ramp is
    }

    /// A run whose pace builds steadily and then (maybe) eases off: a triangle in the speed profile.
    /// Speed per distance bin (~1/40 of the run, ≥ 200 m), median of 3 to drop traffic-light stops; then the
    /// best two-line fit (rise to an apex, fall after it). Accepted when the rise covers ≥ 50 % and ≥ 3 km, is
    /// straight (R² ≥ 0.6, ranks ρ ≥ 0.75), fits better than a step (an easy start then steady), keeps building
    /// through each quarter (the last ≥ 13 % faster than the first), gains ≥ 12 % of speed, ends at the run's fastest stretch, and what follows is a
    /// cool-down (short, or getting slower).
    static func progression(_ s: Stream, minRise: Double = 0.12, minR2: Double = 0.6, minRho: Double = 0.75) -> Progression? {
        guard let total = s.d.last, total >= 4000, (s.t.last ?? 0) > 0 else { return nil }
        let D = resample(s)
        let L = max(200, total / 40)
        let n = Int(total / L)
        guard n >= 12 else { return nil }
        // time at each bin edge (seconds are D's indices)
        var edges: [Double] = [0], j = 0
        for b in 1...n {
            let x = Double(b) * L
            while j + 1 < D.count && D[j + 1] < x { j += 1 }
            guard j + 1 < D.count else { return nil }
            let f = D[j + 1] > D[j] ? (x - D[j]) / (D[j + 1] - D[j]) : 0
            edges.append(Double(j) + f)
        }
        let raw = (0..<n).map { L / max(1, edges[$0 + 1] - edges[$0]) }
        let v = (0..<n).map { i in median(Array(raw[max(0, i - 1)...min(n - 1, i + 1)])) }

        func fit(_ lo: Int, _ hi: Int) -> (a: Double, b: Double, sse: Double, r2: Double) {   // v ≈ a + b·i on lo...hi
            let xs = (lo...hi).map(Double.init), ys = Array(v[lo...hi]), m = Double(xs.count)
            let mx = xs.reduce(0, +) / m, my = ys.reduce(0, +) / m
            var sxy = 0.0, sxx = 0.0, syy = 0.0
            for k in xs.indices { sxy += (xs[k] - mx) * (ys[k] - my); sxx += (xs[k] - mx) * (xs[k] - mx); syy += (ys[k] - my) * (ys[k] - my) }
            let b = sxx > 0 ? sxy / sxx : 0, a = my - b * mx
            let sse = max(0, syy - b * sxy)
            return (a, b, sse, syy > 0 ? 1 - sse / syy : 0)
        }
        var best: (p: Int, sse: Double)?
        for p in Int((Double(n) * 0.5).rounded(.up))..<n {
            var sse = fit(0, p).sse
            if p < n - 1 { sse += fit(p, n - 1).sse }
            if best == nil || sse < best!.sse { best = (p, sse) }
        }
        guard let p = best?.p else { return nil }
        let up = fit(0, p)
        let v0 = up.a, vp = up.a + up.b * Double(p)
        guard v0 > 0.8, up.b > 0, vp / v0 - 1 >= minRise, up.r2 >= minR2, Double(p + 1) * L >= 3000 else { return nil }
        // Spearman's ρ of the rise
        func ranks(_ x: [Double]) -> [Double] {
            let o = x.indices.sorted { x[$0] < x[$1] }
            var r = [Double](repeating: 0, count: x.count)
            for (k, i) in o.enumerated() { r[i] = Double(k) }
            return r
        }
        let rv = ranks(Array(v[0...p])), m = Double(p + 1)
        let rho = 1 - 6 * zip(rv, (0...p).map(Double.init)).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) } / (m * (m * m - 1))
        guard rho >= minRho else { return nil }
        // a ramp, not a step (an easy start, then steady or a tempo block): the line fits the rise better than
        // any two levels, and the speed keeps building through each quarter of it
        let rise = Array(v[0...p])
        var stepSSE = Double.infinity
        for c in 1..<rise.count {
            let l = Array(rise[..<c]), r = Array(rise[c...])
            let ml = l.reduce(0, +) / Double(l.count), mr = r.reduce(0, +) / Double(r.count)
            stepSSE = min(stepSSE, l.reduce(0) { $0 + ($1 - ml) * ($1 - ml) } + r.reduce(0) { $0 + ($1 - mr) * ($1 - mr) })
        }
        guard up.sse < stepSSE else { return nil }
        let q = (0..<4).map { k -> Double in
            let part = rise[(k * rise.count / 4)..<((k + 1) * rise.count / 4)]
            return part.reduce(0, +) / Double(part.count)
        }
        guard q[3] / q[0] - 1 >= 0.13, (1..<4).allSatisfy({ q[$0] - q[$0 - 1] >= 0.1 * (q[3] - q[0]) }) else { return nil }
        // the peak is the fastest stretch of the run
        let top = v[max(0, p - 1)...p].reduce(0, +) / Double(min(2, p + 1))
        guard top >= v.sorted()[Int(Double(n - 1) * 0.85)] else { return nil }
        // after the peak: a cool-down, not more running at the same speed
        let tail = n - 1 - p
        if tail >= 3 && Double(tail) / Double(n) > 0.2 {
            let down = fit(p, n - 1)
            guard down.b < 0, (down.a + down.b * Double(n - 1)) < vp * 0.92 else { return nil }
        }
        let fromS = 1000 / v0, toS = 1000 / vp
        func pace(_ x: Double) -> String { let t = Int(x.rounded()); return "\(t / 60):" + String(format: "%02d", t % 60) }
        return Progression(label: "Progression \(pace(fromS)) → \(pace(toS)) /km", startM: 0, peakM: (Double(p + 1) * L).rounded(),
                           endM: total.rounded(), fromS: fromS.rounded(), toS: toS.rounded(), r2: (up.r2 * 100).rounded() / 100)
    }

    // MARK: geometry

    static func haversine(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6371000.0, p1 = lat1 * .pi / 180, p2 = lat2 * .pi / 180
        let dp = p2 - p1, dl = (lon2 - lon1) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        return 2 * r * asin(min(1, sqrt(a)))
    }

    /// Indices of samples at least `step` metres apart (first and last always kept).
    static func thin(_ a: Activity, step: Double) -> [Int] {
        let gps = a.lat.indices.filter { !a.lat[$0].isNaN && !a.lon[$0].isNaN }
        guard let first = gps.first, let last = gps.last else { return [] }
        var out = [first]
        for i in gps.dropFirst() {
            let k = out.last!
            if haversine(a.lat[k], a.lon[k], a.lat[i], a.lon[i]) >= step { out.append(i) }
        }
        if out.last != last { out.append(last) }
        return out
    }

    /// Heatmap track: [[lat, lon]] every ~25 m.
    static func heatTrack(_ a: Activity) -> [[Double]] {
        thin(a, step: 25).map { [(a.lat[$0] * 1e5).rounded() / 1e5, (a.lon[$0] * 1e5).rounded() / 1e5] }
    }

    // MARK: session detail

    /// km splits from the cleaned stream: [[end_m, seconds]] (last one partial).
    static func splits(_ s: Stream, every: Double = 1000) -> [[Double]] {
        guard let total = s.d.last, total > 0 else { return [] }
        var out: [[Double]] = [], mark = every, lastT = 0.0, j = 1
        while mark <= total && j < s.d.count {
            while j < s.d.count && s.d[j] < mark { j += 1 }
            guard j < s.d.count else { break }
            let seg = s.d[j] - s.d[j - 1]
            let f = seg > 0 ? (mark - s.d[j - 1]) / seg : 0
            let t = s.t[j - 1] + f * (s.t[j] - s.t[j - 1])
            out.append([mark, ((t - lastT) * 10).rounded() / 10]); lastT = t; mark += every
        }
        let rest = total - (mark - every)
        if rest >= 50 { out.append([total.rounded(), (((s.t.last ?? 0) - lastT) * 10).rounded() / 10]) }
        return out
    }

    /// Points along the route for the session page, about every 10 m:
    /// [dist_m, moving_s, lat, lon, pace_s_per_km|null, ele|null, hr|null]. Pace is smoothed over ±15 s.
    static func points(_ a: Activity, _ s: Stream) -> [[Double?]] {
        guard a.hasTrack else { return [] }
        let D = resample(s)
        let speed = smoothSpeed(D, h: 15)
        var out: [[Double?]] = []
        var lastD = -1e9, h = 0
        for i in a.wall.indices {
            let d = s.d[i]
            if d - lastD < 10 && i != a.wall.count - 1 { continue }
            lastD = d
            let k = min(speed.count - 1, max(0, Int(s.t[i].rounded())))
            let v = speed.isEmpty ? 0 : speed[k]
            var hr: Double?
            if !a.hrT.isEmpty {
                while h + 1 < a.hrT.count && a.hrT[h + 1] <= a.wall[i] { h += 1 }
                if abs(a.hrT[h] - a.wall[i]) < 30 { hr = a.hrV[h] }
            }
            let lat: Double? = a.lat[i].isNaN ? nil : (a.lat[i] * 1e6).rounded() / 1e6
            let lon: Double? = a.lon[i].isNaN ? nil : (a.lon[i] * 1e6).rounded() / 1e6
            let pace: Double? = v > 0.8 ? (1000 / v).rounded() : nil
            let ele: Double? = a.ele[i].map { ($0 * 10).rounded() / 10 }
            let row: [Double?] = [d.rounded(), s.t[i].rounded(), lat, lon, pace, ele, hr]
            out.append(row)
        }
        return out
    }
}
