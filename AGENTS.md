# ShellOS — Agent Handover & Rules

## Project Overview
ShellOS is a Bash 4+ user-space batch operating layer on Linux (`bin/shellos`, `lib/*.sh`, `tests/*`, `runtime/`).
Always follow `CONTRACT.md` for schemas, event names/details, metric formulas, and function signatures.

## Mandatory Engineering Rules
1. Launch real jobs as `( ulimit -v "$kb"; exec "$@" ) &` so `$!` is the actual program PID.
2. Never call blocking `wait` on a `SIGSTOP`ped PID; poll `/proc/<pid>/stat` (for state `Z` or missing PID) and call `wait` only after termination.
3. Use CPU-bound busy loops (`tests/sample_jobs/cpu_job.sh`) for timing tests; keep `sleep` (`hang_job.sh`) only for `kill` / hang demos.
4. Daemon traps `EXIT`, `SIGINT`, `SIGTERM` must terminate active children, call `sem_destroy`, and remove `scheduler.pid`.
5. Keep `now_ms` compatible with Bash 4+ (`$EPOCHREALTIME` with `date +%s%3N` fallback).

## Implemented Components & Status
- **Phase 1 Fixes (Done)**:
  - `lib/sync.sh`: non-blocking/timed `sem_try_acquire` prevents daemon deadlock when all CPU slots are busy.
  - `lib/jobtable.sh`: `$COUNTER_FILE` initialized inside `_jt_add_locked`, single `ts=$(now_ms)` shared between `job_table.db` and `SUBMIT` in `events.log`, `ENVIRON[...]` used for all `awk` parameter passing, plus `jt_set_fields` for atomic multi-field updates.
  - `bin/shellos`: atomic `POLICY_FILE` updates (`mktemp` + `mv`), single-pass `awk` in `cmd_stat`, daemon-reconciled `cmd_kill` (safe on `RUNNING` and `STOPPED` jobs without leaking slots/partitions or stranding child trees), and default `MEM_KB=32768` (safe above `x86_64` Bash 5.2's ~12 MB startup VSZ).
- **Phase 2 Scheduler & Arnob Display Views (Done)**:
  - `lib/scheduler.sh` & `shellos start`: supports `fcfs`, `sjf`, `priority`, and preemptive `rr` (`SIGSTOP`/`SIGCONT`), arrival-time offsets, `/proc/<pid>/stat` polling, `SHELLOS_OOM` (`KILL_MEM`) detection, `EXIT`/`SIGINT`/`SIGTERM` cleanup, `$RUNTIME/daemon.conf` persistence, and `mm_*` fallback stubs until `lib/memmgr.sh` is added.
  - `lib/reporter.sh` & `bin/shellos` (`gantt`, `dashboard`, `report`): two-section layout with Arnob's `rep_gantt` and `rep_dashboard` implemented, plus Raju's `rep_metrics` placeholder stub (exits `1`).
- **Remaining (Raju)**: `lib/memmgr.sh` (`mm_init`, `mm_alloc`, `mm_free`, `mm_status`), `rep_metrics` in `lib/reporter.sh`, `shellos replay`, and `tests/*`.

## Workflow
- Always present a concise plan before editing multiple files.
- Run actual shell commands and inspect output to verify changes before finishing.
