#!/usr/bin/env bash
(cd "$(dirname "${BASH_SOURCE[0]}")/.." && chmod +x bin/shellos lib/*.sh tests/*.sh tests/sample_jobs/*.sh)

set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
QUICK=0
for arg in "$@"; do
    case "$arg" in
        --quick) QUICK=1 ;;
        *) echo "Usage: $0 [--quick]" >&2; exit 2 ;;
    esac
done

PASS_CNT=0
FAIL_CNT=0
TOTAL_START=$SECONDS
OUT_TMP=$(mktemp)
trap 'rm -f "$OUT_TMP"' EXIT

run_step() {
    local name="$1"; shift
    local t0=$SECONDS rc=0
    "$@" >"$OUT_TMP" 2>&1 || rc=$?
    local dt=$(( SECONDS - t0 ))
    if (( rc == 0 )); then
        printf 'PASS %-24s %ds\n' "$name" "$dt"
        PASS_CNT=$((PASS_CNT + 1))
    else
        cat "$OUT_TMP"
        printf 'FAIL %-24s %ds (rc=%d)\n' "$name" "$dt" "$rc"
        FAIL_CNT=$((FAIL_CNT + 1))
    fi
}

check_syntax() {
    bash -n "$HERE/bin/shellos" "$HERE"/lib/*.sh "$HERE"/tests/*.sh "$HERE"/tests/sample_jobs/*.sh
}

run_step "bash -n" check_syntax
run_step "test_memmgr.sh" bash "$HERE/tests/test_memmgr.sh"
run_step "test_concurrency.sh" bash "$HERE/tests/test_concurrency.sh" 4 50
run_step "test_policies.sh" bash "$HERE/tests/test_policies.sh"
if (( ! QUICK )); then
    run_step "run_replay.sh" bash "$HERE/tests/run_replay.sh"
    if [[ -f "$HERE/tests/test_recovery.sh" ]]; then
        run_step "test_recovery.sh" bash "$HERE/tests/test_recovery.sh"
    fi
fi

echo "Summary: $PASS_CNT passed, $FAIL_CNT failed ($(( SECONDS - TOTAL_START ))s)"
(( FAIL_CNT == 0 ))
