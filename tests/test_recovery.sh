#!/usr/bin/env bash

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"
CPU_JOB="$HERE/tests/sample_jobs/cpu_job.sh"
source "$HERE/lib/config.sh"
source "$HERE/lib/sync.sh"

export CPU_ITERS_PER_UNIT=1000000

PASS_CNT=0
FAIL_CNT=0
CUR_RT=""
BG_PID=""
TOTAL_START=$SECONDS

cleanup_case() {
    if [[ -n "$BG_PID" ]] && kill -0 "$BG_PID" 2>/dev/null; then
        kill -KILL "$BG_PID" 2>/dev/null || true
        wait "$BG_PID" 2>/dev/null || true
    fi
    BG_PID=""

    if [[ -n "$CUR_RT" && -d "$CUR_RT" ]]; then
        if [[ -f "$CUR_RT/scheduler.pid" ]]; then
            local dpid=""
            dpid=$(<"$CUR_RT/scheduler.pid") 2>/dev/null || dpid=""
            if [[ -n "$dpid" ]] && is_shellos_pid "$dpid" start; then
                SHELLOS_RUNTIME="$CUR_RT" "$SHELLOS" stop >/dev/null 2>&1 || kill -KILL "$dpid" 2>/dev/null || true
            fi
        fi
        if [[ -f "$CUR_RT/job_table.db" ]]; then
            local jpid
            while read -r jpid; do
                [[ "$jpid" =~ ^[0-9]+$ ]] || continue
                if [[ -r "/proc/$jpid/cmdline" ]] && tr '\0' ' ' < "/proc/$jpid/cmdline" 2>/dev/null | grep -q "cpu_job.sh"; then
                    kill -CONT "$jpid" 2>/dev/null || true
                    kill -KILL "$jpid" 2>/dev/null || true
                fi
            done < <(awk -F'|' '$9 ~ /^[0-9]+$/ { print $9 }' "$CUR_RT/job_table.db")
        fi
        rm -rf "$CUR_RT"
    fi
    CUR_RT=""
}
trap cleanup_case EXIT INT TERM

new_rt() {
    cleanup_case
    CUR_RT=$(mktemp -d) || exit 1
    export SHELLOS_RUNTIME="$CUR_RT"
}

wait_for() {
    local cond="$1" timeout_s="${2:-5}"
    local max_tries=$(( timeout_s * 10 )) i=0
    while (( i < max_tries )); do
        if eval "$cond"; then
            return 0
        fi
        sleep 0.1
        i=$(( i + 1 ))
    done
    return 1
}

pass_case() {
    echo "PASS $1"
    PASS_CNT=$((PASS_CNT + 1))
}

fail_case() {
    echo "FAIL $1: $2"
    FAIL_CNT=$((FAIL_CNT + 1))
}

# A killed orphan stays a zombie (state Z) until PID 1 reaps it.
proc_alive() {
    local pid="$1" line=""
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    { IFS= read -r line < "/proc/$pid/stat"; } 2>/dev/null || return 1
    local after="${line##*) }"
    local state="${after%% *}"
    [[ -n "$state" && "$state" != "Z" && "$state" != "X" && "$state" != "x" ]]
}

case_c1() {
    new_rt
    "$SHELLOS" start -s 1 -p fcfs -d >/dev/null || { fail_case C1 "initial start failed"; return; }
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null || { fail_case C1 "submit failed"; return; }
    if ! wait_for 'grep -q "^[0-9]*|1|START|" "$CUR_RT/events.log" 2>/dev/null' 6; then
        fail_case C1 "timed out waiting for job 1 START"; return
    fi

    local dpid old_pid
    dpid=$(<"$CUR_RT/scheduler.pid")
    old_pid=$(awk -F'|' '$1 == 1 { print $9 }' "$CUR_RT/job_table.db")
    [[ "$old_pid" =~ ^[0-9]+$ ]] || { fail_case C1 "missing job 1 pid ($old_pid)"; return; }

    kill -9 "$dpid" 2>/dev/null || true
    wait_for '! kill -0 "$dpid" 2>/dev/null' 3 || true

    "$SHELLOS" start -s 1 -p fcfs -d >/dev/null || { fail_case C1 "restart failed"; return; }
    "$SHELLOS" stop >/dev/null 2>&1 || true

    local st term_cnt cr_cnt
    st=$(awk -F'|' '$1 == 1 { print $8 }' "$CUR_RT/job_table.db")
    cr_cnt=$(awk -F'|' '$2 == 1 && $3 == "KILL_USER" && $4 ~ /crash_recovery/ { c++ } END { print c+0 }' "$CUR_RT/events.log")
    term_cnt=$(awk -F'|' '$2 == 1 && ($3 == "END" || $3 ~ /^KILL_/) { c++ } END { print c+0 }' "$CUR_RT/events.log")

    if [[ "$st" != "TERMINATED" ]]; then
        fail_case C1 "job 1 state='$st' (expected TERMINATED)"; return
    fi
    if (( cr_cnt != 1 )); then
        fail_case C1 "KILL_USER crash_recovery count=$cr_cnt (expected 1)"; return
    fi
    if (( term_cnt != 1 )); then
        fail_case C1 "terminal events count=$term_cnt (expected 1)"; return
    fi
    if proc_alive "$old_pid"; then
        fail_case C1 "orphan pid $old_pid still alive"; return
    fi
    pass_case C1
}

case_c2() {
    new_rt
    "$SHELLOS" start -s 1 -p rr -q 200 -d >/dev/null || { fail_case C2 "initial start failed"; return; }
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null

    if ! wait_for 'grep -q "^[0-9]*|1|STOP|" "$CUR_RT/events.log" 2>/dev/null && [[ $(grep -c "|START|" "$CUR_RT/events.log" 2>/dev/null || echo 0) -ge 2 ]]' 8; then
        fail_case C2 "timed out waiting for RR STOP and second job START"; return
    fi

    local dpid pid1 pid2
    dpid=$(<"$CUR_RT/scheduler.pid")
    pid1=$(awk -F'|' '$1 == 1 { print $9 }' "$CUR_RT/job_table.db")
    pid2=$(awk -F'|' '$1 == 2 { print $9 }' "$CUR_RT/job_table.db")
    [[ "$pid1" =~ ^[0-9]+$ && "$pid2" =~ ^[0-9]+$ ]] || { fail_case C2 "missing pids ($pid1, $pid2)"; return; }

    kill -9 "$dpid" 2>/dev/null || true
    wait_for '! kill -0 "$dpid" 2>/dev/null' 3 || true

    "$SHELLOS" start -s 1 -p rr -q 200 -d >/dev/null || { fail_case C2 "restart failed"; return; }

    local st1 st2 new_dpid=""
    st1=$(awk -F'|' '$1 == 1 { print $8 }' "$CUR_RT/job_table.db")
    st2=$(awk -F'|' '$1 == 2 { print $8 }' "$CUR_RT/job_table.db")
    [[ -f "$CUR_RT/scheduler.pid" ]] && new_dpid=$(<"$CUR_RT/scheduler.pid")

    if [[ "$st1" != "TERMINATED" || "$st2" != "TERMINATED" ]]; then
        fail_case C2 "states after restart: j1=$st1 j2=$st2 (expected TERMINATED)"; return
    fi
    if proc_alive "$pid1" || proc_alive "$pid2"; then
        fail_case C2 "orphan process still alive ($pid1 / $pid2)"; return
    fi
    if [[ -z "$new_dpid" || "$new_dpid" == "$dpid" ]] || ! kill -0 "$new_dpid" 2>/dev/null; then
        fail_case C2 "scheduler.pid invalid after restart ('$new_dpid' vs old '$dpid')"; return
    fi
    "$SHELLOS" stop >/dev/null 2>&1 || true
    pass_case C2
}

case_c3() {
    new_rt
    "$SHELLOS" start -s 1 -p fcfs -d >/dev/null || { fail_case C3 "initial start failed"; return; }
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null
    "$SHELLOS" submit -b 1500 -m 32768 -- "$CPU_JOB" 1 >/dev/null

    if ! wait_for 'awk -F"|" "\$1==1 && \$8==\"RUNNING\" {a=1} \$1==2 && \$8==\"READY\" {b=1} END{exit((a&&b)?0:1)}" "$CUR_RT/job_table.db" 2>/dev/null' 6; then
        fail_case C3 "timed out waiting for j1 RUNNING and j2 READY"; return
    fi

    local dpid pid1
    dpid=$(<"$CUR_RT/scheduler.pid")
    pid1=$(awk -F'|' '$1 == 1 { print $9 }' "$CUR_RT/job_table.db")

    kill -9 "$dpid" 2>/dev/null || true
    wait_for '! kill -0 "$dpid" 2>/dev/null' 3 || true

    "$SHELLOS" start -s 1 -p fcfs -d >/dev/null || { fail_case C3 "restart failed"; return; }

    if ! wait_for 'grep -q "^[0-9]*|2|END|exit=0$" "$CUR_RT/events.log" 2>/dev/null' 10; then
        fail_case C3 "job 2 did not reach END exit=0 after restart"; return
    fi
    "$SHELLOS" stop >/dev/null 2>&1 || true

    local st1 st2 ex2 cr1
    st1=$(awk -F'|' '$1 == 1 { print $8 }' "$CUR_RT/job_table.db")
    st2=$(awk -F'|' '$1 == 2 { print $8 }' "$CUR_RT/job_table.db")
    ex2=$(awk -F'|' '$1 == 2 { print $12 }' "$CUR_RT/job_table.db")
    cr1=$(awk -F'|' '$2 == 1 && $3 == "KILL_USER" && $4 ~ /crash_recovery/ { c++ } END { print c+0 }' "$CUR_RT/events.log")

    if [[ "$st1" != "TERMINATED" || "$cr1" != "1" ]] || proc_alive "$pid1"; then
        fail_case C3 "job 1 recovery failed (state=$st1 cr=$cr1)"; return
    fi
    if [[ "$st2" != "TERMINATED" || "$ex2" != "0" ]]; then
        fail_case C3 "job 2 state=$st2 exit=$ex2 (expected TERMINATED exit=0)"; return
    fi
    pass_case C3
}

case_c4() {
    new_rt
    "$SHELLOS" start -s 1 -p rr -q 200 -d >/dev/null || { fail_case C4 "start failed"; return; }
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null

    if ! wait_for 'grep -q "^[0-9]*|1|STOP|" "$CUR_RT/events.log" 2>/dev/null && grep -q "^[0-9]*|2|START|" "$CUR_RT/events.log" 2>/dev/null' 8; then
        fail_case C4 "timed out waiting for RR RUNNING+STOPPED state"; return
    fi

    local pid1 pid2
    pid1=$(awk -F'|' '$1 == 1 { print $9 }' "$CUR_RT/job_table.db")
    pid2=$(awk -F'|' '$1 == 2 { print $9 }' "$CUR_RT/job_table.db")

    "$SHELLOS" stop >/dev/null || { fail_case C4 "shellos stop failed"; return; }

    local ks1 ks2
    ks1=$(awk -F'|' '$2 == 1 && $3 == "KILL_STOP" { c++ } END { print c+0 }' "$CUR_RT/events.log")
    ks2=$(awk -F'|' '$2 == 2 && $3 == "KILL_STOP" { c++ } END { print c+0 }' "$CUR_RT/events.log")
    if (( ks1 != 1 || ks2 != 1 )); then
        fail_case C4 "KILL_STOP counts j1=$ks1 j2=$ks2 (expected 1 each)"; return
    fi
    if proc_alive "$pid1" || proc_alive "$pid2"; then
        fail_case C4 "cpu_job process left running ($pid1 / $pid2)"; return
    fi
    if [[ -e "$CUR_RT/scheduler.pid" ]]; then
        fail_case C4 "scheduler.pid still exists after stop"; return
    fi
    pass_case C4
}

case_c5() {
    new_rt
    sleep 300 >/dev/null 2>&1 &
    BG_PID=$!
    printf '%s\n' "$BG_PID" > "$CUR_RT/scheduler.pid"

    local out="" rc=0
    out=$("$SHELLOS" stop 2>&1) || rc=$?
    if (( rc == 0 )); then
        fail_case C5 "stop succeeded on unrelated pid $BG_PID (expected non-zero)"; return
    fi
    if [[ "$out" != *"not running"* ]]; then
        fail_case C5 "unexpected stop message: $out"; return
    fi
    if ! kill -0 "$BG_PID" 2>/dev/null; then
        fail_case C5 "unrelated sleep process $BG_PID was killed"; return
    fi
    if ! "$SHELLOS" start -d >/dev/null 2>&1; then
        fail_case C5 "subsequent start -d failed"; return
    fi
    "$SHELLOS" stop >/dev/null 2>&1 || true
    kill -KILL "$BG_PID" 2>/dev/null || true
    wait "$BG_PID" 2>/dev/null || true
    BG_PID=""
    pass_case C5
}

case_c6() {
    new_rt
    "$SHELLOS" start -d >/dev/null || { fail_case C6 "first start failed"; return; }
    local out="" rc=0
    out=$("$SHELLOS" start -d 2>&1) || rc=$?
    "$SHELLOS" stop >/dev/null 2>&1 || true
    if (( rc == 0 )); then
        fail_case C6 "second start exited 0 (expected non-zero)"; return
    fi
    if [[ "$out" != *"already running"* ]]; then
        fail_case C6 "second start output missing 'already running': $out"; return
    fi
    pass_case C6
}

case_c7() {
    new_rt
    "$SHELLOS" start -d >/dev/null || { fail_case C7 "start failed"; return; }
    "$SHELLOS" stop >/dev/null || { fail_case C7 "first stop failed"; return; }
    local out="" rc=0
    out=$("$SHELLOS" stop 2>&1) || rc=$?
    if (( rc == 0 )); then
        fail_case C7 "second stop exited 0 (expected non-zero)"; return
    fi
    if [[ "$out" != *"not running"* ]]; then
        fail_case C7 "second stop output missing 'not running': $out"; return
    fi
    if printf '%s\n' "$out" | grep -qiE 'line [0-9]+:|unbound variable|command not found|syntax error'; then
        fail_case C7 "unexpected bash error/trace in stop output: $out"; return
    fi
    pass_case C7
}

case_c1
case_c2
case_c3
case_c4
case_c5
case_c6
case_c7

echo "Summary: $PASS_CNT passed, $FAIL_CNT failed ($(( SECONDS - TOTAL_START ))s)"
(( FAIL_CNT == 0 ))
