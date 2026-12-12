#!/usr/bin/env bash
units="${1:-1}"
per_unit="${CPU_ITERS_PER_UNIT:-1000000}"
total=$(( units * per_unit ))
i=0
while (( i < total )); do
    (( i++ ))
done
echo "cpu_job done units=$units"
