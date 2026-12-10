#!/usr/bin/env bash
# Memory manager unit & integration tests: MFT/MVT, first/best/worst fit,
# coalescing, fragmentation math, and out-of-space WAIT_MEM admission/release.
# Usage: tests/test_memmgr.sh

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"
CPU_JOB="$HERE/tests/sample_jobs/cpu_job.sh"

source "$HERE/lib/config.sh"
source "$HERE/lib/sync.sh"
source "$HERE/lib/memmgr.sh"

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
    RUNTIME="$CUR_RT"
}

pass() {
    echo "PASS: $*"
    PASS_CNT=$((PASS_CNT + 1))
}

fail() {
    echo "FAIL: $*" >&2
    FAIL_CNT=$((FAIL_CNT + 1))
}

assert_eq() {
    local got="$1" exp="$2" label="$3"
    if [[ "$got" == "$exp" ]]; then
        pass "$label ($got)"
    else
        fail "$label (expected '$exp', got '$got')"
    fi
}

echo "== 1. MFT first / best / worst fit & internal fragmentation =="
for fit in first best worst; do
    new_rt
    mm_init MFT "$fit" "65536,32768,131072"
    res=$(mm_alloc 1 16384 || true)
    status_out=$(mm_status)
    case "$fit" in
        first)
            assert_eq "$res" "p0|65536" "MFT first fit selects p0"
            if grep -q "p0 .* USED .* J1 .* 16384 .* 49152" <<< "$status_out" \
                && grep -q "internal=49152 KB | external=0 KB" <<< "$status_out"; then
                pass "MFT first internal fragmentation (49152 KB)"
            else
                fail "MFT first internal fragmentation mismatch"
            fi
            ;;
        best)
            assert_eq "$res" "p1|32768" "MFT best fit selects p1"
            if grep -q "p1 .* USED .* J1 .* 16384 .* 16384" <<< "$status_out" \
                && grep -q "internal=16384 KB | external=0 KB" <<< "$status_out"; then
                pass "MFT best internal fragmentation (16384 KB)"
            else
                fail "MFT best internal fragmentation mismatch"
            fi
            ;;
        worst)
            assert_eq "$res" "p2|131072" "MFT worst fit selects p2"
            if grep -q "p2 .* USED .* J1 .* 16384 .* 114688" <<< "$status_out" \
                && grep -q "internal=114688 KB | external=0 KB" <<< "$status_out"; then
                pass "MFT worst internal fragmentation (114688 KB)"
            else
                fail "MFT worst internal fragmentation mismatch"
            fi
            ;;
    esac

    mm_alloc 2 16384 >/dev/null
    mm_alloc 3 32768 >/dev/null
    if mm_alloc 4 16384 >/dev/null 2>&1; then
        fail "MFT $fit should reject allocation when full"
    else
        pass "MFT $fit rejects allocation when all partitions occupied"
    fi

    mm_free 2
    if mm_alloc 4 16384 >/dev/null 2>&1; then
        pass "MFT $fit allocates into freed partition"
    else
        fail "MFT $fit failed to reuse freed partition"
    fi

    if mm_alloc 5 262144 >/dev/null 2>&1; then
        fail "MFT $fit should reject oversized request"
    else
        pass "MFT $fit rejects oversized request"
    fi
done

echo "== 2. MVT coalescing (right merge & 3-way merge) & external fragmentation =="
new_rt
mm_init MVT first "131072"
assert_eq "$(mm_alloc 1 32768)" "b0|32768" "MVT alloc J1"
assert_eq "$(mm_alloc 2 32768)" "b1|32768" "MVT alloc J2"
assert_eq "$(mm_alloc 3 32768)" "b2|32768" "MVT alloc J3"

mm_free 1
mm_free 3
st_mid=$(mm_status)
if grep -q "internal=0 KB | external=32768 KB (free_blocks=2, largest_free=65536 KB)" <<< "$st_mid"; then
    pass "MVT right-neighbor merge & external fragmentation (32768 KB)"
else
    fail "MVT right-neighbor merge / fragmentation mismatch: $st_mid"
fi

if mm_alloc 4 98304 >/dev/null 2>&1; then
    fail "MVT should reject 98304 KB across fragmented holes (largest 65536 KB)"
else
    pass "MVT rejects request larger than largest contiguous hole"
fi

mm_free 2
st_full=$(mm_status)
if grep -q "internal=0 KB | external=0 KB (free_blocks=1, largest_free=131072 KB)" <<< "$st_full"; then
    pass "MVT 3-way middle-block coalescing restores single 131072 KB free block"
else
    fail "MVT 3-way coalescing mismatch: $st_full"
fi

echo "== 3. MVT first / best / worst hole selection =="
for fit in first best worst; do
    new_rt
    mm_init MVT "$fit" "131072"
    mm_alloc 1 32768 >/dev/null
    mm_alloc 2 32768 >/dev/null
    mm_alloc 3 32768 >/dev/null
    mm_free 1  # [0..32768) = 32768 KB
    mm_free 3  # [65536..131072) = 65536 KB
    mm_alloc 4 32768 >/dev/null
    base4=$(awk -F'|' '$4 == 4 { print $2 }' "$CUR_RT/mem_blocks.db")
    case "$fit" in
        first) assert_eq "$base4" "0"     "MVT first fit selects first hole (base 0)" ;;
        best)  assert_eq "$base4" "0"     "MVT best fit selects tighter 32768 KB hole (base 0)" ;;
        worst) assert_eq "$base4" "65536" "MVT worst fit selects larger 65536 KB hole (base 65536)" ;;
    esac
done

echo "== 4. End-to-end WAIT_MEM queueing and release via scheduler =="
new_rt
if [[ -z "${CPU_ITERS_PER_UNIT:-}" ]]; then
    eval "$("$HERE/tests/sample_jobs/calibrate.sh" 200)"
fi
"$SHELLOS" submit -m 32768 -- "$CPU_JOB" 2 >/dev/null
"$SHELLOS" submit -m 32768 -- "$CPU_JOB" 2 >/dev/null
"$SHELLOS" submit -m 32768 -- "$CPU_JOB" 1 >/dev/null
"$SHELLOS" start --preset demo -s 2 -p fcfs -d >/dev/null

tries=0
while (( tries < 120 )); do
    active=$(awk -F'|' '$8 != "TERMINATED" { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
    (( active == 0 )) && break
    sleep 0.05
    tries=$((tries + 1))
done
"$SHELLOS" stop >/dev/null

if grep -q '|3|WAIT_MEM|' "$CUR_RT/events.log"; then
    pass "WAIT_MEM logged when memory partitions exhausted"
else
    fail "expected WAIT_MEM for job 3 in events.log"
fi
bad_done=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$CUR_RT/job_table.db")
assert_eq "$bad_done" "0" "all 3 jobs completed after partition release"

cleanup
echo
echo "Summary: $PASS_CNT passed, $FAIL_CNT failed"
(( FAIL_CNT == 0 ))
