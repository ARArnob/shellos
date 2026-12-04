#!/usr/bin/env bash
# Memory test. Usage: mem_job.sh MB
# Grows a string to about MB megabytes.
#
# Bash aborts fatally ("xrealloc: cannot allocate") when ulimit -v is hit, and
# cannot catch it. So the allocation runs in a subshell, and this small parent
# prints a recognisable marker (SHELLOS_OOM) to STDERR when the subshell dies. The scheduler
# greps the .err file (or checks exit code 42) to log KILL_MEM reliably.
mb="${1:-10}"
target=$(( mb * 1024 * 1024 ))

(
    s="xxxxxxxxxxxxxxxx"
    while (( ${#s} < target )); do
        s="$s$s"
    done
    echo "mem_job done mb=$mb len=${#s}"
) 2>/dev/null
rc=$?

if (( rc != 0 )); then
    echo "SHELLOS_OOM: could not allocate ${mb}MB" >&2
    exit 42
fi
