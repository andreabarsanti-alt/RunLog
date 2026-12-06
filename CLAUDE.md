# RunLog

Local Strava-like log of runs and swims (Python 3 stdlib only). See README.md.

- Code: this repo, `main`; code changes go on a feature branch.
- Data: AppData repo, branch `runlog`, checkout `~/RunLogData` (follow the
  app-development-guidelines skill). Test against throwaway copies: point
  `RUNLOG_DATA` at a clone of a bare repo in the scratchpad, never the real folder.
- Importers (`runlog/runtastic.py`, Apple Health planned) produce normalised
  activities; `runlog/store.py` writes them; `runlog/analysis.py` is source-independent;
  `runlog/site.py` + `template.html` render the page.
- Runtastic device moving time is unreliable (runs backwards/freezes): `clean_stream`
  rebuilds time from wall clock. Don't switch best efforts back to device time.
- Rules: indoor/manual runs and sea swims count only toward total km; pool swims use
  25 m lengths.
