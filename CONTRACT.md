# ShellOS Locked Contract (matches "Final Project Plan & Timeline", Section 4)

Both members code against this file. Change it only by agreeing together.
Where the plan was silent, the decision is marked **[clarified]**.

## 1. Workload split (70 / 30)

| Owner | Files | Share |
|---|---|---|
| **Arnob (~70%)** | `bin/shellos`, `lib/config.sh`, `lib/sync.sh`, `lib/jobtable.sh`, `lib/scheduler.sh`, plus `rep_gantt` and `rep_dashboard` in `lib/reporter.sh` | CLI, locking, semaphore, job table, daemon, all four policies, traps, live views |
| **Raju (~30%)** | `lib/memmgr.sh`, `rep_metrics` in `lib/reporter.sh`, `tests/*`, slides, final report | partitions and fits, WT/TAT/RT math, sample jobs, replay, documents |

**[clarified]** The plan gave Raju the whole of `reporter.sh`. Moving the display functions (`rep_gantt`, `rep_dashboard`) to Arnob brings the code split to roughly 70/30, and Raju carries the report and slides. Both functions read the same `events.log`, so keep the file in one piece and use two clearly marked sections.

## 2. Runtime files (all under `runtime/`)

| File | Purpose |
|---|---|
| `job_table.db` | Current state of every job, one row per job |
| `events.log` | Append-only history, the only source of timing numbers |
| `policy` | Active policy name (the daemon re-reads it every loop) |
| `daemon.conf` | **[clarified]** Persisted active `SLOTS` and `QUANTUM_MS` written on `shellos start` |
| `mem.conf`, `mem_blocks.db`, `.mem.lock` | **[clarified]** Persisted `lib/memmgr.sh` state and dedicated `flock` file (fd `7`) |
| `scheduler.pid` | Daemon PID, used by `shellos stop` |
| `.lock` | flock file for the binary lock |
| `slots.fifo` | Counting semaphore, one byte per free CPU slot |
| `logs/<id>.out`, `logs/<id>.err` | Job STDOUT and STDERR, kept separate |

## 3. `job_table.db` (13 pipe-delimited fields)

```
id|owner|cmd|prio|burst_ms|mem_kb|arrival_ms|state|pid|part_id|t_submit|exit_code|kill_reason
```

- States: `NEW`, `WAITING_MEM`, `READY`, `RUNNING`, `STOPPED`, `TERMINATED`
- Unset fields hold `-`
- Lower `prio` number means higher priority
- `cmd` must not contain `|` or a newline (submit rejects it); **[clarified]** `submit` also rejects whitespace in individual arguments (`wrap it in a script`) and resolves leading relative `/` paths against `$PWD`
- **[clarified]** `arrival_ms` is an offset from `t_submit`, so absolute arrival = `t_submit + arrival_ms`
- **[clarified]** `kill_reason` is `-`, `USER` or `MEM`. A job that exits non-zero with no kill reason is "failed"
- **[clarified]** `exit_code` is the process's exit status once it has terminated

## 4. `events.log` (4 pipe-delimited fields)

```
timestamp_ms|job_id|event|detail
```

Events: `SUBMIT`, `ADMIT`, `WAIT_MEM`, `START`, `STOP`, `CONT`, `END`, `KILL_USER`, `KILL_MEM`, `KILL_STOP`

**[clarified]** Detail conventions, so the reporter can rely on them:

| Event | Detail |
|---|---|
| `SUBMIT` | `arrival_ms=<n>` |
| `ADMIT` | `part=<part_id>` |
| `START` | `pid=<pid>` |
| `END` | `exit=<code>` |
| `KILL_USER`, `KILL_MEM`, `KILL_STOP` | free text |

**[clarified]** Metric formulas (all from the log):
- arrival = SUBMIT timestamp + `arrival_ms`
- response = first `START` - arrival
- turnaround = (`END` or `KILL_*`) - arrival
- waiting = turnaround - total running time, where running time = sum of intervals from `START`/`CONT` to the next `STOP`/`END`/`KILL_*`
- **[clarified]** `KILL_STOP` events (logged when `shellos stop` terminates active jobs) are displayed by `rep_metrics` but excluded from `Avg RT`, `Avg TAT`, and `Avg WT` averages so clean shutdowns do not skew benchmark results.

## 5. Function signatures

| Module | Signature | Behaviour |
|---|---|---|
| `lib/sync.sh` | `with_lock <cmd> [args...]` | Runs cmd under flock. `SHELLOS_NO_LOCK=1` bypasses it. Not re-entrant |
| | `sem_init <slots>` | Creates `slots.fifo` with that many tokens and opens fd 8 |
| | `sem_open` | **[clarified]** Attach to an existing fifo (any other process using the semaphore calls this once) |
| | `sem_acquire` / `sem_release` | Take or return a token. `sem_acquire` blocks |
| | `sem_try_acquire [timeout_s]` | **[clarified]** Non-blocking (`0`, default) or timed token acquisition |
| | `sem_destroy` | Close fd 8 and delete the fifo |
| | `is_shellos_pid <pid> [subcmd]` | **[clarified]** Verify non-zombie `/proc/<pid>/stat` and `shellos` `/proc/<pid>/cmdline` |
| `lib/jobtable.sh` | `jt_init` | Create runtime dirs and files |
| | `jt_add <owner> <cmd> <prio> <burst> <mem> <arr>` | Insert job as `NEW`, log `SUBMIT`, echo job id |
| | `jt_get <id> <field>` | One field by column name |
| | `jt_set <id> <field> <val>` | Atomic update under the lock |
| | `jt_set_fields <id> <f> <v> [...]` | **[clarified]** Atomic multi-field update in a single locked pass |
| | `jt_ids [STATE]` | **[clarified]** Ids, optionally only one state |
| | `jt_row <id>` | **[clarified]** Raw row |
| | `jt_recover_interrupted <id>` | **[clarified]** Mark crashed `RUNNING`/`STOPPED` job `TERMINATED` (`KILL_USER`) |
| | `jt_reset_to_new <id>` | **[clarified]** Reset unstarted `READY` job back to `NEW` on recovery |
| | `ev_log <id> <event> [detail] [ts_ms]` | Append a timestamped event (**[clarified]** optional 4th `ts_ms` arg syncs `SUBMIT` with `t_submit`) |
| `lib/memmgr.sh` | `mm_init <MFT\|MVT> <first\|best\|worst> <sizes_csv>` | MFT: sizes are the fixed partitions. MVT: first size is total memory |
| | `mm_alloc <job_id> <mem_kb>` | On fit, echo `part_id\|limit_kb` and return 0. Return 1 if nothing fits |
| | `mm_free <job_id>` | Release (MVT merges neighbours) |
| | `mm_status` | Print blocks plus internal and external fragmentation |
| `lib/reporter.sh` | `rep_metrics` | Per-job and average WT/TAT/RT via `bc` |
| | `rep_gantt` | ASCII Gantt chart |
| | `rep_dashboard` | `tput` live refresh loop |

`mm_*` only does bookkeeping. The scheduler applies `ulimit -v <limit_kb>` itself (or via Raju's launch helper).

## 6. Implementation rules

1. Never edit `job_table.db` or `events.log` by hand. Use `jt_*` and `ev_log`.
2. Launch jobs as `( ulimit -v "$kb"; exec "$@" ) &` so `$!` is the real program's PID.
3. Do not `wait` on a stopped PID. Poll `/proc/<pid>/stat` (state `Z` or missing), then `wait` for the exit code.
4. CPU-bound jobs for every timing test. `sleep` only for the hung-job `kill` demo.
5. Memory-stress jobs print `SHELLOS_OOM` to STDERR when the limit is hit; **[clarified]** the scheduler also detects `Cannot allocate memory`, `xrealloc`, or exit code `134` (`SIGABRT`) and logs `KILL_MEM`.
6. The daemon traps `EXIT`, `SIGINT`, `SIGTERM`: kill children (**[clarified]** logging `KILL_STOP`), `sem_destroy`, remove `scheduler.pid`.
7. **[clarified]** `now_ms` uses `$EPOCHREALTIME` (bash 5) and falls back to `date +%s%3N`, so bash 4 works too.
8. Policy changes are not logged to `events.log` (the plan's event list has no policy event).
9. **[clarified]** On `x86_64` Bash 5.2, `ulimit -v` requires `>= 12288` KB for `bash` startup (CLI default `MEM_KB=32768`), so MFT/MVT tests should use realistic partition sizes `>= 12288` KB (e.g. `32768` KB).
10. **[clarified]** Round-Robin preemption (`SIGSTOP`/`SIGCONT` + `POLL_MS=50ms`) adds ~45–70 ms context-switch overhead per switch; `shellos replay` accounts for this explicitly rather than failing on expected switch overhead.
