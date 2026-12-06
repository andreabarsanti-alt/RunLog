"""Render the static page from stored activities."""
from __future__ import annotations

import datetime as dt
import json
from pathlib import Path

from . import analysis

APP_DIR = Path(__file__).resolve().parent.parent
TEMPLATE = APP_DIR / "template.html"


def analyse(act: dict) -> dict:
    """Stored activity -> what the page needs (streams replaced by results)."""
    act = dict(act)
    samples = act.pop("samples", None)
    latlon = act.pop("latlon", None)
    if not samples:
        return act
    stream, breaks = analysis.clean_stream(samples)
    if act["sport"] == "run" and act["env"] == "outdoor":
        act["be"] = analysis.best_efforts(stream, breaks=breaks)
        iv = analysis.detect_intervals(stream)
        if iv:
            act["iv"] = iv
    if breaks:
        act["glitches"] = len(breaks)
    act["track"] = analysis.simplify_track(analysis.track_points(latlon, stream))
    return act


def build(acts: list[dict], out: Path) -> Path:
    """Write out/index.html (data embedded, works from file://) and out/activities.json."""
    acts = sorted((analyse(a) for a in acts), key=lambda a: a["start"])
    data = {
        "generated": dt.datetime.now().isoformat(timespec="seconds"),
        "run_distances": analysis.RUN_DISTANCES,
        "swim_distances": analysis.SWIM_DISTANCES,
        "activities": acts,
    }
    blob = json.dumps(data, separators=(",", ":"))
    out.mkdir(parents=True, exist_ok=True)
    (out / "activities.json").write_text(blob)
    page = TEMPLATE.read_text().replace("/*__DATA__*/null", blob.replace("</", "<\\/"))
    (out / "index.html").write_text(page)
    return out / "index.html"


def interval_summary(acts: list[dict]) -> list[str]:
    out = []
    for a in sorted((analyse(x) for x in acts), key=lambda a: a["start"]):
        if a.get("iv"):
            iv = a["iv"]
            out.append(f'{a["start"]}  {a["dist"]/1000:5.1f} km  {iv["label"]}'
                       f'  (contrast {iv["contrast"]}, recovery {iv["rec_s"]} s)')
    return out
