#!/usr/bin/env bash

sched_signal_tree() {
    local sig="$1" root="$2"
    [[ -n "$root" && "$root" != "-" ]] || return 0

    local -a tree=()
    local desc
    desc=$(ps -eo pid=,ppid= 2>/dev/null | awk -v root="$root" '
        { kids[$2] = kids[$2] " " $1 }
        END {
            q[1] = root; head = 1; tail = 1
            while (head <= tail) {
                p = q[head++]
                n = split(kids[p], arr, " ")
                for (i = 1; i <= n; i++) {
                    if (arr[i] != "" && !(arr[i] in seen)) {
                        seen[arr[i]] = 1
                        q[++tail] = arr[i]
                        print arr[i]
                    }
                }
            }
        }
    ')
    if [[ -n "$desc" ]]; then
        mapfile -t tree <<< "$desc"
    fi

    case "$sig" in
        KILL)
            kill -CONT "$root" "${tree[@]}" 2>/dev/null || true
            kill -KILL "${tree[@]}" "$root" 2>/dev/null || true
            ;;
        STOP)
            kill -STOP "$root" "${tree[@]}" 2>/dev/null || true
            ;;
        CONT)
            kill -CONT "$root" "${tree[@]}" 2>/dev/null || true
            ;;
        *)
            kill -"$sig" "$root" "${tree[@]}" 2>/dev/null || true
            ;;
    esac
}

_sched_proc_state() {
    local pid="$1" line=""
    if ! { IFS= read -r line < "/proc/$pid/stat"; } 2>/dev/null; then
        _SCHED_PROC_STATE="MISSING"
        return 0
    fi
    local after="${line##*) }"
    _SCHED_PROC_STATE="${after%% *}"
}

_sched_is_dead_state() {
    case "$1" in
        Z|X|x|MISSING) return 0 ;;
        *) return 1 ;;
    esac
}

_sched_is_job_pid_alive() {
    local pid="$1" cmd="$2"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    [[ -O "/proc/$pid" && -r "/proc/$pid/stat" && -r "/proc/$pid/cmdline" ]] || return 1

    _sched_proc_state "$pid"
    _sched_is_dead_state "$_SCHED_PROC_STATE" && return 1

    local cmdline=""
    cmdline=$({ tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null) || return 1
    [[ -n "$cmdline" ]] || return 1

    local -a args=()
    IFS=' ' read -r -a args <<< "$cmd"
    (( ${#args[@]} > 0 )) || return 1

    local arg0="${args[0]}" base0
    base0=$(basename -- "$arg0")
    [[ "$cmdline" == *"$arg0"* || "$cmdline" == *"$base0"* ]] || return 1

    if (( ${#args[@]} >= 2 )) && [[ "${args[1]}" != -* ]]; then
        local arg1="${args[1]}" base1
        base1=$(basename -- "$arg1")
        [[ "$cmdline" == *"$arg1"* || "$cmdline" == *"$base1"* ]] || return 1
    fi
    return 0
}
