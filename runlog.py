#!/usr/bin/env python3
"""RunLog: a local Strava-like log of runs and swims.

    runlog.py import --runtastic ~/Desktop/export-20261203-000   # merge an export, commit
    runlog.py build [--open]                                    # write site/index.html
    runlog.py status [--fetch]                                  # unsaved / to push / to pull
    runlog.py sync                                              # commit, pull --rebase, push
    runlog.py clone [--dir DIR]                                 # first launch on a Mac
    runlog.py use DIR                                           # or point at an existing folder

Data lives in the `runlog` branch of AppData, checked out at ~/RunLogData
(override with `use` or $RUNLOG_DATA). See README.md.
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

from runlog import datasync, runtastic, site, store
from runlog.datasync import SyncError

APP_DIR = Path(__file__).resolve().parent


def need_data(root: Path) -> None:
    if datasync.is_repo(root):
        return
    sys.exit(
        f"No RunLog data folder at {root}.\n"
        f"  Clone from GitHub:  runlog.py clone            "
        f"({datasync.DATA_REPO}, branch {datasync.DATA_BRANCH})\n"
        f"  Choose a folder:    runlog.py use <folder>")


def cmd_import(args, root):
    need_data(root)
    acts, label = [], []
    for d in args.runtastic:
        acts += list(runtastic.load(d.expanduser()))
        label.append(f"Runtastic export {d.name}")
    if not acts:
        sys.exit("Nothing to import: give --runtastic <folder>.")
    with datasync.lock(root):
        c = store.merge(root, acts)
        msg = f"Import {', '.join(label)}: {c['new']} new, {c['updated']} updated"
        made = datasync.commit(root, msg)
    print(f"{c['new']} new, {c['updated']} updated, {c['same']} already there"
          + (" — committed" if made else " — nothing to commit"))


def cmd_build(args, root):
    need_data(root)
    acts = store.load_all(root)
    page = site.build(acts, args.out)
    if args.intervals:
        print("\n".join(site.interval_summary(acts)))
    km = sum(a["dist"] for a in acts) / 1000
    print(f"{len(acts)} activities, {km:,.0f} km -> {page} ({page.stat().st_size // 1024} KB)")
    if args.open:
        subprocess.run(["open", str(page)])


def cmd_status(args, root):
    s = datasync.status(root, fetch=args.fetch)
    print(f"{root}: {datasync.describe(s)}" + (f" (branch {s['branch']})" if s.get("repo") else ""))


def cmd_sync(args, root):
    need_data(root)
    with datasync.lock(root):
        print(datasync.sync(root))
    cmd_status(argparse.Namespace(fetch=False), root)


def cmd_clone(args, root):
    dest = (args.dir or root).expanduser()
    datasync.clone(dest, args.url)
    datasync.choose(dest)
    print(f"Cloned {datasync.DATA_BRANCH} into {dest}; {len(store.files(dest))} activities.")


def cmd_use(args, root):
    folder = args.folder.expanduser()
    if not datasync.is_repo(folder):
        sys.exit(f"{folder} is not a git checkout of AppData/{datasync.DATA_BRANCH}.")
    datasync.choose(folder)
    print(f"Using {folder}")


def main():
    ap = argparse.ArgumentParser(description="RunLog")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("import", help="merge an export into the data and commit")
    p.add_argument("--runtastic", type=Path, action="append", default=[])
    p.set_defaults(fn=cmd_import)
    p = sub.add_parser("build", help="write the static page")
    p.add_argument("--out", type=Path, default=APP_DIR / "site")
    p.add_argument("--open", action="store_true")
    p.add_argument("--intervals", action="store_true", help="print detected interval sessions")
    p.set_defaults(fn=cmd_build)
    p = sub.add_parser("status", help="unsaved / to push / to pull")
    p.add_argument("--fetch", action="store_true", help="ask GitHub first")
    p.set_defaults(fn=cmd_status)
    sub.add_parser("sync", help="commit, pull --rebase, push").set_defaults(fn=cmd_sync)
    p = sub.add_parser("clone", help="clone the runlog branch of AppData")
    p.add_argument("--dir", type=Path)
    p.add_argument("--url", default=datasync.DATA_REPO)
    p.set_defaults(fn=cmd_clone)
    p = sub.add_parser("use", help="use an existing data folder")
    p.add_argument("folder", type=Path)
    p.set_defaults(fn=cmd_use)
    args = ap.parse_args()
    try:
        args.fn(args, datasync.data_dir())
    except SyncError as e:
        sys.exit(str(e))


if __name__ == "__main__":
    main()
