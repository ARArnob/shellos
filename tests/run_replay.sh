#!/usr/bin/env bash

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHELLOS="$HERE/bin/shellos"

out=$("$SHELLOS" replay --compare "$@")
rc=$?
echo "$out"

if [[ $rc -ne 0 ]]; then
    echo "FAIL: shellos replay --compare exited with status $rc" >&2
    exit "$rc"
fi

for pol in fcfs sjf priority rr; do
    row=$(awk -v p="$pol" '$1 == p { print; exit }' <<< "$out")
    if [[ -z "$row" ]]; then
        echo "FAIL: missing comparison row for policy '$pol'" >&2
        exit 1
    fi
    if ! awk '
        $2 ~ /^[0-9]+(\.[0-9]+)?$/ &&
        $3 ~ /^[0-9]+(\.[0-9]+)?$/ &&
        $4 ~ /^[0-9]+(\.[0-9]+)?$/ &&
        $5 == "PASS" { ok = 1 }
        END { exit(ok ? 0 : 1) }
    ' <<< "$row"; then
        echo "FAIL: malformed or non-PASS row for '$pol': $row" >&2
        exit 1
    fi
done

echo "PASS: replay --compare produced passing metrics for fcfs, sjf, priority, and rr."
