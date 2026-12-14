# ShellOS — Agent Handover & Rules

## Project Overview
ShellOS is a Bash 4+ user-space batch operating layer on Linux (`bin/shellos`, `lib/*.sh`, `tests/*`, `runtime/`).
Always follow `CONTRACT.md` for schemas, event names/details, metric formulas, and function signatures.

## Mandatory Engineering Rules
1. Launch real jobs as `( ulimit -v "$kb"; exec "$@" ) &` so `$!` is the actual program PID (and ensure `ulimit -v >= 12288` KB on `x86_64` Bash 5.2; CLI default `MEM_KB=32768`).
2. Never call blocking `wait` on a `SIGSTOP`ped PID; poll `/proc/<pid>/stat` (for state `Z` or missing PID) and call `wait` only after termination.
3. Use CPU-bound busy loops (`tests/sample_jobs/cpu_job.sh`) for timing tests; keep `sleep` (`hang_job.sh`) only for `kill` / hang demos. Note measured Round-Robin context-switch overhead is ~45–70 ms per switch (`SIGSTOP`/`SIGCONT` + `POLL_MS=50ms`).
4. Daemon traps `EXIT`, `SIGINT`, `SIGTERM` must terminate active children (`KILL_STOP`), call `sem_destroy`, and remove `scheduler.pid`.
5. Keep `now_ms` compatible with Bash 4+ (`$EPOCHREALTIME` with `date +%s%3N` fallback).
6. In `cmd_submit`, reject any argument containing whitespace (`wrap it in a script`) and resolve relative command paths containing `/` against `$PWD`.

## Implemented Components & Status
- **Core, Sync & Job Table (Done)**:
  - `lib/sync.sh`: `with_lock`, `sem_*`, non-blocking/timed `sem_try_acquire`, and `/proc/<pid>/cmdline` `is_shellos_pid` verification.
  - `lib/jobtable.sh`: atomic `$COUNTER_FILE` init inside `_jt_add_locked`, single `ts=$(now_ms)` shared between `job_table.db` and `SUBMIT` (`ev_log` optional 4th `ts_ms` arg), `ENVIRON[...]` for `awk`, `jt_set_fields`, plus `jt_recover_interrupted` and `jt_reset_to_new`.
- **Scheduler & Crash Recovery (Done)**:
  - `lib/scheduler.sh` (sourcing `lib/proc.sh` and `lib/recovery.sh`): `fcfs`, `sjf`, `priority`, and preemptive `rr` (`SIGSTOP`/`SIGCONT`), arrival-time offsets, `/proc/<pid>/stat` polling (`lib/proc.sh`), generic OOM (`KILL_MEM`) detection (`SHELLOS_OOM`, `Cannot allocate memory`, `xrealloc`, or exit `134`), `KILL_STOP` on daemon stop, `kill -9` crash recovery (`lib/recovery.sh`: verifying `/proc/<pid>/cmdline` before killing leftover `RUNNING`/`STOPPED` PIDs and resetting `READY` to `NEW`), `$RUNTIME/daemon.conf` persistence, and `mm_*` fallback stubs.
- **Memory Manager & CLI (Done)**:
  - `lib/memmgr.sh`: `mm_init`, `mm_alloc`, `mm_free`, and `mm_status` (`MFT`/`MVT`, `first`/`best`/`worst`, neighbor coalescing, internal/external fragmentation) backed by `$RUNTIME/mem.conf`, `$RUNTIME/mem_blocks.db`, and `$RUNTIME/.mem.lock` (fd `7`).
  - `bin/shellos` (with `lib/replay.sh`): `start` (`--preset demo`, `--mm-*`), `stop`, `stat`/`status`, `submit` (`-n`, `-p`, `-b`, `-m`, `-a`, `-u`, `--`), `ps`, `kill`, `policy`, `mem`, `dashboard`, `gantt`, `report`, and `replay` (single-policy + `--compare`; RR uses slice window `quantum - POLL_MS <= len <= quantum + 250` for `slots=1`, work conservation `run >= 0.8*burst` per job plus `sum(run) <= 1.6*sum(burst) + 500`, and model-free TAT bound `meas_tat <= total_burst + 150*switches + 600` for `slots=1`; if 1s `/proc/stat` CPU usage `>= 25%`, work/TAT checks become informational while clean exits and slice checks stay enforced).
- **Reporter & Tests (Done)**:
  - `lib/reporter.sh`: two-section layout with `rep_gantt`, `rep_dashboard`, and `bc`-based `rep_metrics` (excluding `KILL_STOP` shutdowns from average `RT`/`TAT`/`WT`).
  - `tests/`: `run_all.sh` (`--quick`), `test_concurrency.sh`, `test_memmgr.sh`, `test_policies.sh`, `test_recovery.sh`, `run_replay.sh`, and `sweep_quantum.sh` (saving to `results/rr_overhead.txt`) all implemented.

## Workflow
- Always present a concise plan before editing multiple files.
- Run actual shell commands and inspect output to verify changes before finishing.
