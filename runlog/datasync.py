"""Keep RunLog's data in git, per the AppData guidelines.

The data folder (default ~/RunLogData) is a clone of the ``runlog`` branch of the
private AppData repository (one data repository for all apps, one branch per app).
Everything in it is text (one JSON file per activity), so there is no binary store
to rebuild after a pull.

- ``commit()`` commits locally after every command; it never touches the network.
- ``sync()`` commits, pulls with rebase (aborting cleanly on conflict), pushes.
- ``status()`` reports unsaved / to push / to pull without touching the network
  (``fetch=True`` asks the remote first).
- ``lock()`` keeps a second RunLog command off the data while one is running.

Not inside iCloud Drive (Desktop/Documents): iCloud and git corrupt each other.
"""
from __future__ import annotations

import contextlib
import json
import os
import subprocess
from pathlib import Path

DATA_REPO = "https://github.com/andreabarsanti-alt/AppData.git"
DATA_BRANCH = "runlog"
DEFAULT_DIR = Path.home() / "RunLogData"
CONFIG = Path.home() / ".config" / "runlog.json"
GIT = "/usr/bin/git" if Path("/usr/bin/git").exists() else "git"

GITIGNORE = """\
# RunLog data: one JSON file per activity. Generated pages and caches stay out.
*.tmp
site/
cache/
.DS_Store
"""


class SyncError(Exception):
    pass


# ── where the data lives ─────────────────────────────────────────────────────

def data_dir() -> Path:
    """$RUNLOG_DATA, else the folder chosen with `runlog.py use`, else ~/RunLogData."""
    if os.environ.get("RUNLOG_DATA"):
        return Path(os.environ["RUNLOG_DATA"]).expanduser()
    if CONFIG.exists():
        with contextlib.suppress(Exception):
            return Path(json.loads(CONFIG.read_text())["data_dir"]).expanduser()
    return DEFAULT_DIR


def choose(folder: Path) -> None:
    CONFIG.parent.mkdir(parents=True, exist_ok=True)
    CONFIG.write_text(json.dumps({"data_dir": str(folder.expanduser().resolve())}, indent=2) + "\n")


# ── git ──────────────────────────────────────────────────────────────────────

def git(root: Path, *args: str) -> str:
    r = subprocess.run([GIT, "-C", str(root), *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise SyncError((r.stderr or r.stdout).strip() or f"git {args[0]} failed")
    return r.stdout


def is_repo(root: Path) -> bool:
    if not (root / ".git").exists():
        return False
    try:
        top = git(root, "rev-parse", "--show-toplevel").strip()
    except SyncError:
        return False
    return Path(top).resolve() == root.resolve()


@contextlib.contextmanager
def lock(root: Path):
    """One RunLog command at a time on the data (.git/runlog.lock holds the pid)."""
    path = root / ".git" / "runlog.lock" if (root / ".git").exists() else None
    if path is None:
        yield
        return
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    except FileExistsError:
        pid = path.read_text().strip()
        alive = pid.isdigit() and _alive(int(pid))
        if alive:
            raise SyncError(f"Another RunLog command (pid {pid}) is using {root}; try again when it ends.")
        path.unlink(missing_ok=True)          # stale lock from a crashed run
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    try:
        os.write(fd, str(os.getpid()).encode())
        os.close(fd)
        yield
    finally:
        path.unlink(missing_ok=True)


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def commit(root: Path, message: str) -> bool:
    """Commit whatever changed. Returns True when a commit was made. Local only."""
    if not is_repo(root):
        return False
    git(root, "add", "-A")
    if not git(root, "status", "--porcelain").strip():
        return False
    git(root, "commit", "-q", "-m", message)
    return True


def status(root: Path, fetch: bool = False) -> dict:
    """{'repo', 'branch', 'changes', 'ahead', 'behind'}; network only when fetch=True."""
    if not is_repo(root):
        return {"repo": False}
    if fetch:
        with contextlib.suppress(SyncError):
            git(root, "fetch", "-q")
    lines = git(root, "status", "--porcelain", "--branch").splitlines()
    head = lines[0] if lines else ""
    s = {"repo": True, "branch": head[3:].split("...")[0], "changes": len(lines) - 1,
         "ahead": 0, "behind": 0}
    for word in ("ahead", "behind"):
        if f"{word} " in head:
            s[word] = int(head.split(f"{word} ")[1].split(",")[0].split("]")[0])
    return s


def describe(s: dict) -> str:
    if not s.get("repo"):
        return "not a git checkout"
    parts = []
    if s["changes"]:
        parts.append(f"{s['changes']} unsaved")
    if s["ahead"]:
        parts.append(f"{s['ahead']} to push")
    if s["behind"]:
        parts.append(f"{s['behind']} to pull")
    return ", ".join(parts) or "up to date"


def sync(root: Path) -> str:
    """Commit, pull --rebase, push. On a failed pull, abort: nothing changes locally."""
    if not is_repo(root):
        raise SyncError(f"{root} is not a git checkout of AppData/{DATA_BRANCH}.")
    commit(root, "Update RunLog data")
    before = git(root, "rev-parse", "HEAD").strip()
    try:
        git(root, "pull", "--rebase", "-q")
    except SyncError as e:
        with contextlib.suppress(SyncError):
            git(root, "rebase", "--abort")
        first = str(e).splitlines()[0] if str(e) else "git pull failed"
        raise SyncError(
            "Pull failed, nothing was changed locally.\n"
            f"  git: {first}\n"
            "  The same activity was changed here and elsewhere; resolve it by hand in the\n"
            "  data folder (git pull --rebase), then run sync again.") from e
    pulled = git(root, "diff", "--name-only", before, "HEAD").split()
    git(root, "push", "-q")
    got = [p for p in pulled if p.startswith("activities/")]
    n = len(got)
    return "Synced" + (f": {n} activit{'y' if n == 1 else 'ies'} came from elsewhere" if n else "")


def clone(dest: Path, url: str = DATA_REPO) -> None:
    """Clone only the runlog branch into dest (missing or empty)."""
    if dest.exists() and any(dest.iterdir()):
        raise SyncError(f"{dest} is not empty.")
    r = subprocess.run([GIT, "clone", "-q", "--branch", DATA_BRANCH, "--single-branch",
                        url, str(dest)], capture_output=True, text=True)
    if r.returncode != 0:
        raise SyncError(r.stderr.strip())
