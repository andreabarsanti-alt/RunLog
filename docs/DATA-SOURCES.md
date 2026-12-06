# RunLog — Data sources and export strategy

Status: decided 6 December 2026. How sessions get into RunLog, from which app, and how to add new ones.

## 1. The decision

| | Source | Why |
|---|---|---|
| **Source of truth** | **Apple Health export** (iPhone) | It is the only place that keeps what the Apple Watch Workout app records: GPS at 1 s, pauses, the **km splits as the Watch made them**, the **segments you mark** (double tap), **every pool length** with stroke and SWOLF, heart rate. |
| History before the Watch | Runtastic export (2018–2019) | Already imported; its runs have GPS. |
| **Fills gaps** | **Strava archive** | Names and shoes; timed routes where Health has none; finer distance and heart rate (see §6). Never replaces the Watch's events. |

**New sessions:** export from Health again whenever you want them in RunLog (e.g. once a week or month)
and import the zip. The import is a merge: what is already there is skipped, so the same export can be
imported any number of times.

## 2. How to export from the iPhone

1. iPhone → **Health** → your picture (top right) → **Export All Health Data** → **Export**.
   Takes a few minutes; keep the phone unlocked on that screen.
2. Share sheet → **AirDrop** → this Mac (or Save to Files → iCloud Drive). It lands in **Downloads**.
   On an Italian iPhone it is called **`dati esportati.zip`** (otherwise `export.zip`). ~260 MB zipped,
   ~5 GB unzipped (Dec 2026).
3. RunLog → **File › Import Apple Health Export…** (⌘I) → choose the zip. No need to unzip.
   About 30 s. Each import is committed; press **Sync** to push.

Command line (testing): `RunLog --data <folder> --import-health ~/Downloads/dati\ esportati.zip`.

There is no way to get Health data from the Mac directly: Health has no Mac app and no iCloud download.

## 3. What is in the export, and what RunLog takes

| In the zip | RunLog uses |
|---|---|
| `apple_health_export/<export or dati esportati>.xml` (main file, ~3.8 GB, one element per line) | `Workout` elements of type Running and Swimming; `HeartRate` records |
| `apple_health_export/workout-routes/route_*.gpx` | GPS route of each outdoor workout (1 point/s, elevation) |
| `export_cda.xml`, `electrocardiograms/`, `clinical-records/` | nothing |

Per workout:

| Workout data | Becomes |
|---|---|
| `Pause`/`Resume`, `MotionPaused`/`MotionResumed` events | `pauses` (moving time, splits without pauses; GPS points while paused dropped) |
| `Segment` events, two chains (one per km, one per mile) | **Watch km splits** on the session page (the km chain is told apart by its count) |
| `Marker` events (your double taps) | **Your segments** (e.g. warm-up / tempo / cool-down) |
| `Lap` events with stroke style and SWOLF (pool swims) | **Lengths** table, grouped into sets by rests > 5 s; swim personal bests 50 m–1500 m |
| `HKLapLength` (25 m), `HKSwimmingLocationType` (1 pool, 2 open water) | pool length; open water counts toward total distance only |
| `HKIndoorWorkout` | indoor run: total distance only |
| `HKTimeZone` | local start time (the export writes every date in the phone's *current* offset) |
| WorkoutStatistics distance / heart rate, `HKElevationAscended` | summary values (GPS distances are scaled to the Watch's total, within ±10 %) |

Other workout types (hiking, walking, cycling, yoga, …) are counted and left out.

Session id = start time in UTC (`20261127T071950Z`, source `health`): the export has no workout ids, and
the start time is stable across exports.

## 4. Duplicates

- **Within the export:** two workouts of the same sport starting within 3 minutes are one session (e.g. a
  Watch workout and the copy another app wrote back). The richer one is kept: route > lengths > Watch > events.
- **Against other sources:** a Health workout starting within 3 minutes of a Runtastic session of the same
  sport is skipped — Runtastic wrote its runs to Health too (as source "Running").

## 5. Known gaps in the Health export (Dec 2026)

| Period | Recorded with | In Health | Consequence |
|---|---|---|---|
| 2018 – Sep 2019 | Runtastic | summaries | covered by the Runtastic import (with GPS) |
| 2019 – 2021 | **Nike Run Club** | **totals and heart rate only, no route** (318 runs) | count toward totals; no map or splits; **route, times and heart rate from the Smashrun export** (see below); the 9 runs Smashrun lacks keep the "whole run" average-pace bound |
| 2022 | Strava (written back to Health) | **route without times** (68 runs: every point has the same time) | map and heatmap only (`untimed`); no paces or bests |
| 2021 pool swims | older watchOS | lengths without durations | lengths listed; no swim personal bests |
| 2022 → today | Apple Watch | everything | complete; when the GPS failed mid-run (e.g. 24 Nov 2024 marathon), bests of 3K and up come from the Watch's km splits |

To fill the 2019–2022 GPS gaps later: Strava's archive (strava.com → Settings → My Account → Download or
Delete Your Account → **Request Your Archive**) holds the original files of everything that reached
Strava. A Strava-archive importer would match these sessions by start time and add the route.

## 6. Strava export compared (checked 6 Dec 2026 on the same sessions)

Strava's archive (`export_<id>.zip`: `activities.csv` + `activities/*.fit.gz|gpx`) holds files that **Strava
rebuilt** from Health (FIT manufacturer 265 = Strava), not the Watch's originals. It covers 2022 → today only
(2 runs in 2021), so it cannot fill the Nike Run Club gap.

| | Health export | Strava export |
|---|---|---|
| Run GPS, heart rate | 1 s | 1 s, plus running power |
| Your marked segments | Marker events | **yes**, as FIT laps (27 Nov 2026: 3.0 / 5.0 / 2.0 km) |
| Watch km splits | yes | no (Strava computes its own) |
| Pool lengths, stroke, SWOLF | every length | **none**: distance and heart rate only, 2 meaningless laps |
| Run with GPS lost (24 Nov 2024 marathon) | distance only every ~3 min (91 samples) + km splits | **distance every 2–3 s** for the whole run (read live from HealthKit) |
| Names, shoes, descriptions | no | yes ("Firenze marathon", ASICS Nimbus 26) |

Verdict: Strava cannot replace Health (pool swims lose all detail). It *adds* to it — implemented:

**File › Import Strava Archive…** (folder or zip; `--import-strava`). Each Strava run or swim is matched to a
session: start within 3 min; else time ranges overlapping by half (a race recorded apart from the warm-up);
else, for an entry typed in on Strava, the only session of that sport that day. Then Strava's part goes into
`strava/<session key>.json` (an overlay; re-importing either source never loses the other's part):

- name and shoes, always;
- samples, when the session's timed samples cover < 90 % of the run and Strava's ≥ 90 % (outdoor runs,
  open-water swims): the 68 routes without times, runs with GPS lost (Florence marathon: 4:31:01 from the
  Watch's 2–3 s distance instead of 4:31:51 from km splits);
- heart rate, when the session has under half as many samples.

The session keeps its own Watch events (pauses, markers, splits, lengths), shifted to Strava's time origin.
Strava-only activities become sessions (src `strava`): 22 runs Dec 2021 – Feb 2022 and one in June 2023.
Dec 2026 result: 797 matched, 76 better tracks, 632 denser heart rate, 23 Strava-only; overlays 22 MB.

Strava's FIT interleaves GPS records (no distance) with sensor records (distance, no GPS): GPS records get their
distance interpolated in time, or the two series zigzag and inflate the distance. `activities.csv` dates are in
UTC, its column order is fixed and its header in the account's language.

## 7. Options considered for new sessions

| Option | Effort per session | Detail | Verdict |
|---|---|---|---|
| **Health export, imported in RunLog** | a few taps + AirDrop | everything | **chosen** |
| Strava API sync | none | no markers, lengths or strokes | rejected as source; maybe to fill gaps |
| Own iPhone app reading HealthKit, pushing to the data repo | none, after setup | everything | later, if exporting gets tedious; needs full Xcode and a developer account (free: reinstall every 7 days; €99/year otherwise) |
| Paid Health automation app (e.g. Health Auto Export) | none | depends on the app | not needed now |

A web page alone cannot read Health: on iOS only an installed app can use HealthKit.

## 8. Rules that hold for every source

- Indoor and manual runs, and open-water swims, count toward total distance only.
- Pool swims: personal bests on whole 25 m lengths, timed from the start of the first to the end of the last.
- Personal bests can be excluded per distance or per session (`personal-bests.json`), e.g. a miscounted length.
- Imported data is the truth for sessions; your decisions live apart, so a re-import never loses them.

## Nike Run Club through Smashrun (Dec 2026)

Nike Run Club gave Health only totals and heart rate for its 2019–2021 runs. Smashrun (connected to Nike) exports
every run as TCX: GPS, Nike's distance, time and heart rate every 2–3 s, and the run's notes.

**File › Import Smashrun Export (Nike Run Club)…** (folder or zip; `--import-smashrun`): matched to the sessions
like the Strava archive, what it adds goes into `smashrun/<session key>.json` (applied before Strava's overlay).
Notes become the session's name. Result: 309 of 310 runs matched, 302 got their route and times, 1 new session.

- Smashrun rounds each start to the minute (all its times shift with it): the track is aligned to the session's
  exact start, so the Watch-era pause events in Health line up.
- Nike's points are 2–3 s apart with whole-second times: steps of up to 3 s and 25 m count as jitter, not glitches
  (otherwise a run is cut into pieces and its 10K disappears).
- With a timed track, the "whole run" average-pace bound is not used: Nike's total distance can disagree with
  the track (26 Jan 2020: 10.207 km by Nike, 10.18 km along the track; official race time 50:04).
