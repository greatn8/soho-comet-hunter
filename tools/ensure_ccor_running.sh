#!/usr/bin/env bash
# Recover an opted-in CCOR watcher without touching the C3 hunter.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="${COMET_PROJECT:-$HOME/comethunting/comet_hunter_native_cuda_v7_archive}"
SOURCE="${COMET_CCOR_REVIEW_SOURCE:-$PROJECT/results/ccor/ccor.json}"
LOG="$PROJECT/logs/ccor_hunter.log"
HUNTER="$ROOT/tools/ccor_hunter.py"
SESSION="comet_ccor"
MAX_AGE="${COMET_CCOR_MAX_STALE_SECONDS:-7200}"

if [[ "${COMET_CCOR_AUTO_RECOVER:-1}" != "1" ]]; then
  echo "[INFO] CCOR auto-recovery disabled."
  exit 0
fi
# The persisted experimental review file is the opt-in marker. This must
# never start a new CCOR service just because the dashboard has static data.
if [[ ! -f "$SOURCE" ]]; then
  echo "[INFO] No local CCOR results; watcher was not enabled here."
  exit 0
fi
if [[ "$(hostname -s)" != "bourbaki" ]]; then
  echo "[INFO] CCOR watcher belongs on Bourbaki; skipping this host."
  exit 0
fi
if ! [[ "$MAX_AGE" =~ ^[0-9]+$ ]] || (( MAX_AGE < 900 )); then
  echo "[ERROR] CCOR stale threshold must be at least 900 seconds." >&2
  exit 1
fi

state="$(python3 - "$SOURCE" "$MAX_AGE" <<'PY'
import datetime as dt, json, sys
try:
    data=json.load(open(sys.argv[1],encoding="utf-8"))
    if data.get("mode")!="EXPERIMENTAL_REVIEW_ONLY":
        raise ValueError("Not an opted-in CCOR review")
    updated=dt.datetime.fromisoformat(data["generated_at"].replace("Z","+00:00"))
    if updated.tzinfo is None:
        raise ValueError("CCOR update time lacks UTC offset")
    age=(dt.datetime.now(dt.timezone.utc)-updated).total_seconds()
    print("STALE" if age>int(sys.argv[2]) else "FRESH")
except (OSError,ValueError,TypeError,KeyError):
    print("INVALID")
PY
)"
if [[ "$state" == "INVALID" ]]; then
  echo "[WARN] Invalid CCOR opt-in data; refusing automatic restart." >&2
  exit 1
fi
if [[ ! -f "$HUNTER" ]] || ! python3 -c 'import numpy, PIL' >/dev/null 2>&1 ||
   ! command -v tmux >/dev/null 2>&1; then
  echo "[WARN] CCOR code, dependencies, or tmux missing; cannot recover." >&2
  exit 1
fi

mkdir -p "$PROJECT/state" "$PROJECT/logs"
exec 8>"$PROJECT/state/.ccor_recover.lock"
if ! flock -n 8; then
  echo "[INFO] Another CCOR recovery check is running."
  exit 0
fi

hunter_running() {
  python3 - "$PROJECT" <<'PY'
import os, pathlib, sys
project=os.path.realpath(sys.argv[1])
for entry in pathlib.Path("/proc").glob("[0-9]*/cmdline"):
    try:
        args=[os.fsdecode(x) for x in entry.read_bytes().split(b"\0") if x]
    except (OSError,PermissionError):
        continue
    if not args or not os.path.basename(args[0]).startswith("python"):
        continue
    if not any(os.path.basename(arg)=="ccor_hunter.py" for arg in args[1:5]):
        continue
    if "--project" not in args:
        continue
    idx=args.index("--project")
    if idx+1<len(args) and os.path.realpath(args[idx+1])==project:
        sys.exit(0)
sys.exit(1)
PY
}

if [[ "${1:-}" == "--check-only" ]]; then
  if hunter_running; then
    echo "[OK] CCOR watcher running; result is $state."
    exit 0
  fi
  echo "[WARN] CCOR watcher missing; result is $state." >&2
  exit 1
fi

if hunter_running; then
  if [[ "$state" == "FRESH" ]]; then
    echo "[OK] CCOR watcher running and publishing recent results."
    exit 0
  fi
  # Only restart the dedicated session; never terminate an unrelated CCOR
  # process started outside the session or start a second collector beside it.
  if ! tmux has-session -t "$SESSION" 2>/dev/null; then
    echo "[WARN] CCOR result stale but active watcher is outside $SESSION; manual check needed." >&2
    exit 1
  fi
  echo "[WARN] CCOR result stale; restarting its dedicated tmux session."
  tmux kill-session -t "$SESSION"
  sleep 2
  if hunter_running; then
    echo "[ERROR] Old CCOR process still running; refusing a duplicate." >&2
    exit 1
  fi
elif tmux has-session -t "$SESSION" 2>/dev/null; then
  tmux kill-session -t "$SESSION"
fi

echo "[WARN] CCOR watcher missing or stale; starting the opted-in review collector."
printf -v launch 'cd %q && exec python3 %q --project %q --poll-seconds 920 >> %q 2>&1' \
  "$ROOT" "$HUNTER" "$PROJECT" "$LOG"
# Do not let the detached tmux server inherit the recovery flock.
tmux new-session -d -s "$SESSION" "bash -lc $(printf '%q' "$launch")" 8>&-
sleep 2
if hunter_running; then
  echo "[OK] CCOR watcher recovered in tmux session $SESSION."
else
  echo "[ERROR] CCOR watcher exited immediately; check $LOG." >&2
  exit 1
fi
