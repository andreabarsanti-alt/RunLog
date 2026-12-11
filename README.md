# RunLog

A small macOS app that keeps my runs and swims: every session with its route, pace, splits and heart
rate; personal bests at 400 m … marathon with the full ranking; interval sessions found automatically;
a heatmap of every route; totals and year-by-year statistics. Built like Backup Manager: an AppKit
window with a WebKit page, the data as text in git.

Design: [docs/DESIGN.md](docs/DESIGN.md). Where the data comes from and how to add new sessions:
[docs/DATA-SOURCES.md](docs/DATA-SOURCES.md) (Apple Health export → File › Import Apple Health Export…).

## What it shows

| Tab | |
|---|---|
| **Overview** | Total distance (outdoor/indoor), count, time, longest; current personal bests; year over year; distance by month; recent sessions |
| **Activities** | Every session, sortable, filtered by period and type (outdoor, indoor/manual, workouts, top 3); badges for top-3 places |
| **Session** | Route map, pace / heart rate / elevation charts linked to the map, km splits (the Watch's own), the segments you marked on the Watch, interval reps, this session's place at each distance; pool swims: every length with stroke and SWOLF, in sets; prev/next with ← → |
| **Personal bests** | Per distance: top 15 (one per session), progression chart, best each year, excluded sessions with Restore |
| **Workouts** | Interval sessions grouped by rep length (all 400 m reps together, whatever the count), from the pace or from the segments you marked on the Watch; ladders; progressions (pace building steadily, then easing off) |
| **Heatmap** | Every GPS route of the period; brighter = run more often |
| **Years** | Totals by year, cumulative distance, km by month, personal bests by year |
| **Data** | Import, data folder and git status, Sync, export for phone |

Clicking a personal best opens that session with the stretch highlighted on the map and the charts.
**Exclude** (on a personal-best row, or on a session for one or all distances) leaves a session out of the
personal bests, e.g. after a GPS error; you can note why, and Restore it later.

**Runs | Swims** switches every tab. Rules: indoor and manual runs, and sea swims, count toward the
total distance only; pool swims use whole 25 m lengths for their personal bests.

## Data and sync

Code is here (`main`). Data is the `runlog` branch of the private
[AppData](https://github.com/andreabarsanti-alt/AppData) repository, checked out at `~/RunLogData`
(not under Desktop/Documents: those are in iCloud here, and iCloud and git damage each other).

| Path (data folder) | What it is |
|---|---|
| `activities/<year>/<date>_<time>_<source>_<id>.json` | One session: header (with Watch events: pauses, markers, segments), one GPS sample per line `[s since t0, moving s, m, lat, lon, ele]`, pool lengths `[start s, s, stroke, SWOLF]`, heart-rate samples |
| `strava/<session key>.json` | What the Strava archive adds to a session: name, shoes, and samples or heart rate when better than Health's |
| `personal-bests.json` | Your exclusions (session, distance or `all`, date, reason) |
| `cache/` | Analysis results per file, rebuilt when a file changes (not in git) |

- Every change (import, exclusion) is committed at once, locally. **Sync** commits, pulls with rebase and
  pushes; if the pull fails it aborts and nothing changes locally. Conflicts are never resolved for you.
- Imports are merges keyed on source + session id: importing the same export again changes nothing.
- First launch without `~/RunLogData`: **Clone from GitHub…** (AppData, branch `runlog`) or **Choose Folder…**.

## Build

Needs the Xcode Command Line Tools (`xcode-select --install`).

```sh
scripts/build-app.sh
open build/RunLog.app
```

Apple silicon and Intel (universal), macOS 13+, no dependencies. Leaflet 1.9.4 (BSD-2) is vendored in
`visualizer/vendor/`; map tiles come from OpenStreetMap, so maps need the internet.

## Repository layout

| Path | What it is |
|---|---|
| `app/Sources/RunLog/` | Swift: `main.swift` (window, bridge, menus, command line), `API.swift` (requests, analysis cache, export, Strava matching), `Analysis.swift`, `Store.swift` (files, overlays), `AppleHealth.swift`, `Strava.swift` (CSV, FIT, GPX), `Runtastic.swift`, `Git.swift` |
| `visualizer/` | The page: `index.html`, `app.js`, `data.js` (empty; filled in an export), `vendor/leaflet` |
| `scripts/build-app.sh` | Builds `build/RunLog.app` and a zip |
| `scripts/make-icon.swift` | Draws `app/AppIcon.icns` |

## Command line (testing)

```sh
B=build/RunLog.app/Contents/MacOS/RunLog
$B --data <folder> --import-health <export.zip>         # import and commit
$B --data <folder> --import-strava <archive folder|zip> # names, shoes, better tracks; commit
$B --data <folder> --import-runtastic <export folder>   # import and commit
$B --data <folder> --api /api/activities                # what the page receives
$B --data <folder> --api /api/records/exclude --post '{"activity":"…","distance":"5K"}'
$B --data <folder> --export <folder>                    # the read-only page for a phone
RL_SNAPSHOT=/tmp/x.png $B --data <folder> --route '#/records'   # picture of a view, then quit
```

Test on a copy (`git clone ~/RunLogData <scratch>`), never on the real folder.

## Releases and updates

`scripts/release.sh 1.1.0 "notes"` sets the version, builds, tags `v1.1.0` (the tag message is the release
note), pushes and publishes a GitHub release with `RunLog.zip`. At launch (and from **RunLog → Check for Updates…**) the app asks GitHub for the latest release (public
repository, no sign-in). When a newer version exists it shows a banner with **Download & Install**: the app
downloads `RunLog.zip`, replaces itself in /Applications (asking for an administrator password only when the
installed copy belongs to another account) and restarts.

## Data repository

The code is public; your data is not. RunLog syncs its data folder with a branch of **your own private
repository** (mine: `AppData`, branch `runlog`). It is a setting: entered when cloning (first launch →
Clone from GitHub…) and shown or changed with **RunLog → Data Repository…**.
