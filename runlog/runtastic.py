"""Importer for an adidas Running (Runtastic) data export folder."""
from __future__ import annotations

import collections
import datetime as dt
import json
from pathlib import Path

# Runtastic sport_type_id -> (sport, environment)
SPORTS = {
    "1": ("run", "outdoor"),
    "14": ("run", "indoor"),      # treadmill
    "18": ("swim", "pool"),
}


def _features(d):
    return {f["type"]: f.get("attributes", {}) for f in d.get("features", [])}


def load(root: Path):
    """Yield normalised activities. Each carries an optional 'stream' of
    (moving_s, dist_m) and 'points' of (lat, lon, dist_m) for analysis."""
    sess = Path(root) / "Sport-sessions"
    skipped = collections.Counter()
    for f in sorted(sess.glob("*.json")):
        d = json.loads(f.read_text())
        sid = str(d.get("sport_type_id"))
        if sid not in SPORTS:
            skipped[sid] += 1
            continue
        sport, env = SPORTS[sid]
        feat = _features(d)
        tm = feat.get("track_metrics", {})
        init = feat.get("initial_values", {})
        dist = tm.get("distance") or init.get("distance") or d.get("distance") or 0
        offset = d.get("start_time_timezone_offset", 0)
        start = dt.datetime.fromtimestamp((d["start_time"] + offset) / 1000, dt.timezone.utc)
        act = {
            "id": d["id"],
            "src": "runtastic",
            "sport": sport,
            "env": env,
            "manual": d.get("tracking_method") == "manual",
            "start": start.replace(tzinfo=None).isoformat(timespec="seconds"),
            "dist": round(dist),
            "dur": round(d.get("duration", 0) / 1000),
            "elev": tm.get("elevation_gain"),
        }

        gps = sess / "GPS-data" / f.name
        if env == "outdoor" and gps.exists():
            pts = json.loads(gps.read_text())
            pts = [p for p in pts if p.get("latitude") is not None]
            pts.sort(key=lambda p: p["timestamp"])
            if len(pts) > 1:
                act["samples"] = [(p["timestamp"] / 1000, p.get("duration", 0) / 1000,
                                   p["distance"]) for p in pts]
                act["latlon"] = [(p["latitude"], p["longitude"]) for p in pts]

        hr = sess / "Heart-rate-data" / f.name
        if hr.exists():
            vals = [p["heart_rate"] for p in json.loads(hr.read_text()) if p.get("heart_rate")]
            if vals:
                act["hr"] = [round(sum(vals) / len(vals)), max(vals)]
        yield act
    if skipped:
        print(f"runtastic: skipped sport types {dict(skipped)}")
