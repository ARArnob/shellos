#!/usr/bin/env bash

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
