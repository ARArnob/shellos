#!/usr/bin/env bash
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
