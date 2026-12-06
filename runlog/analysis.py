"""Source-independent analysis of activity streams.

A stream is a list of (t, d) pairs: t = moving time in seconds, d = cumulative
distance in metres, both non-decreasing. Every importer produces one, so the
same best-effort and interval code works for Runtastic, Apple Health, etc.
"""
from __future__ import annotations

import math
from statistics import median

# Run best-effort distances (metres). Keys are what the UI shows.
RUN_DISTANCES = {
    "400m": 400, "800m": 800, "1K": 1000, "1600m": 1600, "3K": 3000,
    "5K": 5000, "10K": 10000, "Half": 21097.5, "Marathon": 42195,
}
# Pool swim best efforts, computed on whole lengths (25 m pool).
SWIM_DISTANCES = {"50m": 50, "100m": 100, "200m": 200, "400m": 400,
                  "800m": 800, "1500m": 1500}

MAX_RUN_SPEED = 7.0  # m/s; anything faster over a best effort is a GPS glitch

# Rep lengths a detected interval snaps to when close enough.
STANDARD_REPS = [100, 150, 200, 250, 300, 400, 500, 600, 800, 1000, 1200,
                 1500, 1600, 2000, 2500, 3000, 4000, 5000]


def haversine(lat1, lon1, lat2, lon2):
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp, dl = p2 - p1, math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(a))


# --------------------------------------------------------------- clean stream

MAX_STEP_SPEED = 6.5  # m/s between two GPS points; faster = glitch or vehicle


def clean_stream(samples, max_speed=MAX_STEP_SPEED, pause_gap=15):
    """Turn raw samples into a trustworthy moving-time stream.

    samples: (wall_s, moving_s or None, dist_m), in recording order.
    Time comes from the wall clock; a gap longer than pause_gap counts as a
    pause when the device's moving time (or, without one, the distance) says
    so. Device moving time alone is not trusted: Runtastic's runs backwards
    or freezes in some recordings.
    A step faster than max_speed is a glitch: its distance is dropped and the
    step index goes into `breaks`, so no best effort spans it.
    Returns (stream [(t, d)], breaks set of indices into stream).
    """
    stream, breaks = [], set()
    t = d = 0.0
    prev = None
    for wall, moving, dist in samples:
        if prev is None:
            stream.append((0.0, 0.0))
            prev = (wall, moving, dist)
            continue
        wdt = wall - prev[0]
        dd = max(0.0, dist - prev[2])
        if wdt > pause_gap:
            if moving is not None and prev[1] is not None:
                mdt = moving - prev[1]
                dt = min(wdt, max(0.0, mdt)) if mdt < 0.5 * wdt else wdt
            else:
                dt = 0.0 if dd / wdt < 0.5 else wdt
        else:
            dt = max(0.0, wdt)
        if dd > 0 and (dt <= 0 or dd / dt > max_speed):
            breaks.add(len(stream))
            dd = 0.0
        t += dt
        d += dd
        stream.append((t, d))
        prev = (wall, moving, dist)
    return stream, breaks


def _chunks(stream, breaks):
    start = 0
    for i in sorted(breaks):
        yield stream[start:i]
        start = i
    yield stream[start:]


# ---------------------------------------------------------------- best efforts

def best_efforts(stream, distances=RUN_DISTANCES, max_speed=MAX_RUN_SPEED, breaks=()):
    """Fastest time over each distance, anywhere in the activity.

    Two-pointer sweep; the start is interpolated so the window is exactly D.
    Windows never cross a glitch in `breaks`.
    Returns {key: [seconds, start_d, end_d]} for distances the activity covers.
    """
    if breaks:
        out = {}
        for chunk in _chunks(stream, breaks):
            for k, v in best_efforts(chunk, distances, max_speed).items():
                if k not in out or v[0] < out[k][0]:
                    out[k] = v
        return out
    if len(stream) < 2:
        return {}
    t = [p[0] for p in stream]
    d = [p[1] for p in stream]
    n, total = len(d), d[-1]
    out = {}
    for key, D in distances.items():
        if total < D:
            continue
        best = None
        i = 0
        for j in range(1, n):
            while i + 1 < j and d[j] - d[i + 1] >= D:
                i += 1
            if d[j] - d[i] < D:
                continue
            target = d[j] - D
            seg = d[i + 1] - d[i]
            f = (target - d[i]) / seg if seg > 0 else 0.0
            ts = t[i] + f * (t[i + 1] - t[i])
            secs = t[j] - ts
            if secs <= 0 or D / secs > max_speed:
                continue
            if best is None or secs < best[0]:
                best = [round(secs, 1), round(target), round(d[j])]
        if best:
            out[key] = best
    return out


def swim_best_efforts(lengths, pool=25, distances=SWIM_DISTANCES):
    """lengths: list of per-length durations in seconds, consecutive.
    Best effort over N whole lengths (pool granularity)."""
    out = {}
    for key, D in distances.items():
        k = int(D // pool)
        if k == 0 or len(lengths) < k:
            continue
        s = sum(lengths[:k])
        best, at = s, 0
        for i in range(k, len(lengths)):
            s += lengths[i] - lengths[i - k]
            if s < best:
                best, at = s, i - k + 1
        out[key] = [round(best, 1), at * pool, (at + k) * pool]
    return out


# ------------------------------------------------------------------ intervals

def _resample(stream):
    """Distance at every whole second of moving time."""
    tmax = int(stream[-1][0])
    out, j = [], 0
    for s in range(tmax + 1):
        while j + 1 < len(stream) and stream[j + 1][0] < s:
            j += 1
        if j + 1 >= len(stream):
            out.append(stream[-1][1])
            continue
        (t0, d0), (t1, d1) = stream[j], stream[j + 1]
        f = (s - t0) / (t1 - t0) if t1 > t0 else 0.0
        out.append(d0 + max(0.0, min(1.0, f)) * (d1 - d0))
    return out


def _otsu(values, bins=60):
    lo, hi = min(values), max(values)
    if hi - lo < 1e-6:
        return None
    w = (hi - lo) / bins
    hist = [0] * bins
    for v in values:
        hist[min(bins - 1, int((v - lo) / w))] += 1
    total = len(values)
    sum_all = sum((i + 0.5) * h for i, h in enumerate(hist))
    best, thr, wb, sb = -1.0, None, 0, 0.0
    for i in range(bins):
        wb += hist[i]
        if wb == 0 or wb == total:
            continue
        sb += (i + 0.5) * hist[i]
        mb, mf = sb / wb, (sum_all - sb) / (total - wb)
        between = wb * (total - wb) * (mb - mf) ** 2
        if between > best:
            best, thr = between, lo + (i + 1) * w
    return thr


def snap_rep(dist):
    near = min(STANDARD_REPS, key=lambda s: abs(s - dist))
    if abs(near - dist) / near <= 0.10:
        return near, True
    return int(round(dist / 50.0) * 50), False


def fmt_dist(m):
    return f"{m / 1000:g} km" if m >= 1000 and m % 100 == 0 else f"{m:g} m"


def detect_intervals(stream, half_window=8, min_rep_s=40, merge_gap_s=10,
                     min_contrast=1.2, max_fast_share=0.55, tolerance=0.15,
                     min_reps=3):
    """Fuzzy interval detection from the speed profile alone.

    1. Smooth speed over ±half_window s of moving time.
    2. Split fast/slow with Otsu's threshold on *running* speeds: walking
       breaks and stops (< 65 % of the median speed) are left out, otherwise
       a steady run with walk breaks looks like intervals.
    3. Fast blocks (merged across short dips, >= min_rep_s) are rep candidates.
    4. Keep it only if reps are clearly faster than the jog between them, take
       at most max_fast_share of the run, and at least min_reps reps share a
       length within ±tolerance.
    Returns None for steady runs.
    """
    if len(stream) < 10 or stream[-1][0] < 300:
        return None
    D = _resample(stream)
    n = len(D)
    h = half_window
    speed = [(D[min(n - 1, k + h)] - D[max(0, k - h)]) /
             (min(n - 1, k + h) - max(0, k - h)) for k in range(n)]
    moving = [v for v in speed if v > 0.8]
    if len(moving) < 120:
        return None
    walk = 0.65 * median(moving)
    running = [v for v in moving if v >= walk]
    thr = _otsu(running)
    if thr is None:
        return None

    blocks, start = [], None
    for k, v in enumerate(speed + [0.0]):
        if v > thr and start is None:
            start = k
        elif v <= thr and start is not None:
            blocks.append([start, k])
            start = None
    merged = []
    for b in blocks:
        if merged and b[0] - merged[-1][1] <= merge_gap_s:
            merged[-1][1] = b[1]
        else:
            merged.append(b)
    reps = [b for b in merged if b[1] - b[0] >= min_rep_s]
    if len(reps) < min_reps:
        return None

    fast = [speed[k] for a, b in reps for k in range(a, b)]
    in_rep = set(k for a, b in reps for k in range(a, b))
    slow = [speed[k] for k in range(n) if k not in in_rep and speed[k] >= walk]
    if not slow or median(fast) / median(slow) < min_contrast:
        return None
    if len(fast) / len(running) > max_fast_share:
        return None

    rep_rows = [[round(D[a]), round(D[b]), b - a] for a, b in reps]
    # group reps of similar length
    groups = []
    for r in sorted(rep_rows, key=lambda r: r[1] - r[0]):
        dist = r[1] - r[0]
        if groups and abs(dist - groups[-1]["med"]) / groups[-1]["med"] <= tolerance:
            g = groups[-1]
            g["reps"].append(r)
            g["med"] = median(x[1] - x[0] for x in g["reps"])
        else:
            groups.append({"med": dist, "reps": [r]})
    main = [g for g in groups if len(g["reps"]) >= min_reps]
    if not main:
        return None

    parts, kept = [], []
    for g in sorted(main, key=lambda g: min(r[0] for r in g["reps"])):
        m, exact = snap_rep(g["med"])
        parts.append(f"{len(g['reps'])} × {'' if exact else '~'}{fmt_dist(m)}")
        kept += g["reps"]
    kept.sort()
    others = len(rep_rows) - len(kept)
    if others:
        parts.append(f"{others} other surge{'s' if others > 1 else ''}")
    recoveries = [reps[i + 1][0] - reps[i][1] for i in range(len(reps) - 1)]
    return {
        "label": " + ".join(parts),
        "reps": kept,                       # [start_d, end_d, seconds]
        "rec_s": round(median(recoveries)) if recoveries else None,
        "contrast": round(median(fast) / median(slow), 2),
    }


# ---------------------------------------------------------------------- track

def track_points(latlon, stream):
    """Pair (lat, lon) with the cleaned cumulative distance, so highlighted
    segments on the map use the same distance scale as the best efforts."""
    return [(la, lo, s[1]) for (la, lo), s in zip(latlon, stream)]


def simplify_track(points, min_step=20.0):
    """points: (lat, lon, cum_dist). Keep a point every >= min_step metres."""
    out = []
    for lat, lon, dist in points:
        if out and haversine(out[-1][0], out[-1][1], lat, lon) < min_step:
            continue
        out.append([round(lat, 5), round(lon, 5), round(dist)])
    if points and out and out[-1][2] != round(points[-1][2]):
        lat, lon, dist = points[-1]
        out.append([round(lat, 5), round(lon, 5), round(dist)])
    return out
