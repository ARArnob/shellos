#!/usr/bin/env bash
# scheduler.sh - ShellOS scheduler daemon supporting fcfs, sjf, priority, and rr.

# ---- Memory manager integration & stubs -------------------------------------
_sched_init_mm_stubs() {
    if [[ -f "$SHELLOS_HOME/lib/memmgr.sh" ]]; then
        # shellcheck source=/dev/null
        source "$SHELLOS_HOME/lib/memmgr.sh"
    fi

    if ! declare -F mm_init >/dev/null 2>&1; then
        mm_init() { :; }
    fi
    if ! declare -F mm_alloc >/dev/null 2>&1; then
        mm_alloc() {
            local _job_id="$1" mem_kb="$2"
            printf '0|%s\n' "$mem_kb"
            return 0
        }
    fi
    if ! declare -F mm_free >/dev/null 2>&1; then
        mm_free() { :; }
    fi
    if ! declare -F mm_status >/dev/null 2>&1; then
        mm_status() { echo "memmgr: stub (unbounded)"; }
    fi
}

# ---- Process tree signaling & /proc/<pid>/stat inspection -------------------
# sched_signal_tree <SIG> <root_pid>: signal root_pid and all descendants.
# Captures the process tree before signaling so reparenting cannot hide children.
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

# Reads /proc/<pid>/stat into _SCHED_PROC_STATE without spawning subshells.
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

# ---- Locked job-table state transitions -------------------------------------
# Executed via with_lock (subshell); never call jt_set / with_lock from inside.
_sched_reap_locked() {
    local id="$1" rc="$2" oom="$3" row state mem_kb kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ mem_kb _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" != "TERMINATED" ]] || return 1

    if [[ "$kill_reason" == "USER" ]]; then
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" "$rc" \
            "${JT_COL[kill_reason]}" USER || return 1
        ev_log "$id" KILL_USER "state_was=$state"
    elif (( oom )); then
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" "$rc" \
            "${JT_COL[kill_reason]}" MEM || return 1
        ev_log "$id" KILL_MEM "mem_kb=$mem_kb exit=$rc"
    else
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" "$rc" \
            "${JT_COL[kill_reason]}" - || return 1
        ev_log "$id" END "exit=$rc"
    fi
    return 0
}

_sched_kill_unstarted_locked() {
    local id="$1" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" != "TERMINATED" && "$kill_reason" == "USER" ]] || return 1
    _jt_set_fields_locked "$id" \
        "${JT_COL[state]}" TERMINATED \
        "${JT_COL[exit_code]}" - \
        "${JT_COL[kill_reason]}" USER || return 1
    ev_log "$id" KILL_USER "state_was=$state"
    return 0
}

_sched_admit_locked() {
    local id="$1" part_id="$2" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" == "NEW" || "$state" == "WAITING_MEM" ]] || return 1

    if [[ "$kill_reason" == "USER" ]]; then
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" - \
            "${JT_COL[kill_reason]}" USER || return 1
        ev_log "$id" KILL_USER "state_was=$state"
        return 2
    fi

    _jt_set_fields_locked "$id" \
        "${JT_COL[state]}" READY \
        "${JT_COL[part_id]}" "$part_id" || return 1
    ev_log "$id" ADMIT "part=$part_id"
    return 0
}

_sched_wait_mem_locked() {
    local id="$1" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    if [[ "$state" == "NEW" && "$kill_reason" != "USER" ]]; then
        _jt_set_fields_locked "$id" "${JT_COL[state]}" WAITING_MEM || return 1
        ev_log "$id" WAIT_MEM
    fi
}

_sched_stop_locked() {
    local id="$1" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" == "RUNNING" && "$kill_reason" != "USER" ]] || return 1
    _jt_set_fields_locked "$id" "${JT_COL[state]}" STOPPED || return 1
    ev_log "$id" STOP
    return 0
}

_sched_cont_locked() {
    local id="$1" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 1
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" == "STOPPED" && "$kill_reason" != "USER" ]] || return 1
    _jt_set_fields_locked "$id" "${JT_COL[state]}" RUNNING || return 1
    ev_log "$id" CONT
    return 0
}

_sched_start_locked() {
    local id="$1" cpid="$2" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 2
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    if [[ "$state" != "READY" || "$kill_reason" == "USER" ]]; then
        return 2
    fi
    _jt_set_fields_locked "$id" \
        "${JT_COL[state]}" RUNNING \
        "${JT_COL[pid]}" "$cpid" || return 1
    ev_log "$id" START "pid=$cpid"
    return 0
}

# ---- Round-robin queue helpers ----------------------------------------------
_rr_remove() {
    local target="$1" item
    local -a next=()
    for item in "${_RR_QUEUE[@]}"; do
        [[ "$item" != "$target" ]] && next+=("$item")
    done
    _RR_QUEUE=("${next[@]}")
}

_rr_push() {
    local target="$1" item
    for item in "${_RR_QUEUE[@]}"; do
        [[ "$item" == "$target" ]] && return 0
    done
    _RR_QUEUE+=("$target")
}

# ---- Daemon runtime state & snapshot loading --------------------------------
_sched_reset_state() {
    _SCHED_RUNNING=1
    _SCHED_CLEANED=0
    _SCHED_SIGNALED=0
    _SCHED_ACTIVE_POLICY="$DEFAULT_POLICY"
    declare -gA _SLOT_HELD=()
    declare -gA _SLICE_START_MS=()
    declare -gA _JOB_LIMIT_KB=()
    declare -ga _RR_QUEUE=()
}

_sched_load_active() {
    _ACT_IDS=()
    declare -gA _ACT_CMD=() _ACT_PRIO=() _ACT_BURST=() _ACT_MEM=() _ACT_ARR=() \
        _ACT_STATE=() _ACT_PID=() _ACT_PART=() _ACT_TSUBMIT=() _ACT_KILL=()
    local id owner cmd prio burst mem arr state pid part t_sub exit_c kreason
    while IFS='|' read -r id owner cmd prio burst mem arr state pid part t_sub exit_c kreason; do
        [[ -n "$id" && "$state" != "TERMINATED" ]] || continue
        _ACT_IDS+=("$id")
        _ACT_CMD[$id]="$cmd"
        _ACT_PRIO[$id]="$prio"
        _ACT_BURST[$id]="$burst"
        _ACT_MEM[$id]="$mem"
        _ACT_ARR[$id]="$arr"
        _ACT_STATE[$id]="$state"
        _ACT_PID[$id]="$pid"
        _ACT_PART[$id]="$part"
        _ACT_TSUBMIT[$id]="$t_sub"
        _ACT_KILL[$id]="$kreason"
    done < "$JOB_TABLE"
}

_sched_read_policy() {
    local pol=""
    if [[ -r "$POLICY_FILE" ]]; then
        IFS= read -r pol < "$POLICY_FILE" 2>/dev/null || pol=""
        pol="${pol//[[:space:]]/}"
    fi
    case "$pol" in
        fcfs|sjf|priority|rr) _SCHED_ACTIVE_POLICY="$pol" ;;
    esac
}

_sched_reap_job() {
    local id="$1" pid="$2" part_id="$3" rc=0 oom=0
    if [[ -n "$pid" && "$pid" != "-" ]]; then
        wait "$pid" 2>/dev/null
        rc=$?
    fi
    if (( rc == 134 )) || grep -Eq 'SHELLOS_OOM|Cannot allocate memory|xrealloc' "$LOG_DIR/${id}.err" 2>/dev/null; then
        oom=1
    fi
    with_lock _sched_reap_locked "$id" "$rc" "$oom" || true

    if [[ "${_SLOT_HELD[$id]:-0}" == "1" ]]; then
        sem_release
        unset "_SLOT_HELD[$id]"
    fi
    if [[ -n "$part_id" && "$part_id" != "-" ]]; then
        mm_free "$id"
        unset "_JOB_LIMIT_KB[$id]"
    fi
    _rr_remove "$id"
    unset "_SLICE_START_MS[$id]"
}

# Reconcile dead children and USER-killed jobs across all non-TERMINATED states.
_sched_reconcile() {
    local id state pid part kreason
    for id in "${_ACT_IDS[@]}"; do
        state="${_ACT_STATE[$id]}"
        pid="${_ACT_PID[$id]}"
        part="${_ACT_PART[$id]}"
        kreason="${_ACT_KILL[$id]}"

        if [[ "$state" == "RUNNING" || "$state" == "STOPPED" ]]; then
            _sched_proc_state "$pid"
            if _sched_is_dead_state "$_SCHED_PROC_STATE"; then
                _sched_reap_job "$id" "$pid" "$part"
                _ACT_STATE[$id]="TERMINATED"
            elif [[ "$kreason" == "USER" ]]; then
                sched_signal_tree KILL "$pid"
                _sched_proc_state "$pid"
                if _sched_is_dead_state "$_SCHED_PROC_STATE"; then
                    _sched_reap_job "$id" "$pid" "$part"
                    _ACT_STATE[$id]="TERMINATED"
                else
                    _rr_remove "$id"
                fi
            fi
        elif [[ "$kreason" == "USER" ]]; then
            if with_lock _sched_kill_unstarted_locked "$id"; then
                if [[ -n "$part" && "$part" != "-" ]]; then
                    mm_free "$id"
                    unset "_JOB_LIMIT_KB[$id]"
                fi
                _rr_remove "$id"
                _ACT_STATE[$id]="TERMINATED"
            fi
        fi
    done
}

# Admit WAITING_MEM and arrived NEW jobs via mm_alloc, ordered by absolute arrival then id.
_sched_admit() {
    local now="$1" id state abs_arr
    local -a candidates=()
    for id in "${_ACT_IDS[@]}"; do
        state="${_ACT_STATE[$id]}"
        [[ "${_ACT_KILL[$id]}" != "USER" ]] || continue
        if [[ "$state" == "WAITING_MEM" ]]; then
            abs_arr=$(( ${_ACT_TSUBMIT[$id]} + ${_ACT_ARR[$id]} ))
            candidates+=("$abs_arr:$id")
        elif [[ "$state" == "NEW" ]]; then
            abs_arr=$(( ${_ACT_TSUBMIT[$id]} + ${_ACT_ARR[$id]} ))
            (( now >= abs_arr )) && candidates+=("$abs_arr:$id")
        fi
    done
    (( ${#candidates[@]} > 0 )) || return 0

    local sorted entry alloc_res part_id limit_kb rc
    mapfile -t sorted < <(printf '%s\n' "${candidates[@]}" | sort -t: -k1,1n -k2,2n)
    for entry in "${sorted[@]}"; do
        id="${entry#*:}"
        state="${_ACT_STATE[$id]}"
        if alloc_res=$(mm_alloc "$id" "${_ACT_MEM[$id]}"); then
            part_id="${alloc_res%%|*}"
            limit_kb="${alloc_res#*|}"
            _JOB_LIMIT_KB[$id]="$limit_kb"
            with_lock _sched_admit_locked "$id" "$part_id"
            rc=$?
            if (( rc == 0 )); then
                _ACT_STATE[$id]="READY"
                _ACT_PART[$id]="$part_id"
                _rr_push "$id"
            else
                mm_free "$id"
                unset "_JOB_LIMIT_KB[$id]"
                (( rc == 2 )) && _ACT_STATE[$id]="TERMINATED"
            fi
        elif [[ "$state" == "NEW" ]]; then
            with_lock _sched_wait_mem_locked "$id"
            _ACT_STATE[$id]="WAITING_MEM"
        fi
    done
}

_sched_has_waiting_runnable() {
    local id state
    for id in "${_ACT_IDS[@]}"; do
        state="${_ACT_STATE[$id]}"
        if [[ ("$state" == "READY" || "$state" == "STOPPED") && "${_ACT_KILL[$id]}" != "USER" ]]; then
            return 0
        fi
    done
    return 1
}

# Preempt RUNNING jobs whose RR quantum expired when other runnable jobs are waiting.
_sched_preempt_rr() {
    [[ "$_SCHED_ACTIVE_POLICY" == "rr" ]] || return 0
    _sched_has_waiting_runnable || return 0

    local now="$1" id pid slice_start elapsed
    for id in "${_ACT_IDS[@]}"; do
        [[ "${_ACT_STATE[$id]}" == "RUNNING" && "${_ACT_KILL[$id]}" != "USER" ]] || continue
        pid="${_ACT_PID[$id]}"
        slice_start="${_SLICE_START_MS[$id]:-$now}"
        elapsed=$(( now - slice_start ))
        (( elapsed >= QUANTUM_MS )) || continue

        _sched_proc_state "$pid"
        if _sched_is_dead_state "$_SCHED_PROC_STATE"; then
            _sched_reap_job "$id" "$pid" "${_ACT_PART[$id]}"
            _ACT_STATE[$id]="TERMINATED"
            continue
        fi

        sched_signal_tree STOP "$pid"
        _sched_proc_state "$pid"
        if _sched_is_dead_state "$_SCHED_PROC_STATE"; then
            _sched_reap_job "$id" "$pid" "${_ACT_PART[$id]}"
            _ACT_STATE[$id]="TERMINATED"
            continue
        fi

        if with_lock _sched_stop_locked "$id"; then
            _ACT_STATE[$id]="STOPPED"
            if [[ "${_SLOT_HELD[$id]:-0}" == "1" ]]; then
                sem_release
                unset "_SLOT_HELD[$id]"
            fi
            unset "_SLICE_START_MS[$id]"
            _rr_push "$id"
        fi
    done
}

_sched_is_runnable() {
    local id="$1"
    local state="${_ACT_STATE[$id]:-}"
    [[ ("$state" == "READY" || "$state" == "STOPPED") && "${_ACT_KILL[$id]:-}" != "USER" ]]
}

# Pick next runnable job ID according to _SCHED_ACTIVE_POLICY; sets _PICKED_ID or returns 1.
_sched_pick_next() {
    local id best_id=""
    _PICKED_ID=""
    if [[ "$_SCHED_ACTIVE_POLICY" == "rr" ]]; then
        for id in "${_RR_QUEUE[@]}"; do
            if _sched_is_runnable "$id"; then
                best_id="$id"
                break
            fi
        done
        if [[ -n "$best_id" ]]; then
            _rr_remove "$best_id"
            _PICKED_ID="$best_id"
            return 0
        fi
        # Fallback: pick by arrival if runnable jobs were not yet in _RR_QUEUE
    fi

    local best_k1="" best_k2="" k1 k2
    for id in "${_ACT_IDS[@]}"; do
        _sched_is_runnable "$id" || continue
        k2=$(( ${_ACT_TSUBMIT[$id]} + ${_ACT_ARR[$id]} ))
        case "$_SCHED_ACTIVE_POLICY" in
            sjf)      k1="${_ACT_BURST[$id]}" ;;
            priority) k1="${_ACT_PRIO[$id]}" ;;
            *)        k1="$k2" ;;
        esac
        if [[ -z "$best_id" ]] \
            || (( k1 < best_k1 )) \
            || (( k1 == best_k1 && k2 < best_k2 )) \
            || (( k1 == best_k1 && k2 == best_k2 && id < best_id )); then
            best_id="$id"
            best_k1="$k1"
            best_k2="$k2"
        fi
    done

    [[ -n "$best_id" ]] || return 1
    _rr_remove "$best_id"
    _PICKED_ID="$best_id"
    return 0
}

_sched_dispatch() {
    local pick_id state pid kb cpid rc
    local -a args=()

    while sem_try_acquire; do
        if ! _sched_pick_next; then
            sem_release
            break
        fi
        pick_id="$_PICKED_ID"

        state="${_ACT_STATE[$pick_id]}"
        if [[ "$state" == "STOPPED" ]]; then
            pid="${_ACT_PID[$pick_id]}"
            _sched_proc_state "$pid"
            if _sched_is_dead_state "$_SCHED_PROC_STATE"; then
                sem_release
                _sched_reap_job "$pick_id" "$pid" "${_ACT_PART[$pick_id]}"
                _ACT_STATE[$pick_id]="TERMINATED"
                continue
            fi
            if with_lock _sched_cont_locked "$pick_id"; then
                sched_signal_tree CONT "$pid"
                _SLOT_HELD[$pick_id]=1
                _SLICE_START_MS[$pick_id]=$(now_ms)
                _ACT_STATE[$pick_id]="RUNNING"
            else
                sem_release
                _ACT_KILL[$pick_id]="USER"
            fi
        elif [[ "$state" == "READY" ]]; then
            if [[ "$(jt_get "$pick_id" kill_reason)" == "USER" ]]; then
                sem_release
                if with_lock _sched_kill_unstarted_locked "$pick_id"; then
                    if [[ -n "${_ACT_PART[$pick_id]}" && "${_ACT_PART[$pick_id]}" != "-" ]]; then
                        mm_free "$pick_id"
                        unset "_JOB_LIMIT_KB[$pick_id]"
                    fi
                fi
                _ACT_STATE[$pick_id]="TERMINATED"
                continue
            fi

            IFS=' ' read -r -a args <<< "${_ACT_CMD[$pick_id]}"
            if (( ${#args[@]} == 0 )); then
                sem_release
                continue
            fi

            kb="${_JOB_LIMIT_KB[$pick_id]:-${_ACT_MEM[$pick_id]}}"
            [[ "$kb" =~ ^[0-9]+$ ]] || kb=0

            # Launch directly in the daemon shell so $! is a direct child of the daemon.
            (
                exec 8>&- 9>&-
                (( kb > 0 )) && ulimit -v "$kb"
                exec "${args[@]}"
            ) > "$LOG_DIR/${pick_id}.out" 2> "$LOG_DIR/${pick_id}.err" &
            cpid=$!

            with_lock _sched_start_locked "$pick_id" "$cpid"
            rc=$?
            if (( rc == 0 )); then
                _SLOT_HELD[$pick_id]=1
                _SLICE_START_MS[$pick_id]=$(now_ms)
                _ACT_STATE[$pick_id]="RUNNING"
                _ACT_PID[$pick_id]="$cpid"
            else
                sched_signal_tree KILL "$cpid"
                wait "$cpid" 2>/dev/null
                rc=$?
                sem_release
                with_lock _sched_reap_locked "$pick_id" "$rc" 0 || true
                if [[ -n "${_ACT_PART[$pick_id]}" && "${_ACT_PART[$pick_id]}" != "-" ]]; then
                    mm_free "$pick_id"
                    unset "_JOB_LIMIT_KB[$pick_id]"
                fi
                _ACT_STATE[$pick_id]="TERMINATED"
            fi
        else
            sem_release
        fi
    done
}

# ---- Trap handlers & daemon entrypoint --------------------------------------
_sched_cleanup() {
    (( _SCHED_CLEANED )) && return 0
    _SCHED_CLEANED=1

    local id owner cmd prio burst mem arr state pid part t_sub exit_c kreason rc
    if [[ -f "$JOB_TABLE" ]]; then
        while IFS='|' read -r id owner cmd prio burst mem arr state pid part t_sub exit_c kreason; do
            [[ -n "$id" && "$state" != "TERMINATED" ]] || continue
            if [[ "$pid" != "-" ]]; then
                sched_signal_tree KILL "$pid"
                wait "$pid" 2>/dev/null
                rc=$?
                with_lock _jt_set_fields_locked "$id" \
                    "${JT_COL[state]}" TERMINATED \
                    "${JT_COL[exit_code]}" "$rc" \
                    "${JT_COL[kill_reason]}" USER || true
                ev_log "$id" KILL_STOP "daemon_stop"
            elif [[ "$state" == "READY" ]]; then
                jt_reset_to_new "$id" || true
            fi
            if [[ -n "$part" && "$part" != "-" ]]; then
                mm_free "$id"
            fi
        done < "$JOB_TABLE"
    fi

    sem_destroy
    rm -f "$PID_FILE"
}

_sched_on_signal() {
    if (( _SCHED_SIGNALED )); then
        _sched_cleanup
        trap - EXIT
        exit 0
    fi
    _SCHED_SIGNALED=1
    _SCHED_RUNNING=0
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

_sched_recover_from_crash() {
    rm -f "$RUNTIME"/.jt.* "$RUNTIME"/.pid.* "$RUNTIME"/.policy.* \
          "$RUNTIME"/.memconf.* "$RUNTIME"/.memblk.* "$RUNTIME"/.mmres.* \
          "$RUNTIME"/.daemon.conf.* 2>/dev/null || true

    [[ -s "$JOB_TABLE" ]] || return 0

    local -a recover_rows=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && recover_rows+=("$line")
    done < "$JOB_TABLE"

    local id owner cmd prio burst mem arr state pid part t_sub exit_c kreason tries
    for line in "${recover_rows[@]}"; do
        IFS='|' read -r id owner cmd prio burst mem arr state pid part t_sub exit_c kreason <<< "$line"
        [[ -n "$id" && "$state" != "TERMINATED" ]] || continue

        if [[ "$state" == "RUNNING" || "$state" == "STOPPED" ]]; then
            if [[ "$pid" != "-" ]] && _sched_is_job_pid_alive "$pid" "$cmd"; then
                sched_signal_tree KILL "$pid"
                tries=0
                while (( tries < 20 )); do
                    _sched_proc_state "$pid"
                    _sched_is_dead_state "$_SCHED_PROC_STATE" && break
                    sleep 0.01
                    tries=$((tries + 1))
                done
            fi
            jt_recover_interrupted "$id" || true
        elif [[ "$state" == "READY" ]]; then
            jt_reset_to_new "$id" || true
        elif [[ "$state" == "WAITING_MEM" && "$kreason" == "USER" ]]; then
            with_lock _sched_kill_unstarted_locked "$id" || true
        fi
    done
}

_sched_main() {
    local mm_mode="$1" mm_fit="$2" mm_sizes="$3"
    _sched_init_mm_stubs
    _sched_reset_state
    _sched_recover_from_crash

    mm_init "$mm_mode" "$mm_fit" "$mm_sizes" || return 1
    sem_init "$SLOTS" || return 1

    local tmp_pid
    tmp_pid=$(mktemp "$RUNTIME/.pid.XXXXXX") || { sem_destroy; return 1; }
    printf '%s\n' "$BASHPID" > "$tmp_pid" && mv "$tmp_pid" "$PID_FILE" || {
        rm -f "$tmp_pid"
        sem_destroy
        return 1
    }

    trap '_sched_on_signal' INT TERM
    trap '_sched_cleanup' EXIT

    local poll_sec now
    printf -v poll_sec '%d.%03d' $(( POLL_MS / 1000 )) $(( POLL_MS % 1000 ))

    while (( _SCHED_RUNNING )); do
        now=$(now_ms)
        _sched_read_policy
        _sched_load_active
        _sched_reconcile
        _sched_admit "$now"
        _sched_preempt_rr "$now"
        _sched_dispatch
        (( _SCHED_RUNNING )) && sleep "$poll_sec"
    done

    _sched_cleanup
    trap - EXIT
}

sched_start() {
    local daemonize=0 policy_arg=""
    local mm_mode="${MM_MODE:-MVT}" mm_fit="${MM_FIT:-first}" mm_sizes="${MM_SIZES:-1048576}"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -s|--slots)
                [[ "$2" =~ ^[0-9]+$ && "$2" -gt 0 ]] || die "start: slots must be a positive integer"
                SLOTS="$2"; shift 2 ;;
            -q|--quantum)
                [[ "$2" =~ ^[0-9]+$ && "$2" -gt 0 ]] || die "start: quantum must be a positive integer"
                QUANTUM_MS="$2"; shift 2 ;;
            -p|--policy)
                [[ " $VALID_POLICIES " == *" $2 "* ]] || die "start: invalid policy '$2'"
                policy_arg="$2"; shift 2 ;;
            --mm-mode)  mm_mode="$2"; shift 2 ;;
            --mm-fit)   mm_fit="$2"; shift 2 ;;
            --mm-sizes) mm_sizes="$2"; shift 2 ;;
            -d|--daemon) daemonize=1; shift ;;
            *) die "start: unknown option '$1'" ;;
        esac
    done

    if [[ -f "$PID_FILE" ]]; then
        local existing
        existing=$(<"$PID_FILE") 2>/dev/null || existing=""
        if is_shellos_pid "$existing" start; then
            die "start: scheduler is already running (pid $existing)"
        fi
        rm -f "$PID_FILE"
    fi

    if [[ -n "$policy_arg" ]]; then
        cmd_policy "$policy_arg" >/dev/null
    fi

    local tmp_conf
    tmp_conf=$(mktemp "$RUNTIME/.daemon.conf.XXXXXX") || die "start: failed to create daemon.conf"
    if ! { printf 'SLOTS=%s\nQUANTUM_MS=%s\n' "$SLOTS" "$QUANTUM_MS" > "$tmp_conf" \
        && mv "$tmp_conf" "$RUNTIME/daemon.conf"; }; then
        rm -f "$tmp_conf"
        die "start: failed to write $RUNTIME/daemon.conf"
    fi

    if (( daemonize )); then
        _sched_main "$mm_mode" "$mm_fit" "$mm_sizes" </dev/null >/dev/null 2>>"$RUNTIME/scheduler.err" &
        local bg_pid=$! tries=0 dpid=""
        while (( tries < 50 )); do
            if [[ -s "$PID_FILE" ]]; then
                dpid=$(<"$PID_FILE") 2>/dev/null || dpid=""
                if [[ "$dpid" == "$bg_pid" ]] && is_shellos_pid "$dpid" start; then
                    echo "Scheduler started (pid $dpid)"
                    return 0
                fi
            fi
            kill -0 "$bg_pid" 2>/dev/null || die "start: scheduler daemon failed to start"
            sleep 0.02
            tries=$((tries + 1))
        done
        die "start: timed out waiting for scheduler pid file"
    else
        _sched_main "$mm_mode" "$mm_fit" "$mm_sizes"
    fi
}
