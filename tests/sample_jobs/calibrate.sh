#!/usr/bin/env bash

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_MS="${1:-500}"

time_ms() {
    local s e
    s=$(date +%s%N)
    CPU_ITERS_PER_UNIT="$1" "$HERE/cpu_job.sh" 1 > /dev/null
    e=$(date +%s%N)
    echo $(( (e - s) / 1000000 ))
}

guess=1000000
for round in 1 2 3; do
    ms=$(time_ms "$guess")
    (( ms < 1 )) && ms=1
    guess=$(( guess * TARGET_MS / ms ))
done
final=$(time_ms "$guess")
echo "# one unit now takes about ${final} ms (target ${TARGET_MS} ms)" >&2
echo "export CPU_ITERS_PER_UNIT=$guess"
