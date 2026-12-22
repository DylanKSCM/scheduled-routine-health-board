# Scheduled Routine Health Board

**One view of every scheduled routine, Windows Task Scheduler jobs and scheduled AI-agent routines alike, with a verdict that does not trust exit code 0.**

**Time saved:** checking that every scheduled routine ran and actually worked went from about 30 minutes a day to about a minute at one page.

---

## The problem

A supply-chain team that automates its daily work ends up with dozens of scheduled routines: inventory refreshes, PO reconciliations, report builds, and newer AI-agent routines that triage invoices or draft reviews. They run on two different schedulers, and neither one tells you whether a routine actually *worked*. A task can exit 0 after reconciling yesterday's file, an agent routine can run and file nothing, and a weekly job can silently stop firing when its trigger expires. Nothing errors, so nothing alarms, and the first sign is a wrong number in a meeting.

## What it does

- **Reads both fleets:** Windows Task Scheduler live (last run, exit code, next run) and a roster snapshot of the scheduled AI-agent routines.
- **Three-column verdict per routine:** did it *fire* on time, did it *exit clean*, and did it *produce* a fresh output file. A routine is green only when all three are.
- **Tells real failures from noise:** a task caught mid-run is "Running", not a crash; configured exit codes mean "deliberate skip" or "soft warning"; weekend and no-data days get grace so Monday morning is not a wall of red.
- **14-day ribbon** per routine, keeping the *worst* state of each day so an afternoon green cannot hide a morning failure.
- **Alerts on change only:** a Windows toast and an `ALERTS.md` entry with the specific fix when a routine gets worse, and one note when it recovers. A failure that sits all day produces one alert, not fifty.
- **Watches itself:** flags agent routines that exist but are not registered (drift), and the board warns when its own data is older than the collector's cycle.

## Architecture

```
Windows Task Scheduler ----------\           (or -TaskSnapshot <json> for the demo)
Agent routine roster snapshot ----+--> collector/collect_routine_health.ps1
Output files on disk (globs) -----/          |  fired?  exited clean?  produced?
config/routines.json (registry + fixes)      |  verdict, worst-of-day history, alert transitions
config/settings.json (paths + rules)         v
                                     board/board_template.html  --(data injected)-->  output/routine_health_board.html
                                                                                       output/ALERTS.md  + Windows toast

Scheduler: Task Scheduler (every 15 min) -> windows-task-runner -> collector (no console window, log per run)
```

## Tech stack

- **PowerShell** (Windows PowerShell 5.1 compatible): `Get-ScheduledTask` / `Get-ScheduledTaskInfo`, file-system checks, JSON state
- **Single-file HTML dashboard** (vanilla JavaScript, no build step, works from `file://`): filters, sortable columns, dark mode
- **Windows toast notifications** through the WinRT notification API
- **[windows-task-runner](https://github.com/DylanKSCM/windows-task-runner)**, a separate Python launcher, so scheduled runs have no console window to close by accident
- **JSON config** for the routine registry, fixes, paths and rules

## Screenshots

Generated from the synthetic demo scenario in this repo.

![Routine Health Board](docs/screenshots/routine_health_board.png)

A sample of the alert log the collector writes is in [docs/ALERTS.example.md](docs/ALERTS.example.md).

## How to run with the sample data

Needs Windows PowerShell 5.1 or PowerShell 7. No Task Scheduler access, agent app or real files are needed.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File demo\run_demo.ps1
# or: pwsh -NoProfile -File demo/run_demo.ps1
```

The demo reads `sample_data/demo_scenario.json`: 12 routines across both fleets, plus one unregistered agent routine. It builds `demo_output/` with back-dated output files, a Task Scheduler snapshot, an agent roster snapshot and 13 days of history. Then it runs the real collector with `-TaskSnapshot` and `-NoToast`. The scenario is built to show every verdict:

| Routine | What the scheduler says | Verdict on the board |
|---|---|---|
| Vendor PO reconciliation | ran, exit 0 | **Warning**: output 74h old |
| Aged stock review (agent) | ran on time | **Warning**: no output file found |
| Daily sales report build | exit 1 | **Failed** |
| Weekly supplier scorecard | last run 9 days ago | **Missed** |
| Invoice exception triage (agent) | last run 40h ago | **Missed** |
| Store transfer suggestions | exit 2 (configured as a skip) | **Skipped** |
| Price file sync | in flight | **Running** (judged next pass) |
| Nightly inventory refresh | ran, exit 0, fresh output | **Healthy** (and a RECOVERED alert) |

It writes `demo_output/routine_health_board.html` and `demo_output/ALERTS.md`.

### Running it for real

1. List your routines in `config/routines.json`: Task Scheduler task name or agent routine id, the output file to check, and how old the last run and the output may be.
2. Point `base` in `config/settings.json` at the folder those output globs are relative to.
3. Keep `config/agent_roster.json` current. Agent apps usually keep run history in their own store, so a small daily "roster refresh" routine rewrites it.
4. Schedule the collector every 15 minutes with [windows-task-runner](https://github.com/DylanKSCM/windows-task-runner), then open `output/routine_health_board.html`. Set the task's action to:

| Field | Value |
|---|---|
| Program | `C:\path\to\pythonw.exe` |
| Arguments | `-I "C:\path\to\run_no_window.py" --log "logs\collect_{stamp}.log" --latest "logs\collect_latest.txt" -- powershell.exe -NoProfile -ExecutionPolicy Bypass -File "collector\collect_routine_health.ps1"` |
| Start in | the folder of this repo |

### Configurable rules (`config/settings.json`)

| Rule | Example | What it controls |
|---|---|---|
| `rosterStaleHours` | 3 | Past this, the agent roster cannot prove a routine fired once it has come due again; the output check is used instead |
| `historyDays` / `ribbonDays` | 21 / 14 | History kept, and days shown in the ribbon |
| `boardStaleAfterMinutes` | 45 | The board warns that its own data is old |
| `weekendDays`, `noDataDay` | Sat/Sun, an empty day folder | Days that get 24h of grace for `weekdayOnly` routines |
| `logRetentionDays` | 7 | Launcher logs kept |

Per routine in `routines.json`: `maxAgeHours`, `freshHours`, `freshFromHour` / `freshUntilHour` (for hourly jobs), `exitWarn` / `exitSkip`, `weekdayOnly`, `alertAfterMinutes` (for an expected daily wobble), and a `fixes` entry.

## Results and impact

- **"Exit 0" no longer means "worked":** routines that ran on stale data or produced nothing now show amber the same day, instead of surfacing as a wrong number later.
- **Silent stops are caught:** a routine whose trigger expired shows as Missed within one collector cycle (15 minutes).
- **Far fewer false alarms:** in the first version almost half of all alerts were false recoveries. Treating mid-run tasks as undecided, adding weekend and no-data-day grace, and alerting only on transitions removed them.
- **Two schedulers, one page:** Task Scheduler jobs and AI-agent routines are judged by the same rules, side by side.

## Repository layout

```
collector/collect_routine_health.ps1   the collector: reads both fleets, judges, renders, alerts
board/board_template.html              the dashboard shell; data is injected at /*__DATA__*/
config/settings.json                   paths and rules
config/routines.json                   the registry: what to watch, what healthy means, how to fix it
config/agent_roster.json               example agent-routine roster snapshot
demo/run_demo.ps1                      end-to-end demo on synthetic data
sample_data/demo_scenario.json         the synthetic scenario
docs/                                  screenshot and example alert log
```

---

*Built by Dylan Krpan in a production retail environment; all data here is synthetic.*
