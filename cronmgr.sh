#!/usr/bin/env bash
# =============================================================================
#  cronmgr.sh - Cron Job Automation Manager (GUI version, uses zenity)
# -----------------------------------------------------------------------------
#  OS Lab project: menu-driven system to schedule, edit, remove and view cron
#  jobs, with input validation and logging of manager actions and executed tasks.
#
#  Features
#    * Add / Edit / Remove / View cron jobs through zenity dialogs
#    * Validation of the 5 schedule fields (minute hour day month weekday)
#      - supports  *   lists (1,15)   ranges (1-5)   steps (*/5, 10-30/5)
#    * Validation of the command / script (exists, is executable)
#    * Unique job IDs and duplicate-job detection
#    * Timestamped backup of the crontab before EVERY change
#    * Reads the crontab with `crontab -l`, writes it with `crontab -`
#    * Jobs run through runner.sh, which logs SUCCESS / FAILED to execution.log
#    * Manager actions and errors are logged to cronmgr.log (viewable in GUI)
#
#  Files (all created next to this script):
#    runner.sh              execution wrapper (must be in the same folder)
#    logs/cronmgr.log       what the manager did / which errors happened
#    logs/execution.log     result of every executed job (SUCCESS / FAILED)
#    logs/output/job_N.log  stdout + stderr of job N
#    backups/               crontab_<date>_<time>.bak copies
#
#  How a job is stored in the crontab (one line per job):
#    15 2 * * * '/path/runner.sh' 3 '/home/user/backup.sh' # CRONMGR:ID=3
#    ^schedule^ ^wrapper^         ^id^ ^command (quoted)^   ^tag = managed job^
#  Lines without the CRONMGR tag are never touched.
#
#  Requirements (Fedora):  sudo dnf install zenity cronie
#                          sudo systemctl enable --now crond
# =============================================================================

# --- Windows safety: if this file was saved with CRLF line endings, fix it and restart ---
if [[ ${BASH_SOURCE[0]} == "$0" ]] && grep -q $'\r' "$0" 2>/dev/null; then sed -i 's/\r$//' "$0" "$(dirname "$0")/runner.sh" 2>/dev/null; exec bash "$0" "$@"; fi # CRLF fix

# NOTE: no "set -e" on purpose. A cancelled dialog returns a non-zero status and
# must never terminate the program; every important step checks its own result.
set -u
shopt -u patsub_replacement 2>/dev/null   # bash 5.2+: keep "&" literal in ${var//x/&y}

# =============================================================================
#  1. CONFIGURATION
# =============================================================================
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
RUNNER="$SCRIPT_DIR/runner.sh"
LOG_DIR="$SCRIPT_DIR/logs"
BACKUP_DIR="$SCRIPT_DIR/backups"
MANAGER_LOG="$LOG_DIR/cronmgr.log"
EXEC_LOG="$LOG_DIR/execution.log"
ID_FILE="$LOG_DIR/.last_job_id"        # remembers the highest ID ever used
APP_TITLE="Cron Job Automation Manager"
TAG="CRONMGR"                          # marker that identifies managed lines
MAX_BACKUPS=50                         # keep only the newest N backups
LOG_VIEW_LINES=1000                    # how many log lines the viewer shows

# Global state used between functions
LINES=()                # current crontab, one array element per line
J_IDX=() J_ID=() J_SCHED=() J_CMD=()   # managed jobs found in LINES
VALIDATION_ERROR=""     # last validation message
JOB_SCHEDULE=""; JOB_CMD=""            # output of parse_job_line

# =============================================================================
#  2. LOGGING  (cronmgr.log)
# =============================================================================
# log_msg <LEVEL> <message>      LEVEL: INFO | ACTION | WARN | ERROR
log_msg() {
    local level=$1; shift
    mkdir -p "$LOG_DIR" 2>/dev/null
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >> "$MANAGER_LOG"
}

# =============================================================================
#  3. GUI HELPERS (thin wrappers around zenity)
# =============================================================================
# zen : runs zenity and keeps its own error messages in logs/zenity_errors.log
# (so a dialog that fails to open can be diagnosed with: cat logs/zenity_errors.log)
zen() {
    mkdir -p "$LOG_DIR" 2>/dev/null
    zenity "$@" 2>> "$LOG_DIR/zenity_errors.log"
}

# zenity treats --text as Pango markup, so < > & must be escaped.
escape_markup() {
    local s=$1
    s=${s//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}
    printf '%s' "$s"
}

# Error dialog + entry in cronmgr.log
gui_error() {
    log_msg ERROR "$1"
    zen --error --title="$APP_TITLE - Error" --width=450 \
        --text="$(escape_markup "$1")" 2>/dev/null
}

gui_info() {
    zen --info --title="$APP_TITLE" --width=400 \
        --text="$(escape_markup "$1")" 2>/dev/null
}

gui_warning() {
    log_msg WARN "$1"
    zen --warning --title="$APP_TITLE - Warning" --width=450 \
        --text="$(escape_markup "$1")" 2>/dev/null
}

# Yes/No question. Returns 0 for the OK button.
gui_confirm() {   # $1 = text, $2 = OK button label
    zen --question --title="$APP_TITLE" --width=450 \
        --ok-label="${2:-Yes}" --cancel-label="Cancel" \
        --text="$(escape_markup "$1")" 2>/dev/null
}

# =============================================================================
#  4. VALIDATION
# =============================================================================
# Every validate_* function returns 0 if OK, 1 if invalid and then sets
# VALIDATION_ERROR to a human readable reason.

# validate_field <value> <min> <max> <label>
# Accepts: *   N   N-M   */S   N-M/S   and comma separated lists of those.
validate_field() {
    local value=$1 min=$2 max=$3 label=$4
    local -a parts
    local part base step lo hi

    if [[ -z $value ]]; then
        VALIDATION_ERROR="The $label field is empty."; return 1
    fi

    # "1,,2", ",1" and "1," are invalid (read -a would silently drop the last one)
    if [[ $value == ,* || $value == *, || $value == *,,* ]]; then
        VALIDATION_ERROR="The $label field '$value' has an empty item in its list."; return 1
    fi

    IFS=',' read -r -a parts <<< "$value"

    for part in "${parts[@]}"; do
        step=""
        # --- optional step part: base/step ---
        if [[ $part == */* ]]; then
            base=${part%%/*}
            step=${part#*/}
            if ! [[ $step =~ ^[0-9]{1,3}$ ]] || (( 10#$step < 1 || 10#$step > max )); then
                VALIDATION_ERROR="Invalid step '$step' in $label '$part' (allowed: 1-$max)."
                return 1
            fi
        else
            base=$part
        fi

        # --- base part: *  or  N-M  or  N ---
        if [[ $base == "*" ]]; then
            continue
        elif [[ $base =~ ^([0-9]{1,3})-([0-9]{1,3})$ ]]; then
            lo=$(( 10#${BASH_REMATCH[1]} ))
            hi=$(( 10#${BASH_REMATCH[2]} ))
            if (( lo < min || hi > max )); then
                VALIDATION_ERROR="Invalid $label range '$part' (allowed: $min-$max)."
                return 1
            fi
            if (( lo > hi )); then
                VALIDATION_ERROR="Invalid $label range '$part' (start is greater than end)."
                return 1
            fi
        elif [[ $base =~ ^[0-9]{1,3}$ ]]; then
            if [[ -n $step ]]; then
                VALIDATION_ERROR="Invalid $label '$part': a single number cannot have a step (use * or a range)."
                return 1
            fi
            lo=$(( 10#$base ))
            if (( lo < min || lo > max )); then
                VALIDATION_ERROR="Invalid $label '$base' (allowed: $min-$max)."
                return 1
            fi
        else
            VALIDATION_ERROR="Invalid $label value '$part' (only numbers, *, lists, ranges and steps are allowed)."
            return 1
        fi
    done
    return 0
}

# validate_schedule "<min> <hour> <day> <month> <weekday>"
validate_schedule() {
    local -a f
    read -r -a f <<< "$1"          # splits on spaces; does NOT expand the *

    if (( ${#f[@]} != 5 )); then
        VALIDATION_ERROR="A schedule needs exactly 5 fields (minute hour day month weekday), but ${#f[@]} were entered."
        return 1
    fi
    validate_field "${f[0]}" 0 59 "minute"  || return 1
    validate_field "${f[1]}" 0 23 "hour"    || return 1
    validate_field "${f[2]}" 1 31 "day"     || return 1
    validate_field "${f[3]}" 1 12 "month"   || return 1
    validate_field "${f[4]}" 0 7  "weekday" || return 1
    return 0
}

# validate_command "<command or script path with arguments>"
# Checks the FIRST word: it must be an existing, executable file or a program
# found in PATH, and the whole line must be valid shell syntax.
validate_command() {
    local cmd=$1 first

    if [[ -z ${cmd//[[:space:]]/} ]]; then
        VALIDATION_ERROR="The command is empty."; return 1
    fi
    if [[ $cmd == *$'\n'* || $cmd == *$'\r'* ]]; then
        VALIDATION_ERROR="The command must be a single line."; return 1
    fi

    read -r first _ <<< "$cmd"
    first=${first/#\~/$HOME}                      # expand a leading ~

    # Things like  VAR=x cmd,  "quoted cmd",  $(...)  cannot be checked reliably
    if [[ $first == *=* || $first == [\"\'\$\(]* ]]; then
        VALIDATION_ERROR="The command must start with a program or script path ('$first' cannot be checked). Put complex commands inside a script file."
        return 1
    fi

    if [[ $first == */* ]]; then
        if [[ $first != /* ]]; then
            VALIDATION_ERROR="Please use the full path of the script ('$first' is relative; cron runs from your home folder)."
            return 1
        fi
        if [[ ! -e $first ]]; then
            VALIDATION_ERROR="Script not found: $first"; return 1
        fi
        if [[ -d $first ]]; then
            VALIDATION_ERROR="'$first' is a directory, not a script."; return 1
        fi
        if [[ ! -x $first ]]; then
            VALIDATION_ERROR="'$first' is not executable. Run: chmod +x $first"; return 1
        fi
    else
        if ! type -P -- "$first" > /dev/null 2>&1; then
            VALIDATION_ERROR="Program '$first' was not found in PATH."; return 1
        fi
    fi

    # Finally let bash check the syntax (catches unbalanced quotes, "|" at the end, ...)
    if ! bash -n -c "$cmd" 2> /dev/null; then
        VALIDATION_ERROR="The command has a shell syntax error (check quotes, brackets and pipes)."
        return 1
    fi
    return 0
}

# Trim and collapse whitespace:  "  0   2 *  * * " -> "0 2 * * *"
normalize_spaces() {
    local -a w
    read -r -a w <<< "$1"
    printf '%s' "${w[*]}"
}

# =============================================================================
#  5. CRONTAB ACCESS  (crontab -l  /  crontab -)  AND BACKUPS
# =============================================================================
# load_crontab : fills the LINES array from `crontab -l`.
# A missing crontab is normal (empty list). Any other failure aborts so that
# we never overwrite a crontab we could not read.
load_crontab() {
    local out rc
    out=$(crontab -l 2>&1); rc=$?
    if (( rc != 0 )); then
        if [[ $out == *"no crontab"* ]]; then
            LINES=(); return 0
        fi
        gui_error "Could not read the crontab: $out"
        return 1
    fi
    if [[ -z $out ]]; then LINES=(); else mapfile -t LINES <<< "$out"; fi
    return 0
}

# backup_crontab : saves the CURRENT crontab to backups/crontab_<date>_<time>.bak
backup_crontab() {
    local file base n=1
    mkdir -p "$BACKUP_DIR" || { gui_error "Cannot create backup folder $BACKUP_DIR"; return 1; }
    base="$BACKUP_DIR/crontab_$(date '+%Y%m%d_%H%M%S')"
    file="$base.bak"
    while [[ -e $file ]]; do          # two changes in the same second: never overwrite
        file="${base}_$((n++)).bak"
    done
    crontab -l > "$file" 2>/dev/null     # empty file if there was no crontab yet
    if [[ ! -f $file ]]; then
        gui_error "Backup failed - nothing was changed."
        return 1
    fi
    log_msg INFO "Crontab backup saved: $file"

    # keep only the newest MAX_BACKUPS files
    ls -1t "$BACKUP_DIR"/crontab_*.bak 2>/dev/null | tail -n +$((MAX_BACKUPS + 1)) \
        | while read -r old; do rm -f -- "$old"; done
    return 0
}

# save_crontab : installs the LINES array with `crontab -`
save_crontab() {
    local err
    if err=$(printf '%s\n' "${LINES[@]}" | crontab - 2>&1); then
        return 0
    fi
    gui_error "Could not write the crontab: $err"
    return 1
}

# =============================================================================
#  6. JOB LINES: BUILD / PARSE / LOOK-UP
# =============================================================================
# build_line <id> <schedule> <command>  -> prints the crontab line
# The command is wrapped in single quotes (an embedded ' becomes '\'') and a
# % is escaped as \% because cron treats a bare % as a newline.
build_line() {
    local id=$1 sched=$2 cmd=$3 sq="'" q
    q=${cmd//$sq/$sq\\$sq$sq}
    q=${q//%/\\%}
    printf "%s '%s' %s '%s' # %s:ID=%s" "$sched" "$RUNNER" "$id" "$q" "$TAG" "$id"
}

# parse_job_line <line> : returns 0 if it is a managed job line and sets
# JOB_ID, JOB_SCHEDULE and JOB_CMD. Other lines (comments, foreign jobs) -> 1.
parse_job_line() {
    local line=$1 re sq="'" cmd
    local ws='[[:space:]]+' nws='([^[:space:]]+)'
    re="^${nws}${ws}${nws}${ws}${nws}${ws}${nws}${ws}${nws}${ws}'[^']*'${ws}([0-9]+)${ws}'(.*)'${ws}#${ws}${TAG}:ID=([0-9]+)\$"
    [[ $line =~ $re ]] || return 1
    [[ ${BASH_REMATCH[6]} == "${BASH_REMATCH[8]}" ]] || return 1

    JOB_ID=${BASH_REMATCH[6]}
    JOB_SCHEDULE="${BASH_REMATCH[1]} ${BASH_REMATCH[2]} ${BASH_REMATCH[3]} ${BASH_REMATCH[4]} ${BASH_REMATCH[5]}"
    cmd=${BASH_REMATCH[7]}
    cmd=${cmd//$sq\\$sq$sq/$sq}       # '\''  ->  '
    cmd=${cmd//\\%/%}                 # \%    ->  %
    JOB_CMD=$cmd
    return 0
}

# no_jobs_message <text> : tells the user there are no jobs; if the crontab holds
# CRONMGR lines that cannot be read (damaged), shows them instead of an empty list.
no_jobs_message() {
    local l bad=0 first=""
    for l in "${LINES[@]}"; do
        if [[ $l == *"$TAG"* ]] && ! parse_job_line "$l"; then
            (( bad++ )); [[ -z $first ]] && first=$l
        fi
    done
    if (( bad > 0 )); then
        gui_warning "$bad job line(s) in your crontab are damaged and cannot be read (probably created by an older or Windows-CRLF version).

First damaged line:
$first

Fix: open a terminal, run  crontab -r  (removes ALL cron jobs) and add your jobs again."
    else
        gui_info "$1"
    fi
}

# collect_jobs : scans LINES and fills J_IDX / J_ID / J_SCHED / J_CMD
collect_jobs() {
    local i
    J_IDX=(); J_ID=(); J_SCHED=(); J_CMD=()
    for i in "${!LINES[@]}"; do
        if parse_job_line "${LINES[i]}"; then
            J_IDX+=("$i"); J_ID+=("$JOB_ID"); J_SCHED+=("$JOB_SCHEDULE"); J_CMD+=("$JOB_CMD")
        fi
    done
}

# job_position <id> : prints the position of the job inside the J_* arrays
job_position() {
    local k
    for k in "${!J_ID[@]}"; do
        if [[ ${J_ID[k]} == "$1" ]]; then printf '%s' "$k"; return 0; fi
    done
    return 1
}

# next_job_id : sets NEW_ID = highest ID (crontab or ID file) + 1.
# The ID file stops an ID from being reused after a job was removed.
# (Sets a global variable instead of printing, so no sub-shell is needed.)
NEW_ID=""
next_job_id() {
    local max=0 k v saved=0
    for k in "${!J_ID[@]}"; do
        v=${J_ID[$k]}
        if [[ $v =~ ^[0-9]+$ ]] && (( 10#$v > max )); then max=$(( 10#$v )); fi
    done
    if [[ -r $ID_FILE ]]; then
        read -r saved < "$ID_FILE" || true
        saved=${saved//[^0-9]/}                    # keep digits only
        [[ -n $saved ]] || saved=0
    fi
    if (( 10#$saved > max )); then max=$(( 10#$saved )); fi
    NEW_ID=$(( max + 1 ))
}

# duplicate_of <schedule> <command> [ignore_id] : prints the ID of an existing
# job with the same schedule AND command (returns 0 if found).
duplicate_of() {
    local k
    for k in "${!J_ID[@]}"; do
        [[ ${J_ID[k]} == "${3:-}" ]] && continue
        if [[ ${J_SCHED[k]} == "$1" && ${J_CMD[k]} == "$2" ]]; then
            printf '%s' "${J_ID[k]}"; return 0
        fi
    done
    return 1
}

# last_run_status <id> : short text taken from the newest execution.log line
last_run_status() {
    local line status code
    if [[ ! -f $EXEC_LOG ]]; then printf 'not run yet'; return; fi
    line=$(grep -E "^.{19} \[[A-Z]+\] job=$1 " "$EXEC_LOG" | tail -n 1)
    if [[ -z $line ]]; then printf 'not run yet'; return; fi
    status=$(sed -E 's/^[^[]*\[([A-Z]+)\].*/\1/' <<< "$line")
    code=$(sed -nE 's/.* exit=([0-9]+) .*/\1/p' <<< "$line")
    printf '%s (exit %s) at %s' "$status" "$code" "${line:0:19}"
}

# =============================================================================
#  7. INPUT DIALOGS (friendly choices + validation loops)
# =============================================================================
# describe_schedule "<5 fields>" : plain-English meaning of common schedules
describe_schedule() {
    local -a f
    local m h d mo w n time
    local -a days=(Sunday Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
    local -a months=("" January February March April May June July August September October November December)
    local num='^[0-9]+$' step='^\*/([0-9]+)$'
    read -r -a f <<< "$1"
    m=${f[0]:-}; h=${f[1]:-}; d=${f[2]:-}; mo=${f[3]:-}; w=${f[4]:-}

    if [[ $m == "*" && $h == "*" && $d == "*" && $mo == "*" && $w == "*" ]]; then
        printf 'every minute'
    elif [[ $m =~ $step && $h == "*" && $d == "*" && $mo == "*" && $w == "*" ]]; then
        n=${BASH_REMATCH[1]}
        if (( n == 1 )); then printf 'every minute'; else printf 'every %s minutes' "$n"; fi
    elif [[ $m =~ $num && $h == "*" && $d == "*" && $mo == "*" && $w == "*" ]]; then
        printf 'every hour at minute %s' "$((10#$m))"
    elif [[ $m =~ $num && $h =~ $num && $mo == "*" ]]; then
        time=$(printf '%02d:%02d' "$((10#$h))" "$((10#$m))")
        if   [[ $d == "*" && $w == "*" ]];      then printf 'every day at %s' "$time"
        elif [[ $d == "*" && $w =~ $num ]];     then printf 'every %s at %s' "${days[$((10#$w))]}" "$time"
        elif [[ $d =~ $num && $w == "*" ]];     then printf 'on day %s of every month at %s' "$((10#$d))" "$time"
        else printf 'custom schedule'; fi
    elif [[ $m =~ $num && $h =~ $num && $d =~ $num && $mo =~ $num && $w == "*" && $((10#$mo)) -ge 1 && $((10#$mo)) -le 12 ]]; then
        printf 'every year on %s %s at %02d:%02d' "$((10#$d))" "${months[$((10#$mo))]}" "$((10#$h))" "$((10#$m))"
    else
        printf 'custom schedule'
    fi
}

# ask_time : asks for HH:MM (24 h) and prints "<minute> <hour>". Returns 1 on cancel.
ask_time() {
    local value default=${1:-09:00} hh mm
    while true; do
        value=$(zen --entry --title="$APP_TITLE - Time" --width=420 \
            --text="At what time should it run?
Use 24-hour format HH:MM   (09:00 = 9 AM, 14:30 = 2:30 PM)" \
            --entry-text="$default" 2>/dev/null) || return 1
        value=${value//[[:space:]]/}
        if [[ $value =~ ^([0-9]{1,2}):([0-9]{2})$ ]]; then
            hh=$((10#${BASH_REMATCH[1]})); mm=$((10#${BASH_REMATCH[2]}))
            if (( hh <= 23 && mm <= 59 )); then printf '%s %s' "$mm" "$hh"; return 0; fi
        fi
        gui_error "Invalid time '$value'. Please use HH:MM, for example 09:00 or 14:30."
        default=$value
    done
}

# ask_weekday : prints the cron weekday number (0=Sunday ... 6=Saturday)
ask_weekday() {
    local day
    day=$(zen --list --radiolist --title="$APP_TITLE - Day of the week" --width=360 --height=400 \
        --text="On which day of the week?" --column="Select" --column="Day" \
        TRUE Monday FALSE Tuesday FALSE Wednesday FALSE Thursday FALSE Friday \
        FALSE Saturday FALSE Sunday 2>/dev/null) || return 1
    case $day in
        Sunday) printf 0 ;;  Monday) printf 1 ;;   Tuesday) printf 2 ;;  Wednesday) printf 3 ;;
        Thursday) printf 4 ;; Friday) printf 5 ;;  Saturday) printf 6 ;;  *) return 1 ;;
    esac
}

# ask_date <text> : shows a CALENDAR and prints "<day> <month>" of the picked date
ask_date() {
    local out
    out=$(zen --calendar --title="$APP_TITLE - Pick a date" --text="$1" \
        --date-format="%Y-%m-%d" 2>/dev/null) || return 1
    [[ $out =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] || return 1
    printf '%s %s' "$((10#${BASH_REMATCH[3]}))" "$((10#${BASH_REMATCH[2]}))"
}

# ask_custom_schedule <default> : advanced users type the 5 cron fields
ask_custom_schedule() {
    local value default=${1:-"*/5 * * * *"}
    while true; do
        value=$(zen --entry --title="$APP_TITLE - Custom schedule" --width=520 \
            --text="Type the schedule as 5 fields:
minute (0-59)  hour (0-23)  day (1-31)  month (1-12)  weekday (0-7)

Examples:   */5 * * * *    (every 5 minutes)
                   15 2 * * *     (daily at 02:15)
                   0 9 * * 1-5    (weekdays at 09:00)" \
            --entry-text="$default" 2>/dev/null) || return 1
        value=$(normalize_spaces "$value")
        if validate_schedule "$value"; then
            printf '%s' "$value"; return 0
        fi
        gui_error "Invalid schedule: $VALIDATION_ERROR"
        default=$value
    done
}

# prompt_schedule [current] : friendly "how often?" chooser. Prints the 5-field
# schedule. Returns 1 if the user cancels. Cancelling a sub-dialog goes back.
prompt_schedule() {
    local current=${1:-} choice value t d dm mo m h first=TRUE
    local -a rows=("Every minute (good for testing)" "Every 5 minutes" "Every hour"
                   "Every day at a chosen time" "Every week on a chosen day"
                   "Every month on a date (pick from calendar)"
                   "On a chosen date (calendar, repeats every year)" "Custom (type the 5 cron fields)")
    local -a args=()
    [[ -n $current ]] && rows=("Keep current: $(describe_schedule "$current")" "${rows[@]}")
    for choice in "${rows[@]}"; do
        args+=("$first" "$choice"); first=FALSE
    done

    while true; do
        choice=$(zen --list --radiolist --title="$APP_TITLE - How often?" --width=480 --height=420 \
            --text="How often should this job run?" --column="Select" --column="Choose one" \
            "${args[@]}" 2>/dev/null) || return 1
        case $choice in
            "Keep current"*) printf '%s' "$current"; return 0 ;;
            "Every minute"*) value="* * * * *" ;;
            "Every 5 minutes") value="*/5 * * * *" ;;
            "Every hour") value="0 * * * *" ;;
            "Every day"*)   t=$(ask_time) || continue;                       value="$t * * *" ;;
            "Every week"*)  d=$(ask_weekday) || continue; t=$(ask_time) || continue; value="$t * * $d" ;;
            "Every month"*) dm=$(ask_date "Pick a date. Only its DAY number is used; the job repeats on that day every month.") || continue
                            read -r d _ <<< "$dm"; t=$(ask_time) || continue
                            read -r m h <<< "$t"; value="$m $h $d * *" ;;
            "On a chosen"*) dm=$(ask_date "Pick the date the job should run (it repeats on this date every year).") || continue
                            read -r d mo <<< "$dm"; t=$(ask_time) || continue
                            read -r m h <<< "$t"; value="$m $h $d $mo *" ;;
            "Custom"*)      value=$(ask_custom_schedule "$current") || continue ;;
            *) continue ;;                                  # nothing selected
        esac
        if validate_schedule "$value"; then
            printf '%s' "$value"; return 0
        fi
        gui_error "Invalid schedule: $VALIDATION_ERROR"
    done
}

# prompt_command <default> : asks for the command / script path (typed) until it is valid.
prompt_command() {
    local value default=${1:-""}
    while true; do
        value=$(zen --entry --title="$APP_TITLE - Command" --width=620 \
            --text="Type the full path of the script (or command) to run.
Arguments are allowed after it.

Example:   /home/user/backup.sh" \
            --entry-text="$default" 2>/dev/null) || return 1
        value=$(normalize_spaces "$value")
        if validate_command "$value"; then
            printf '%s' "$value"; return 0
        fi
        gui_error "Invalid command: $VALIDATION_ERROR"
        default=$value
    done
}

# build_job_rows : fills ROWS with 5 columns per job (ID, Runs, Schedule, Command, Last run)
ROWS=()
build_job_rows() {
    local k
    ROWS=()
    for k in "${!J_ID[@]}"; do
        ROWS+=("${J_ID[k]}" "$(describe_schedule "${J_SCHED[k]}")" "${J_SCHED[k]}" "${J_CMD[k]}" "$(last_run_status "${J_ID[k]}")")
    done
}

# select_job <title> <text> : shows the job list, prints the chosen ID.
select_job() {
    local choice
    build_job_rows
    choice=$(zen --list --title="$1" --text="$2" --width=1050 --height=420 \
        --column="ID" --column="Runs" --column="Schedule" --column="Command" --column="Last run" \
        "${ROWS[@]}" 2>/dev/null) || return 1
    if [[ -z $choice ]]; then
        gui_info "Please click on a job first, then press OK."
        return 1
    fi
    printf '%s' "$choice"
}

# =============================================================================
#  8. MENU ACTIONS
# =============================================================================
# ---- 1) ADD ------------------------------------------------------------------
add_job() {
    local schedule cmd id dup
    schedule=$(prompt_schedule "") || { log_msg INFO "ADD cancelled"; return; }
    cmd=$(prompt_command "")       || { log_msg INFO "ADD cancelled"; return; }

    load_crontab || return
    collect_jobs
    if dup=$(duplicate_of "$schedule" "$cmd" ""); then
        gui_error "Duplicate job: job #$dup already has the same schedule and command."
        return
    fi

    gui_confirm "Please check the job before saving:

Runs: $(describe_schedule "$schedule")
Schedule: $schedule
Command: $cmd" "Add job" || { log_msg INFO "ADD cancelled at review"; return; }

    next_job_id
    id=$NEW_ID
    if ! [[ $id =~ ^[0-9]+$ ]]; then
        log_msg WARN "next_job_id gave '$id'; using a time-based ID instead"
        id=$(date +%s)                             # safe fallback: always numeric and unique
    fi
    backup_crontab || return
    LINES+=("$(build_line "$id" "$schedule" "$cmd")")
    save_crontab || return

    printf '%s' "$id" > "$ID_FILE"
    log_msg ACTION "ADD job #$id schedule='$schedule' command='$cmd'"
    gui_info "Job #$id was added.

Runs: $(describe_schedule "$schedule")
Command: $cmd"
}

# ---- 2) EDIT -----------------------------------------------------------------
edit_job() {
    local id pos schedule cmd dup
    load_crontab || return
    collect_jobs
    if (( ${#J_ID[@]} == 0 )); then no_jobs_message "There are no jobs to edit."; return; fi

    id=$(select_job "$APP_TITLE - Edit job" "Select the job you want to edit:") \
        || { log_msg INFO "EDIT cancelled"; return; }
    pos=$(job_position "$id") || { gui_error "Job #$id was not found."; return; }

    schedule=$(prompt_schedule "${J_SCHED[pos]}") || { log_msg INFO "EDIT #$id cancelled"; return; }
    cmd=$(prompt_command "${J_CMD[pos]}")         || { log_msg INFO "EDIT #$id cancelled"; return; }

    if [[ $schedule == "${J_SCHED[pos]}" && $cmd == "${J_CMD[pos]}" ]]; then
        gui_info "Nothing was changed."
        return
    fi
    if dup=$(duplicate_of "$schedule" "$cmd" "$id"); then
        gui_error "Duplicate job: job #$dup already has the same schedule and command."
        return
    fi

    gui_confirm "Save these changes to job #$id?

Runs: $(describe_schedule "$schedule")
Schedule: $schedule
Command: $cmd" "Save" || { log_msg INFO "EDIT #$id cancelled at review"; return; }

    backup_crontab || return
    LINES[J_IDX[pos]]=$(build_line "$id" "$schedule" "$cmd")
    save_crontab || return

    log_msg ACTION "EDIT job #$id old: '${J_SCHED[pos]}' '${J_CMD[pos]}' -> new: '$schedule' '$cmd'"
    gui_info "Job #$id was updated."
}

# ---- 3) REMOVE ---------------------------------------------------------------
remove_job() {
    local id pos
    load_crontab || return
    collect_jobs
    if (( ${#J_ID[@]} == 0 )); then no_jobs_message "There are no jobs to remove."; return; fi

    id=$(select_job "$APP_TITLE - Remove job" "Select the job you want to remove:") \
        || { log_msg INFO "REMOVE cancelled"; return; }
    pos=$(job_position "$id") || { gui_error "Job #$id was not found."; return; }

    gui_confirm "Really remove job #$id?

Schedule: ${J_SCHED[pos]}
Command: ${J_CMD[pos]}" "Remove" || { log_msg INFO "REMOVE #$id cancelled"; return; }

    backup_crontab || return
    unset 'LINES[J_IDX[pos]]'
    LINES=("${LINES[@]}")               # re-number the array
    save_crontab || return

    log_msg ACTION "REMOVE job #$id schedule='${J_SCHED[pos]}' command='${J_CMD[pos]}'"
    gui_info "Job #$id was removed."
}

# ---- 4) VIEW JOBS ------------------------------------------------------------
view_jobs() {
    load_crontab || return
    collect_jobs
    if (( ${#J_ID[@]} == 0 )); then no_jobs_message "No jobs are scheduled yet. Choose 'Add a new job' first."; return; fi

    build_job_rows
    zen --list --title="$APP_TITLE - Scheduled jobs" \
        --text="${#J_ID[@]} scheduled job(s):" --width=1050 --height=420 --ok-label="Close" \
        --column="ID" --column="Runs" --column="Schedule" --column="Command" --column="Last run" \
        "${ROWS[@]}" > /dev/null 2>&1
    log_msg INFO "VIEW jobs (${#J_ID[@]} jobs)"
}

# ---- 5) / 6) VIEW LOG FILES ----------------------------------------------------
# show_log <file> <title> : newest entries first
show_log() {
    local file=$1 title=$2 tmp
    if [[ ! -s $file ]]; then
        gui_info "$title is empty - nothing has been logged yet."
        return
    fi
    tmp=$(mktemp) || { gui_error "Cannot create a temporary file."; return; }
    tac "$file" | head -n "$LOG_VIEW_LINES" > "$tmp"
    zen --text-info --title="$APP_TITLE - $title (newest first)" \
        --filename="$tmp" --width=1000 --height=520 --ok-label="Close" 2>/dev/null
    rm -f -- "$tmp"
    log_msg INFO "VIEW $title"
}

# =============================================================================
#  9. START-UP CHECKS AND MAIN MENU
# =============================================================================
check_environment() {
    local missing=()
    command -v zenity  > /dev/null 2>&1 || missing+=("zenity")
    command -v crontab > /dev/null 2>&1 || missing+=("crontab (package: cronie)")
    if (( ${#missing[@]} > 0 )); then
        echo "ERROR: missing required program(s): ${missing[*]}" >&2
        echo "Fedora:  sudo dnf install zenity cronie" >&2
        return 1
    fi
    if [[ -z ${DISPLAY:-}${WAYLAND_DISPLAY:-} ]]; then
        echo "ERROR: no graphical display found. Run this from a desktop session (not plain SSH)." >&2
        return 1
    fi
    if [[ ! -f $RUNNER ]]; then
        zen --error --title="$APP_TITLE" --text="runner.sh was not found next to cronmgr.sh:
$RUNNER" 2>/dev/null
        return 1
    fi
    [[ -x $RUNNER ]] || chmod +x "$RUNNER" 2>/dev/null
    if [[ ! -x $RUNNER ]]; then
        zen --error --title="$APP_TITLE" --text="runner.sh is not executable. Run: chmod +x $RUNNER" 2>/dev/null
        return 1
    fi
    mkdir -p "$LOG_DIR" "$BACKUP_DIR" || { echo "ERROR: cannot create log/backup folders" >&2; return 1; }

    # Warn (do not stop) if the cron daemon is not running
    if command -v systemctl > /dev/null 2>&1 && ! systemctl is-active --quiet crond 2>/dev/null; then
        gui_warning "The cron service (crond) does not seem to be running, so scheduled jobs will NOT execute.
Start it with:  sudo systemctl enable --now crond"
    fi
    return 0
}

main_menu() {
    local choice
    log_msg INFO "Cron Job Automation Manager started (user: $USER)"
    while true; do
        choice=$(zen --list --title="$APP_TITLE" --width=460 --height=380 \
            --text="Select an action:" --column="No." --column="Action" --hide-header \
            1 "Add a new job" \
            2 "Edit a job" \
            3 "Remove a job" \
            4 "View scheduled jobs" \
            5 "View execution log (job results)" \
            6 "View manager log (actions and errors)" \
            7 "Exit" 2>/dev/null) || break        # window closed / Cancel = exit

        case $choice in
            1) add_job ;;
            2) edit_job ;;
            3) remove_job ;;
            4) view_jobs ;;
            5) show_log "$EXEC_LOG" "Execution log" ;;
            6) show_log "$MANAGER_LOG" "Manager log" ;;
            7) break ;;
            *) : ;;                               # nothing selected: show menu again
        esac
    done
    log_msg INFO "Cron Job Automation Manager closed"
}

main() {
    check_environment || exit 1
    main_menu
}

# Run main() only when executed directly (lets tests `source` this file).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi