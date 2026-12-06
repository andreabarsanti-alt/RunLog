# RunLog

macOS app (Swift package in `app/`, AppKit + WKWebView) with the UI in `visualizer/` (plain JS, no
build step). Same architecture as BackupManager. See README.md and docs/DESIGN.md.

- Code: this repo. Work directly on `main` (commit and push there; no feature branches or PRs — the user decided this 2026-12-06).
- Data: AppData repo, branch `runlog`, checkout `~/RunLogData` (follow the app-development-guidelines
  skill). Test on a copy: `git clone ~/RunLogData <scratchpad>/data` and pass `--data`; never the real folder.
- Build: `scripts/build-app.sh`. Check views with `RL_SNAPSHOT=<png> … --route '#/…'`. Snapshots do not show
  Leaflet tiles or canvases (GPU layers); `L_DISABLE_3D` is set while snapshotting so tiles appear; the heat
  canvas still does not — check it with `RL_EVAL` (count painted pixels). Playwright on an `--export` folder,
  or with the bridge mocked to call `--api`, tests the page in Chromium.
- Analysis (`Analysis.swift`) is source-independent; importers produce `Activity` samples. Bump
  `Analysis.version` when results change (invalidates `cache/`).
- Runtastic device moving time is unreliable (runs backwards/freezes): `clean` rebuilds time from the wall
  clock and drops steps > 6.5 m/s. Do not switch best efforts back to device time.
- Personal bests (not "best efforts" in the UI): fastest stretch of each distance inside a session; exclusions
  are user data in `personal-bests.json`.
- Rules: indoor/manual runs and sea swims count only toward total distance; pool swims use 25 m lengths.
- Sources and the export strategy: docs/DATA-SOURCES.md. Apple Health is the source of truth (Watch splits,
  markers, lengths); the main XML is streamed line by line from `unzip -p` (its name is localised).
  Smashrun (Nike Run Club TCX) and Strava fill gaps through overlays (`smashrun/<key>.json`, `strava/<key>.json`,
  applied in that order by `Store.applyOverlay`); a session's analysis cache stamp includes its overlays. A session
  without samples has t0 = 0: overlays use its start (the id) as the time origin. Smashrun rounds starts to the
  minute, so its track is aligned to the session's start. Samples may lack GPS (lat/lon NaN in memory, null in files).
- Releases: `scripts/release.sh <version> "notes"` (tag + GitHub release). The repo is public: `Update.swift` checks the GitHub API without sign-in and Download & Install replaces /Applications/RunLog.app.
- The data repository is a setting (`DataRepo`, UserDefaults `dataRepository`/`dataBranch`; prefilled on this Mac), never a URL in the code.
