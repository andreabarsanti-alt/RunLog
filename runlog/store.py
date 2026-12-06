"""Activities on disk: one JSON file per activity under <data>/activities/<year>/.

The file name carries the natural key (source + source id), so importing the
same export twice finds every activity already there and changes nothing.

File layout (text, diffs line by line; one sample per line):
    {
     "id": ..., "src": ..., "sport": ..., "env": ..., "start": ..., ...,
     "t0": <epoch s of first sample>,
     "samples": [
      [wall_s_since_t0, moving_s|null, dist_m, lat, lon],
      ...
     ]
    }
"""
from __future__ import annotations

import json
import re
from pathlib import Path

HEADER_KEYS = ["id", "src", "sport", "env", "manual", "start", "dist", "dur", "elev", "hr"]


def _safe(s: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]", "-", str(s))


def path_for(root: Path, act: dict) -> Path:
    start = act["start"].replace("-", "").replace(":", "").replace("T", "_")
    name = f"{act['start'][:10]}_{start[9:15]}_{_safe(act['src'])}_{_safe(act['id'])}.json"
    return root / "activities" / act["start"][:4] / name


def key_of(path: Path) -> str:
    """'<src>_<id>' from a file name (natural key)."""
    return path.stem.split("_", 2)[2]


def dumps(act: dict) -> str:
    head = {k: act[k] for k in HEADER_KEYS if act.get(k) is not None}
    lines = ["{"]
    lines += [f' {json.dumps(k)}: {json.dumps(v, separators=(",", ":"))},' for k, v in head.items()]
    samples = act.get("samples") or []
    latlon = act.get("latlon") or []
    if samples:
        t0 = samples[0][0]
        lines.append(f' "t0": {round(t0, 3)},')
        rows = []
        for (wall, moving, dist), (lat, lon) in zip(samples, latlon):
            rows.append(json.dumps([round(wall - t0, 3),
                                    None if moving is None else round(moving, 3),
                                    round(dist, 2), round(lat, 6), round(lon, 6)]))
        lines.append(' "samples": [')
        lines.append(",\n".join("  " + r.replace(", ", ",") for r in rows))
        lines.append(" ]")
    else:
        lines[-1] = lines[-1].rstrip(",")
    lines.append("}")
    return "\n".join(lines) + "\n"


def load(path: Path) -> dict:
    d = json.loads(path.read_text())
    rows = d.pop("samples", None)
    t0 = d.pop("t0", 0)
    if rows:
        d["samples"] = [(t0 + r[0], r[1], r[2]) for r in rows]
        d["latlon"] = [(r[3], r[4]) for r in rows]
    return d


def files(root: Path) -> list[Path]:
    return sorted((root / "activities").glob("*/*.json"))


def load_all(root: Path) -> list[dict]:
    return [load(p) for p in files(root)]


def merge(root: Path, acts) -> dict:
    """Write imported activities into the store. Idempotent.

    New key -> written. Same key, same content -> untouched. Same key, other
    content (re-export, or a better importer) -> replaced; activities carry no
    user edits yet, so the import is the truth.
    """
    existing = {key_of(p): p for p in files(root)}
    counts = {"new": 0, "updated": 0, "same": 0}
    for act in acts:
        path = path_for(root, act)
        text = dumps(act)
        old = existing.get(key_of(path))
        if old and old.read_text() == text and old == path:
            counts["same"] += 1
            continue
        if old and old != path:
            old.unlink()
        counts["updated" if old else "new"] += 1
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(text)
        tmp.replace(path)
    return counts
