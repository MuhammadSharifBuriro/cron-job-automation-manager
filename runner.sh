#!/usr/bin/env bash
# =============================================================================
#  runner.sh - Execution wrapper for Cron Job Automation Manager
# -----------------------------------------------------------------------------
#  Every job created by cronmgr.sh is scheduled like this:
#
#      15 2 * * *  '/path/to/runner.sh' 3 '/home/user/backup.sh'  # CRONMGR:ID=3
#
#  so cron starts THIS script, and this script:
#     1. records the start time,
#     2. runs the real command,
#     3. captures its exit status,
#     4. appends one line to logs/execution.log:
#
#        2026-12-16 02:15:01 [SUCCESS] job=3 exit=0 duration=2s cmd=/home/user/backup.sh
#        2026-12-16 09:00:01 [FAILED]  job=2 exit=1 duration=0s cmd=/home/user/report.sh
#
#  Exit status 0 = SUCCESS, anything else = FAILED.
#  The command's own output (stdout + stderr) is appended to logs/output/job_<ID>.log
#
#  Usage (normally called by cron, not by hand):
#      runner.sh <job_id> <command string>
# =============================================================================

set -u

# --- Locate our own folder (works even when called through a symlink) --------
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LOG_DIR="$SCRIPT_DIR/logs"
EXEC_LOG="$LOG_DIR/execution.log"
OUT_DIR="$LOG_DIR/output"

# --- Cron starts jobs with a very small PATH; add the usual places -----------
export PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin:${PATH:-}"

# --- Argument check ----------------------------------------------------------
if (( $# < 2 )); then
    echo "Usage: $0 <job_id> <command>" >&2
    exit 2
fi

JOB_ID=$1
COMMAND_LINE=$2

if ! [[ $JOB_ID =~ ^[0-9]+$ ]]; then
    echo "runner.sh: job id must be a number, got '$JOB_ID'" >&2
    exit 2
fi

mkdir -p "$OUT_DIR" || exit 2

# Small helper: current timestamp in the same format used by all logs
timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

# --- Run the job -------------------------------------------------------------
JOB_OUT="$OUT_DIR/job_${JOB_ID}.log"
start_epoch=$(date +%s)

printf '=== %s  job=%s  started ===\n' "$(timestamp)" "$JOB_ID" >> "$JOB_OUT"

cd "$HOME" 2>/dev/null || true          # cron normally starts in $HOME as well
bash -c "$COMMAND_LINE" >> "$JOB_OUT" 2>&1
exit_code=$?                            # <- the exit status we care about

end_epoch=$(date +%s)
duration=$(( end_epoch - start_epoch ))

# --- Decide SUCCESS / FAILED and write the execution log ---------------------
if (( exit_code == 0 )); then
    status="SUCCESS"
else
    status="FAILED"
fi

printf '=== %s  job=%s  finished (exit %s) ===\n' "$(timestamp)" "$JOB_ID" "$exit_code" >> "$JOB_OUT"

# One single printf = one write, so jobs finishing together do not mix lines.
printf '%s [%s] job=%s exit=%s duration=%ss cmd=%s\n' \
    "$(timestamp)" "$status" "$JOB_ID" "$exit_code" "$duration" "$COMMAND_LINE" >> "$EXEC_LOG"

# Pass the job's exit code on to cron
exit "$exit_code"