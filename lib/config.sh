#!/usr/bin/env bash
# config.sh - global paths and defaults. Sourced by everything else.

SHELLOS_HOME="${SHELLOS_HOME:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
RUNTIME="${SHELLOS_RUNTIME:-$SHELLOS_HOME/runtime}"

JOB_TABLE="$RUNTIME/job_table.db"
EVENTS_LOG="$RUNTIME/events.log"
LOCK_FILE="$RUNTIME/.lock"
SLOT_FIFO="$RUNTIME/slots.fifo"
LOG_DIR="$RUNTIME/logs"
POLICY_FILE="$RUNTIME/policy"
PID_FILE="$RUNTIME/scheduler.pid"
COUNTER_FILE="$RUNTIME/.next_id"

QUANTUM_MS="${QUANTUM_MS:-500}"
SLOTS="${SLOTS:-2}"
POLL_MS="${POLL_MS:-50}"
DEFAULT_POLICY="fcfs"

# Milliseconds since epoch. Uses EPOCHREALTIME (bash 5+), falls back to date
# so the project still works on bash 4.
now_ms() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local t=${EPOCHREALTIME/[.,]/}
        echo $(( t / 1000 ))
    else
        date +%s%3N
    fi
}
