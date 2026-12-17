# Cron Job Automation Manager (zenity GUI)

OS Lab project. A menu-driven Bash program with zenity dialogs to **add, edit, remove and view cron jobs**, with
**input validation** and **logging of executed tasks**.

## Files

| File | Purpose |
|------|---------|
| `cronmgr.sh` | Main GUI program (menu, validation, crontab access, backups, logs) |
| `runner.sh`  | Wrapper that cron starts for every job; runs the command and logs `SUCCESS` / `FAILED` |
| `logs/cronmgr.log` | Manager actions and errors (created at run time) |
| `logs/execution.log` | Result of every executed job (created at run time) |
| `logs/output/job_<ID>.log` | stdout + stderr of each job |
| `backups/crontab_<date>_<time>.bak` | Crontab backup taken before every change (newest 50 kept) |

Keep `cronmgr.sh` and `runner.sh` in the **same folder**.

## Setup on Fedora

```bash
sudo dnf install -y zenity cronie
sudo systemctl enable --now crond      # cron must be running or jobs will not execute
chmod +x cronmgr.sh runner.sh
./cronmgr.sh                           # run from a desktop session (terminal inside the VM's GUI)
```

## Menu

1. **Add job** - schedule + command (type it or browse for a script)
2. **Edit job** - pick a job, change schedule/command
3. **Remove job** - pick a job, confirm
4. **View scheduled jobs** - ID, schedule, command, last run result
5. **Execution log** - `execution.log`, newest first
6. **Manager log** - `cronmgr.log`, newest first
7. **Exit**

## Validation rules

* Schedule = exactly 5 fields: minute `0-59`, hour `0-23`, day `1-31`, month `1-12`, weekday `0-7`
* Each field accepts `*`, a number, a list `1,15`, a range `1-5`, steps `*/5` and `10-30/5`
* Command: first word must be an existing **executable** file (full path) or a program in `PATH`;
  the whole line must be valid shell syntax
* Duplicate jobs (same schedule **and** command) are rejected; every job gets a unique ID
* Any invalid input shows a zenity error dialog and is written to `cronmgr.log`

## How jobs are stored

Each job is one crontab line, tagged so the manager only touches its own lines:

```
15 2 * * * '/path/to/runner.sh' 3 '/home/user/backup.sh' # CRONMGR:ID=3
```

Other lines in your crontab (comments, other jobs) are never modified. The crontab is read with
`crontab -l` and written with `crontab -`, after a backup.

Log formats:

```
logs/cronmgr.log     2026-12-17 10:15:02 [ACTION] ADD job #3 schedule='15 2 * * *' command='/home/user/backup.sh'
logs/execution.log   2026-12-17 02:15:01 [SUCCESS] job=3 exit=0 duration=2s cmd=/home/user/backup.sh
                     2026-12-17 09:00:01 [FAILED] job=2 exit=1 duration=0s cmd=/home/user/report.sh
```

## Quick demo / testing

1. Create two test scripts:
   ```bash
   printf '#!/bin/bash\necho "hello from cron"\n' > ~/ok.sh   && chmod +x ~/ok.sh
   printf '#!/bin/bash\nexit 1\n'                  > ~/fail.sh && chmod +x ~/fail.sh
   ```
2. Add job `* * * * *` + `/home/<you>/ok.sh`, and another `* * * * *` + `/home/<you>/fail.sh`.
3. Wait 1-2 minutes, then open **View scheduled jobs** (Last run column) and **Execution log**
   - you should see `SUCCESS` for `ok.sh` and `FAILED` (exit 1) for `fail.sh`.
4. Try invalid input: schedule `75 2 * * *` (error), command `/no/such/file.sh` (error), add the same job twice (duplicate error).
5. Edit and remove a job, then check `backups/` and **Manager log**.

## Windows (VS Code) -> GitHub -> Fedora tips

* Scripts **must use LF line endings**. This repo has `.gitattributes` and `.editorconfig` for that.
  In VS Code check the bottom-right corner shows `LF`, not `CRLF`.
  If you still get `bash\r: No such file or directory` on Fedora, run: `sed -i 's/\r$//' cronmgr.sh runner.sh`
* Make the scripts executable in Git so the permission survives the clone:
  ```bash
  git update-index --chmod=+x cronmgr.sh runner.sh
  ```
  (or just run `chmod +x cronmgr.sh runner.sh` after cloning on Fedora)

## Limitations

* Standard 5-field schedules only (no `@daily`-style macros, no month/day names such as `mon` or `jan`)
* Command first word is checked; `VAR=value cmd` or quoted first words must be wrapped in a script
* Needs a graphical session (zenity); it will not work over plain SSH