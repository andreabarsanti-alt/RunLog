# RunLog — Design

Status: living document. Last updated 6 December 2026.

## 1. Purpose

A personal, local replacement for Strava's views of my own training: every run and swim kept as data I
own, with the views I care about — personal bests at standard distances, interval sessions, a route
heatmap, totals and years.

## 2. Principles

| Decision | Meaning |
|---|---|
| **Data first, app as front end** | Sessions live as text files in the data folder (git). The app imports, analyses and shows; it keeps nothing of its own except a rebuildable cache. |
| **Raw samples are stored, results are not** | Each session keeps its GPS and heart-rate samples. Personal bests, intervals, splits and tracks are computed by the app (and cached in `cache/`, outside git), so a better analysis applies to the whole history at once. |
| **Imports are merges** | Natural key = source + session id, in the file name. Re-importing an export changes nothing; a changed session is replaced (sessions hold no edits of mine). |
| **My decisions are separate data** | Personal-best exclusions live in `personal-bests.json`, synced like the sessions. |
| **Time from the wall clock** | Device moving time is not trusted (Runtastic's runs backwards or freezes). Moving time = wall clock minus real pauses; steps faster than 6.5 m/s are glitches and break best-effort windows. |
| **What counts where** | Outdoor GPS runs: everything. Indoor / manual runs and sea swims: total distance only. Pool swims: personal bests on whole 25 m lengths. |
| **One page, two homes** | The page talks only through `api()`. In the app that is the Swift bridge; in an export, the same answers frozen into `data.js` (read-only), for a phone. |

## 3. Architecture

```
RunLog.app
  AppKit window ── WKWebView ── visualizer/index.html + app.js (UI, charts, Leaflet maps)
        │  window.webkit.messageHandlers.api (method, path, body) → JSON
        ▼
  API.swift ──► Store.swift ──► activities/*.json, personal-bests.json (text, git)
     │     ├──► Analysis.swift (clean stream, personal bests, intervals, splits, tracks) → cache/index.json
     │     ├──► Runtastic.swift (importer; Apple Health next)
     │     └──► Git.swift (commit after each change; Sync = commit, pull --rebase, push; DataLock)
```

Requests: `GET /api/state | activities | tracks | activity/<id> | records`;
`POST /api/records/exclude | records/restore | sync | import/runtastic | export`.

## 4. Analysis

- **Personal bests**: for each distance, the fastest window of exactly that length anywhere in a session
  (two pointers over cumulative distance, start interpolated). One entry per session in rankings.
- **Intervals**: pace smoothed over ±8 s → Otsu split of running speeds (walk breaks excluded) → fast blocks
  ≥ 40 s → accepted with ≥ 3 reps of similar length (±15 %), reps ≥ 20 % faster than the jog, ≤ 55 % of the run
  fast. Labels snap to standard rep lengths (400 m, 1 km, …).
- **Splits**: per km on the cleaned stream. **Pace chart**: ±15 s smoothing.

## 5. Next

- Apple Health importer: `export.zip` → runs (routes from `workout-routes/*.gpx`) and swims (laps / per-length
  `DistanceSwimming` samples, pool length metadata, open-water flag).
- Optional: release script and update check like Backup Manager.
