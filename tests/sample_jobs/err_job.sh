#!/usr/bin/env bash
echo "err_job normal output line"
echo "ERROR: simulated failure" >&2
echo "WARNING: something odd" >&2
exit 3
