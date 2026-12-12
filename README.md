# ShellOS

Bash 4+ user-space batch operating layer on Linux. Read [CONTRACT.md](CONTRACT.md) first.

## Implemented Features
- **Core & Synchronization (`lib/config.sh`, `lib/sync.sh`, `lib/jobtable.sh`)**: `flock` binary lock (`with_lock`), `mkfifo` CPU-slot semaphore (`sem_init`, `sem_open`, `sem_acquire`, `sem_try_acquire`, `sem_release`, `sem_destroy`), `/proc/<pid>/cmdline` liveness verification (`is_shellos_pid`), atomic job table & append-only event log (`jt_*`, `ev_log`), and crash-recovery helpers.
- **Scheduler Daemon (`lib/scheduler.sh`)**: `fcfs`, `sjf`, `priority`, and preemptive `rr` (`SIGSTOP`/`SIGCONT`), arrival-time offsets, pure-Bash `/proc/<pid>/stat` polling, generic OOM (`KILL_MEM`) detection (`SHELLOS_OOM`, `Cannot allocate memory`, `xrealloc`, or exit `134`), `KILL_STOP` shutdown logging, `kill -9` crash recovery, `EXIT`/`SIGINT`/`SIGTERM` cleanup, and `$RUNTIME/daemon.conf` persistence.
- **Memory Manager (`lib/memmgr.sh`)**: `MFT` and `MVT` with `first`, `best`, and `worst` fit strategies, `MVT` neighbor coalescing, internal/external fragmentation reporting, and file-backed locking (`.mem.lock`). Note: on `x86_64` Bash 5.2, `ulimit -v` requires `>= 12288` KB for `bash` startup (default `MEM_KB=32768`).
- **Reporting & Replay (`lib/reporter.sh`, `bin/shellos`)**: ASCII execution Gantt (`rep_gantt`), live `tput` / `--once` dashboard (`rep_dashboard`), `bc`-backed metrics (`rep_metrics`, excluding `KILL_STOP` shutdown kills from averages), and deterministic `replay` / `replay --compare` across all 4 policies.
- **Automated Test Suite (`tests/`)**: `tests/test_concurrency.sh`, `tests/test_memmgr.sh`, `tests/test_policies.sh`, `tests/run_replay.sh`, and sample jobs in `tests/sample_jobs/`.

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
- `bin/shellos replay [-p POLICY | --compare] [-q MS] [-s SLOTS]` — run deterministic workload vs theoretical simulation (note: RR exhibits ~45–70 ms context-switch overhead per `SIGSTOP`/`SIGCONT` + `POLL_MS` switch).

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

## Packaging
Build the submission archive from `HEAD` (keeps executable bits and excludes `.git/` and `runtime/`):

    git archive --format=zip --prefix=shellos/ -o ../shellos_submission.zip HEAD
