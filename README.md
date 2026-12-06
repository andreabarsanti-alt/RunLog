# RunLog

A local, Strava-like view of my runs and swims. Exports are imported into a
git-tracked data folder; a build writes one static page (`site/index.html`, data
embedded) that opens from disk on the Mac or a phone. Python 3, no dependencies.

    python3 runlog.py import --runtastic ~/Desktop/export-20261203-000   # merge + commit
    python3 runlog.py build --open                                      # write and open the page
    python3 runlog.py status [--fetch]                                  # unsaved / to push / to pull
    python3 runlog.py sync                                              # commit, pull --rebase, push

## Data and sync
Code is here (`main`); data is the `runlog` branch of the private
[AppData](https://github.com/andreabarsanti-alt/AppData) repository, checked out at
`~/RunLogData` (not under Desktop/Documents: iCloud and git do not mix).

- `activities/<year>/<date>_<time>_<source>_<id>.json`: one text file per activity with
  its GPS samples, one per line. The name holds the natural key (source + id), so an
  import is a merge: new activities are added, identical ones skipped, changed ones replaced.
- Every command commits locally (no network). `sync` commits, pulls with rebase, pushes;
  if the pull fails it aborts the rebase and reports that nothing changed locally.
  Conflicts are never resolved automatically.
- One command at a time on the data (`.git/runlog.lock`).
- On a new Mac: `runlog.py clone` (AppData, branch `runlog`, single branch) or
  `runlog.py use <folder>`. The choice is kept in `~/.config/runlog.json`;
  `$RUNLOG_DATA` overrides it.

## Sources
- **Runtastic / adidas Running** export folder (`runlog/runtastic.py`): prototype data, 2018–2019.
- **Apple Health** `export.zip` (planned): runs and pool/sea swims. Apple offers no
  Mac or web API, so data comes from Health on the iPhone → profile → Export All Health Data.

## What counts where
| | Total km | Best efforts | Intervals | Heatmap |
|---|---|---|---|---|
| Outdoor GPS run | ✓ | ✓ | ✓ | ✓ |
| Indoor / manual run | ✓ | | | |
| Pool swim (25 m lengths) | ✓ | ✓ (whole lengths) | ✓ | |
| Sea swim | ✓ | | | |

## Analysis (`runlog/analysis.py`, source-independent)
- `clean_stream`: wall-clock time minus real pauses; steps faster than 6.5 m/s are
  glitches (GPS jumps, a bike/car stretch) and no best effort may span one.
- `best_efforts`: fastest exact-distance window anywhere in a run (400 m … marathon).
- `detect_intervals`: smoothed pace → Otsu fast/slow split on running speeds
  (walk breaks excluded) → reps grouped by length (±15 %), snapped to standard
  distances; needs ≥ 3 similar reps, reps ≥ 20 % faster than the jog, and at most
  55 % of the run fast.

`site/` holds personal GPS data and is not committed: keep it out of public places.
