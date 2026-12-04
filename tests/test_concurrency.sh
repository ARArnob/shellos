#!/usr/bin/env bash
# Concurrency test: USERS workers each submit PER_USER jobs at the same moment.
# Runs once with the lock disabled and once enabled, then checks the job table.
# Usage: tests/test_concurrency.sh [USERS] [PER_USER]

USERS="${1:-4}"
PER_USER="${2:-50}"
EXPECTED=$(( USERS * PER_USER ))
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"

run_round() {
    local label="$1" nolock="$2"
    export SHELLOS_RUNTIME
    SHELLOS_RUNTIME="$(mktemp -d)"
    export SHELLOS_NO_LOCK="$nolock"

    local u
    for ((u = 1; u <= USERS; u++)); do
        (
            for ((j = 1; j <= PER_USER; j++)); do
                "$SHELLOS" submit -u "user$u" -- echo "u${u}j${j}" > /dev/null
            done
        ) &
    done
    wait

    local db="$SHELLOS_RUNTIME/job_table.db"
    local rows distinct bad
    rows=$(wc -l < "$db")
    distinct=$(cut -d'|' -f1 "$db" | sort -u | wc -l)
    # a well-formed row has exactly 13 fields and a numeric id
    bad=$(awk -F'|' 'NF != 13 || $1 !~ /^[0-9]+$/' "$db" | wc -l)

    printf '%-14s rows=%-4s distinct_ids=%-4s malformed=%-3s expected=%s\n' \
        "$label" "$rows" "$distinct" "$bad" "$EXPECTED"

    local ok=0
    [[ "$rows" -eq "$EXPECTED" && "$distinct" -eq "$EXPECTED" && "$bad" -eq 0 ]] && ok=1
    rm -rf "$SHELLOS_RUNTIME"
    return $(( 1 - ok ))
}

echo "== $USERS users x $PER_USER jobs =="
run_round "lock OFF" 1; off=$?
run_round "lock ON"  0; on=$?
echo
if [[ $on -eq 0 ]]; then
    echo "PASS: lock ON gave exactly $EXPECTED clean, distinct entries."
else
    echo "FAIL: lock ON did not produce $EXPECTED clean entries."
fi
if [[ $off -ne 0 ]]; then
    echo "As expected, lock OFF lost or corrupted entries."
else
    echo "Note: lock OFF got lucky this time. Run again, or use more users."
fi
exit $on
