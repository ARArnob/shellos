#!/usr/bin/env bash
# CPU-bound job. Does a FIXED amount of work (not a sleep), so stopping it
# with SIGSTOP really pauses progress. Usage: cpu_job.sh UNITS
# One unit is roughly 0.5 s of work on a typical machine; calibrate with calibrate.sh.
units="${1:-1}"
per_unit="${CPU_ITERS_PER_UNIT:-1000000}"
total=$(( units * per_unit ))
i=0
while (( i < total )); do
    (( i++ ))
done
echo "cpu_job done units=$units"
