# ShellOS

Bash 4+ user-space batch operating layer on Linux. Read [CONTRACT.md](CONTRACT.md) first.

Done:
- Core & synchronization: config, `flock` lock (`with_lock`), `mkfifo` semaphore (`sem_init`, `sem_open`, `sem_acquire`, `sem_try_acquire`, `sem_release`, `sem_destroy`), atomic job table & event log (`lib/jobtable.sh`), 200-job concurrency test (`tests/test_concurrency.sh`).
- Scheduler daemon (`lib/scheduler.sh`, `shellos start` / `stop`): `fcfs`, `sjf`, `priority`, preemptive `rr` (`SIGSTOP`/`SIGCONT`), arrival-time offsets, `/proc/<pid>/stat` polling, `SHELLOS_OOM` (`KILL_MEM`) detection, `EXIT`/`SIGINT`/`SIGTERM` cleanup, `daemon.conf` persistence, and `mm_*` fallback stubs.
- CLI & display reporting (`bin/shellos`, `lib/reporter.sh`): `submit`, `ps`, `kill` (daemon-reconciled), `stat`, `policy` (atomic), `start`, `stop`, `gantt` (`rep_gantt`), `dashboard` (`rep_dashboard` with `tput` live loop and `--once`), plus `report` (`rep_metrics` stub).

Try it:
    eval "$(tests/sample_jobs/calibrate.sh)"
    bin/shellos submit -p 2 -b 3000 -- tests/sample_jobs/cpu_job.sh 3
    bin/shellos submit -p 1 -b 1500 -- tests/sample_jobs/cpu_job.sh 2
    bin/shellos start -s 1 -p rr -q 250 -d
    bin/shellos dashboard
    bin/shellos gantt
    bin/shellos stop
    tests/test_concurrency.sh 4 50

Next (Raju): `lib/memmgr.sh` (`mm_*`), `rep_metrics` in `lib/reporter.sh`, `shellos replay`, and `tests/*`.
