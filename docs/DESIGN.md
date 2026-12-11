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
     │     ├──► AppleHealth.swift, Strava.swift, Runtastic.swift (importers; see DATA-SOURCES.md)
     │     │      Strava's additions: overlays in strava/<session key>.json, applied when a session is loaded
     │     └──► Git.swift (commit after each change; Sync = commit, pull --rebase, push; DataLock)
```

Requests: `GET /api/state | activities | tracks | activity/<id> | records`;
`POST /api/records/exclude | records/restore | sync | import/health | import/strava | import/runtastic | export`.

## 4. Analysis

- **Personal bests**: for each distance, the fastest window of exactly that length anywhere in a session
  (two pointers over cumulative distance, start interpolated). One entry per session in rankings.
- **Intervals**: pace smoothed over ±8 s → Otsu split of running speeds (walk breaks excluded) → fast blocks
  ≥ 40 s → accepted with ≥ 3 reps of similar length (±15 %), reps ≥ 20 % faster than the jog, ≤ 55 % of the run
  fast. Labels snap to standard rep lengths (400 m, 1 km, …). When you marked segments on the Watch, those come
  first: segments split fast/slow (Otsu on their speeds), neighbouring fast ones joined, ≥ 3 reps none first or
  last, ≥ 20 % faster than the recoveries; every rep kept (ladders too). Each rep carries its snapped length, and
  the Workouts page puts each session in one range by its median rep: under 400 m, 400–800 m, else the closest of 1 km, 1.6 km, 2 km.
- **Progressions** (runs without intervals): speed per distance bin (~1/40 of the run), best two-line fit (rise
  to an apex, then fall). The rise covers ≥ 50 % and ≥ 3 km, is straight (R² ≥ 0.6, Spearman ≥ 0.75), beats a
  two-level step (easy start then steady), builds through each quarter (last ≥ 13 % faster than first), gains
  ≥ 12 %, peaks at the run's fastest stretch; what follows is short or slowing down.
- **Splits**: the Watch's own km chain of Segment events when there is one (moving time, pauses left out);
  otherwise per km on the cleaned stream. **Pace chart**: ±15 s smoothing.
- **Best of all evidence**, for every distance of every session that counts for bests (outdoor runs, pool
  swims): the fastest of (1) the exact fastest stretch of the track or lengths, (2) a bound from the Watch's km
  splits (a split is an exact 1K; pace taken as even inside a km), (3) a bound from the session's average pace
  (the fastest stretch inside a session is never slower than its average). Bounds are marked "Watch splits" or
  "whole run/swim". A km chain shorter than the run lacks the partial last km: no segment covers more than 1 km.
- **Your segments**: Marker events (double tap on the Watch) cut the run; distances from the track.
- **Glitches**: a step faster than 6.5 m/s is dropped and breaks windows — except 1-second steps under 25 m
  (1 Hz jitter on Watch tracks).
- **Swims**: personal bests over k whole lengths, start of the first to end of the last; none when lengths
  lack durations (old watchOS); windows faster than 2 m/s rejected (miscounted length).

## 5. Next

- Optional: release script and update check like Backup Manager.
