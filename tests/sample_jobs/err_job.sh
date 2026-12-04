#!/usr/bin/env bash
# Writes to both streams, then fails, to show STDOUT/STDERR separation.
echo "err_job normal output line"
echo "ERROR: simulated failure" >&2
echo "WARNING: something odd" >&2
exit 3
