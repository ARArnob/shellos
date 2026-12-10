#!/usr/bin/env bash
# End-to-end policy verification across fcfs, sjf, priority, and preemptive rr.
# Uses cpu_job.sh in isolated mktemp -d runtimes and checks START/STOP event order.
# Usage: tests/test_policies.sh

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"
CPU_JOB="$HERE/tests/sample_jobs/cpu_job.sh"

source "$HERE/lib/config.sh"
source "$HERE/lib/sync.sh"

PASS_CNT=0
FAIL_CNT=0
CUR_RT=""

cleanup() {
    if [[ -n "$CUR_RT" && -d "$CUR_RT" ]]; then
        if [[ -f "$CUR_RT/scheduler.pid" ]]; then
            local dpid=""
            dpid=$(<"$CUR_RT/scheduler.pid") 2>/dev/null || dpid=""
            if [[ -n "$dpid" ]] && is_shellos_pid "$dpid" start; then
                SHELLOS_RUNTIME="$CUR_RT" "$SHELLOS" stop >/dev/null 2>&1 || true
            fi
        fi
        rm -rf "$CUR_RT"
    fi
}
trap cleanup EXIT INT TERM

new_rt() {
    cleanup
    CUR_RT="$(mktemp -d)"
    export SHELLOS_RUNTIME="$CUR_RT"
}

pass() {
    echo "PASS: $*"
    PASS_CNT=$((PASS_CNT + 1))
}

fail() {
    echo "FAIL: $*" >&2
    FAIL_CNT=$((FAIL_CNT + 1))
}

wait_done() {
    local tries=0 active=1
    while (( tries < 200 )); do
        active=$(awk -F'|' '$8 != "TERMINATED" { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
        (( active == 0 )) && return 0
        sleep 0.05
        tries=$((tries + 1))
    done
    return 1
}

if [[ -z "${CPU_ITERS_PER_UNIT:-}" ]]; then
    eval "$("$HERE/tests/sample_jobs/calibrate.sh" 250)"
fi

echo "== 1. FCFS (staggered arrival offsets) =="
new_rt
"$SHELLOS" start -s 1 -p fcfs -d >/dev/null
"$SHELLOS" submit -a 450 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" submit -a 0   -- "$CPU_JOB" 1 >/dev/null
if wait_done; then
    "$SHELLOS" stop >/dev/null
    ord=$(awk -F'|' '$3 == "START" { printf "%s,", $2 }' "$CUR_RT/events.log")
    bad=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
    if [[ "$ord" == "2,1," && "$bad" -eq 0 ]]; then
        pass "fcfs START order ($ord)"
    else
        fail "fcfs expected START order 2,1, (got '$ord', bad=$bad)"
    fi
else
    fail "fcfs timed out"
fi

echo "== 2. SJF (shortest burst first) =="
new_rt
"$SHELLOS" submit -b 3000 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" submit -b 400  -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" submit -b 1200 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" start -s 1 -p sjf -d >/dev/null
if wait_done; then
    "$SHELLOS" stop >/dev/null
    ord=$(awk -F'|' '$3 == "START" { printf "%s,", $2 }' "$CUR_RT/events.log")
    bad=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
    if [[ "$ord" == "2,3,1," && "$bad" -eq 0 ]]; then
        pass "sjf START order ($ord)"
    else
        fail "sjf expected START order 2,3,1, (got '$ord', bad=$bad)"
    fi
else
    fail "sjf timed out"
fi

echo "== 3. Priority (lowest prio number first) =="
new_rt
"$SHELLOS" submit -p 8 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" submit -p 1 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" submit -p 4 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" start -s 1 -p priority -d >/dev/null
if wait_done; then
    "$SHELLOS" stop >/dev/null
    ord=$(awk -F'|' '$3 == "START" { printf "%s,", $2 }' "$CUR_RT/events.log")
    bad=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
    if [[ "$ord" == "2,3,1," && "$bad" -eq 0 ]]; then
        pass "priority START order ($ord)"
    else
        fail "priority expected START order 2,3,1, (got '$ord', bad=$bad)"
    fi
else
    fail "priority timed out"
fi

echo "== 4. Preemptive Round Robin (SIGSTOP/SIGCONT interleaving) =="
new_rt
"$SHELLOS" submit -- "$CPU_JOB" 3 >/dev/null
"$SHELLOS" submit -- "$CPU_JOB" 3 >/dev/null
"$SHELLOS" start -s 1 -p rr -q 150 -d >/dev/null
if wait_done; then
    "$SHELLOS" stop >/dev/null
    start_ord=$(awk -F'|' '$3 == "START" { printf "%s,", $2 }' "$CUR_RT/events.log")
    stops=$(awk -F'|' '$3 == "STOP" { c++ } END { print c+0 }' "$CUR_RT/events.log")
    conts=$(awk -F'|' '$3 == "CONT" { c++ } END { print c+0 }' "$CUR_RT/events.log")
    stop_seq=$(awk -F'|' '$3 == "STOP" { printf "%s,", $2 }' "$CUR_RT/events.log")
    bad=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
    if [[ "$start_ord" == "1,2," && "$stops" -ge 2 && "$conts" -ge 2 && "$stop_seq" == 1,2,* && "$bad" -eq 0 ]]; then
        pass "rr preempted/resumed cleanly (START=$start_ord STOP_seq=$stop_seq stops=$stops conts=$conts)"
    else
        fail "rr check failed (START=$start_ord STOP_seq=$stop_seq stops=$stops conts=$conts bad=$bad)"
    fi
else
    fail "rr timed out"
fi

cleanup
echo
echo "Summary: $PASS_CNT passed, $FAIL_CNT failed"
(( FAIL_CNT == 0 ))
