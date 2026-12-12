#!/usr/bin/env bash

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"
CPU_JOB="$HERE/tests/sample_jobs/cpu_job.sh"
source "$HERE/lib/sync.sh"

if [[ $# -eq 0 ]]; then
    QUANTA=(100 250 500 1000)
else
    QUANTA=("$@")
fi

for q in "${QUANTA[@]}"; do
    if [[ ! "$q" =~ ^[0-9]+$ ]] || (( q <= 0 )); then
        echo "Usage: $0 [QUANTA...]" >&2
        exit 2
    fi
done

export CPU_ITERS_PER_UNIT=1000000
CUR_RT=""

cleanup_rt() {
    if [[ -n "$CUR_RT" && -d "$CUR_RT" ]]; then
        if [[ -f "$CUR_RT/scheduler.pid" ]]; then
            local dpid=""
            dpid=$(<"$CUR_RT/scheduler.pid") 2>/dev/null || dpid=""
            if [[ -n "$dpid" ]] && is_shellos_pid "$dpid" start; then
                SHELLOS_RUNTIME="$CUR_RT" "$SHELLOS" stop >/dev/null 2>&1 || true
            fi
        fi
        if [[ -f "$CUR_RT/job_table.db" ]]; then
            local jpid
            while read -r jpid; do
                [[ "$jpid" =~ ^[0-9]+$ ]] || continue
                if [[ -r "/proc/$jpid/cmdline" ]] && tr '\0' ' ' < "/proc/$jpid/cmdline" 2>/dev/null | grep -q "cpu_job.sh"; then
                    kill -KILL "$jpid" 2>/dev/null || true
                fi
            done < <(awk -F'|' '$9 ~ /^[0-9]+$/ { print $9 }' "$CUR_RT/job_table.db")
        fi
        rm -rf "$CUR_RT"
    fi
    CUR_RT=""
}
trap cleanup_rt EXIT INT TERM

echo "=== ShellOS RR Quantum & Multi-Core Overhead Sweep ==="
echo "nproc: $(nproc)"
echo "bash: $(bash --version | head -n 1)"
echo "window: 6s per run, 3 x cpu_job.sh 200 (CPU_ITERS_PER_UNIT=$CPU_ITERS_PER_UNIT)"
echo
printf '%-6s | %-7s | %-6s | %-13s | %-12s | %-11s | %s\n' \
    "mode" "quantum" "slices" "mean slice ms" "overshoot ms" "overshoot %" "switches/s"
printf '%-6s-+-%-7s-+-%-6s-+-%-13s-+-%-12s-+-%-11s-+-%s\n' \
    "------" "-------" "------" "-------------" "------------" "-----------" "----------"

run_one() {
    local mode="$1" q="$2"
    cleanup_rt
    CUR_RT=$(mktemp -d) || exit 1
    export SHELLOS_RUNTIME="$CUR_RT"

    if [[ "$mode" == "1core" ]]; then
        taskset -c 0 "$SHELLOS" start -s 1 -p rr -q "$q" -d >/dev/null || exit 1
    else
        "$SHELLOS" start -s 2 -p rr -q "$q" -d >/dev/null || exit 1
    fi

    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null
    "$SHELLOS" submit -b 250000 -m 32768 -- "$CPU_JOB" 200 >/dev/null

    sleep 6
    "$SHELLOS" stop >/dev/null 2>&1 || true

    awk -F'|' -v mode="$mode" -v q="$q" '
        ($3 == "START" || $3 == "CONT") {
            ts = $1 + 0
            start_ts[$2] = ts
            if (first_ts == "" || ts < first_ts) first_ts = ts
        }
        ($3 == "STOP") && ($2 in start_ts) {
            ts = $1 + 0
            len = ts - start_ts[$2]
            delete start_ts[$2]
            n++
            sum += len
        }
        ($3 == "END" || $3 ~ /^KILL_/) {
            delete start_ts[$2]
        }
        {
            ts = $1 + 0
            if (last_ts == "" || ts > last_ts) last_ts = ts
        }
        END {
            mean = (n > 0) ? (sum / n) : 0
            over = (n > 0) ? (mean - q) : 0
            over_pct = (n > 0 && q > 0) ? (over * 100.0 / q) : 0
            dur_s = (first_ts != "" && last_ts > first_ts) ? ((last_ts - first_ts) / 1000.0) : 6.0
            sw_s = (dur_s > 0) ? (n / dur_s) : 0
            printf "%-6s | %-7d | %-6d | %-13.1f | %-12.1f | %-11.1f | %.2f\n",
                mode, q, n + 0, mean, over, over_pct, sw_s
        }
    ' "$CUR_RT/events.log"

    cleanup_rt
}

for q in "${QUANTA[@]}"; do
    run_one "1core" "$q"
    run_one "multi" "$q"
done
