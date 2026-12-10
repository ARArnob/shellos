#!/usr/bin/env bash
# sync.sh - binary lock (flock) and counting semaphore (named pipe).

# ---- Binary lock ----------------------------------------------------------
# with_lock <cmd> [args...]: run cmd (function or program) holding the lock.
# SHELLOS_NO_LOCK=1 skips the lock, used only to demonstrate the corruption.
# Not re-entrant: never call with_lock from inside something already locked.
with_lock() {
    if [[ "${SHELLOS_NO_LOCK:-0}" == "1" ]]; then
        "$@"
        return $?
    fi
    (
        flock -x 9 || exit 1
        "$@"
    ) 9>"$LOCK_FILE"
}

# ---- Counting semaphore ---------------------------------------------------
# slots.fifo holds one byte per free slot. fd 8 is opened read-write (<>) so
# opening never blocks and the fifo survives with no other reader/writer.

# sem_init <slots>: create the fifo and put <slots> tokens in it.
sem_init() {
    local n="$1" i
    rm -f "$SLOT_FIFO"
    mkfifo "$SLOT_FIFO" || return 1
    sem_open
    for ((i = 0; i < n; i++)); do
        printf 'x' >&8
    done
}

# sem_open: attach this process to an existing fifo (fd 8). Call once per process.
sem_open() {
    exec 8<>"$SLOT_FIFO"
}

# sem_acquire: block until a token is free, then take it.
sem_acquire() {
    local tok
    read -r -n 1 -u 8 tok
}

# sem_try_acquire [timeout_s]: try to take one token without blocking indefinitely.
# With timeout 0 (default), returns immediately if no token is available.
sem_try_acquire() {
    local timeout="${1:-0}" tok=""
    if [[ "$timeout" == "0" ]]; then
        read -t 0 -u 8 2>/dev/null || return 1
        read -r -n 1 -t 0.001 -u 8 tok 2>/dev/null && [[ -n "$tok" ]]
    else
        read -r -n 1 -t "$timeout" -u 8 tok 2>/dev/null && [[ -n "$tok" ]]
    fi
}

# sem_release: give one token back.
sem_release() {
    printf 'x' >&8
}

# sem_destroy: close fd 8 and delete the fifo (call from the daemon's trap).
sem_destroy() {
    exec 8>&- 2>/dev/null
    rm -f "$SLOT_FIFO"
}

# ---- Process liveness verification ------------------------------------------
# is_shellos_pid <pid> [subcmd]: return 0 only if <pid> is alive (not Z/X/x)
# and /proc/<pid>/cmdline corresponds to shellos (and optional subcommand).
is_shellos_pid() {
    local pid="$1" subcmd="${2:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -r "/proc/$pid/stat" && -r "/proc/$pid/cmdline" ]] || return 1

    local stat_line="" after="" state=""
    if ! { IFS= read -r stat_line < "/proc/$pid/stat"; } 2>/dev/null; then
        return 1
    fi
    after="${stat_line##*) }"
    state="${after%% *}"
    case "$state" in
        Z|X|x|"") return 1 ;;
    esac

    local cmdline=""
    cmdline=$({ tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null) || return 1
    [[ -n "$cmdline" ]] || return 1
    [[ "$cmdline" =~ (^|[[:space:]/])shellos([[:space:]]|$) ]] || return 1
    if [[ -n "$subcmd" ]]; then
        [[ "$cmdline" =~ (^|[[:space:]])${subcmd}([[:space:]]|$) ]] || return 1
    fi
    return 0
}
