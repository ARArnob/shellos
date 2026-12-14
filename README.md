# ShellOS

Bash 4+ user-space batch operating layer on Linux. Read [CONTRACT.md](CONTRACT.md) first.

## Implemented Features
- **Core & Synchronization (`lib/config.sh`, `lib/sync.sh`, `lib/jobtable.sh`)**: `flock` binary lock (`with_lock`), `mkfifo` CPU-slot semaphore (`sem_init`, `sem_open`, `sem_acquire`, `sem_try_acquire`, `sem_release`, `sem_destroy`), `/proc/<pid>/cmdline` liveness verification (`is_shellos_pid`), atomic job table & append-only event log (`jt_*`, `ev_log`), and crash-recovery helpers.
- **Scheduler Daemon (`lib/scheduler.sh`, `lib/proc.sh`, `lib/recovery.sh`)**: `fcfs`, `sjf`, `priority`, and preemptive `rr` (`SIGSTOP`/`SIGCONT`), arrival-time offsets, pure-Bash `/proc/<pid>/stat` polling, process-tree signaling (`lib/proc.sh`), generic OOM (`KILL_MEM`) detection (`SHELLOS_OOM`, `Cannot allocate memory`, `xrealloc`, or exit `134`), `KILL_STOP` shutdown logging, `kill -9` crash recovery (`lib/recovery.sh`), `EXIT`/`SIGINT`/`SIGTERM` cleanup, and `$RUNTIME/daemon.conf` persistence.
- **Memory Manager (`lib/memmgr.sh`)**: `MFT` and `MVT` with `first`, `best`, and `worst` fit strategies, `MVT` neighbor coalescing, internal/external fragmentation reporting, and file-backed locking (`.mem.lock`). Note: on `x86_64` Bash 5.2, `ulimit -v` requires `>= 12288` KB for `bash` startup (default `MEM_KB=32768`).
- **Reporting & Replay (`lib/reporter.sh`, `lib/replay.sh`, `bin/shellos`)**: ASCII execution Gantt (`rep_gantt`), live `tput` / `--once` dashboard (`rep_dashboard`), `bc`-backed metrics (`rep_metrics`, excluding `KILL_STOP` shutdown kills from averages), and deterministic `replay` / `replay --compare` across all 4 policies (`lib/replay.sh`).
- **Automated Test Suite (`tests/`)**: `tests/run_all.sh`, `tests/test_concurrency.sh`, `tests/test_memmgr.sh`, `tests/test_policies.sh`, `tests/test_recovery.sh`, `tests/run_replay.sh`, `tests/sweep_quantum.sh`, and sample jobs in `tests/sample_jobs/`.

## CLI Subcommands
- `bin/shellos submit [-n NAME] [-p PRIO] [-b BURST_MS] [-m MEM_KB] [-a ARRIVAL_MS] [-u USER] -- CMD [ARGS...]`
  - Arguments after flags/`--` must not contain whitespace (wrap complex commands in a script); leading relative paths containing `/` are resolved to absolute paths from `$PWD`.
- `bin/shellos ps [-a]` — list active jobs (`-a` includes `TERMINATED`).
- `bin/shellos kill ID` — terminate a queued, running, or stopped job (daemon-reconciled).
- `bin/shellos stat|status [ID]` — per-job details/events or daemon/job summary.
- `bin/shellos policy [NAME]` — show or atomically set policy (`fcfs | sjf | priority | rr`).
- `bin/shellos start [-s SLOTS] [-q QUANTUM_MS] [-p POLICY] [-d] [--preset demo] [--mm-mode MFT|MVT] [--mm-fit first|best|worst] [--mm-sizes CSV]` — start scheduler (`--preset demo` configures `MFT first 32768,32768`).
- `bin/shellos stop` — gracefully stop the daemon (`SIGTERM`) and mark interrupted jobs `KILL_STOP`.
- `bin/shellos mem` — print `mm_status` blocks and internal/external fragmentation.
- `bin/shellos dashboard [--once] [-i SEC] [-n COUNT]` — live `tput` or snapshot dashboard.
- `bin/shellos gantt [--width N]` — render ASCII timeline from `events.log`.
- `bin/shellos report` — compute per-job and average `RT`, `TAT`, and `WT` via `bc`.
- `bin/shellos replay [-p POLICY | --compare] [-q MS] [-s SLOTS]` — run deterministic workload vs theoretical simulation (note: RR context-switch overhead via `SIGSTOP`/`SIGCONT` + `POLL_MS` is tens of ms per switch (about 45–115 ms depending on the CPU); if 1s `/proc/stat` host CPU usage is `>= 25%`, RR work/TAT checks are informational while clean exits and slice checks remain enforced).

## Quick Start & Tests
    eval "$(tests/sample_jobs/calibrate.sh)"
    bin/shellos start --preset demo -p rr -q 250 -d
    bin/shellos submit -n cpu1 -p 2 -b 1500 -m 16384 -- tests/sample_jobs/cpu_job.sh 3
    bin/shellos mem
    bin/shellos dashboard --once
    bin/shellos gantt
    bin/shellos report
    bin/shellos stop

    ./tests/test_concurrency.sh 4 50
    ./tests/test_memmgr.sh
    ./tests/test_policies.sh
    ./tests/run_replay.sh

## Verify it yourself
    bash tests/run_all.sh          # full suite (~40 s)
    bash tests/run_all.sh --quick  # skip replay and recovery suites
    bash tests/sweep_quantum.sh    # measure 1core vs multi RR overhead (~50s)

### RR overhead (measured on Intel Core i5-4300U, nproc=4)
Saved in `results/rr_overhead.txt` (`3 x cpu_job.sh 200`, 6s window per run):

| mode | quantum | slices | mean slice ms | overshoot ms | overshoot % | switches/s |
|---|---:|---:|---:|---:|---:|---:|
| `1core` | 100 | 29 | 189.4 | 89.4 | 89.4 | 4.64 |
| `multi` | 100 | 42 | 262.6 | 162.6 | 162.6 | 6.73 |
| `1core` | 250 | 15 | 365.3 | 115.3 | 46.1 | 2.48 |
| `multi` | 250 | 32 | 348.2 | 98.2 | 39.3 | 5.12 |
| `1core` | 500 | 9 | 602.6 | 102.6 | 20.5 | 1.46 |
| `multi` | 500 | 18 | 600.0 | 100.0 | 20.0 | 2.95 |
| `1core` | 1000 | 5 | 1087.8 | 87.8 | 8.8 | 0.80 |
| `multi` | 1000 | 10 | 1084.3 | 84.3 | 8.4 | 1.60 |

## Packaging
Build the submission archive from `HEAD` (keeps executable bits and excludes `.git/` and `runtime/`):

    git archive --format=zip --prefix=shellos/ -o ../shellos_submission.zip HEAD
