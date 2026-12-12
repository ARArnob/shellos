#!/usr/bin/env bash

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

# fd 8 <> keeps fifo open without blocking
sem_init() {
    local n="$1" i
    rm -f "$SLOT_FIFO"
    mkfifo "$SLOT_FIFO" || return 1
    sem_open
    for ((i = 0; i < n; i++)); do
        printf 'x' >&8
    done
}

sem_open() {
    exec 8<>"$SLOT_FIFO"
}

sem_acquire() {
    local tok
    read -r -n 1 -u 8 tok
}

sem_try_acquire() {
    local timeout="${1:-0}" tok=""
    if [[ "$timeout" == "0" ]]; then
        read -t 0 -u 8 2>/dev/null || return 1
        read -r -n 1 -t 0.001 -u 8 tok 2>/dev/null && [[ -n "$tok" ]]
    else
        read -r -n 1 -t "$timeout" -u 8 tok 2>/dev/null && [[ -n "$tok" ]]
    fi
}

sem_release() {
    printf 'x' >&8
}

sem_destroy() {
    exec 8>&- 2>/dev/null
    rm -f "$SLOT_FIFO"
}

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
