#!/usr/bin/env bash
# jobtable.sh - job table (job_table.db) and append-only event log (events.log).
#
# job_table.db, 13 pipe-delimited fields:
#   id|owner|cmd|prio|burst_ms|mem_kb|arrival_ms|state|pid|part_id|t_submit|exit_code|kill_reason

declare -A JT_COL=(
    [id]=1 [owner]=2 [cmd]=3 [prio]=4 [burst_ms]=5 [mem_kb]=6 [arrival_ms]=7
    [state]=8 [pid]=9 [part_id]=10 [t_submit]=11 [exit_code]=12 [kill_reason]=13
)
JT_NFIELDS=13

# jt_init: create runtime directory and empty files.
# Counter initialization happens atomically inside _jt_add_locked.
jt_init() {
    mkdir -p "$RUNTIME" "$LOG_DIR"
    touch "$JOB_TABLE" "$EVENTS_LOG" "$LOCK_FILE"
    if [[ ! -f "$POLICY_FILE" ]]; then
        local tmp
        tmp=$(mktemp "$RUNTIME/.policy_init.XXXXXX") || return 1
        printf '%s\n' "$DEFAULT_POLICY" > "$tmp"
        ln "$tmp" "$POLICY_FILE" 2>/dev/null || true
        rm -f "$tmp"
    fi
}

# ev_log <id> <event> [detail] [ts_ms]: append "timestamp_ms|id|event|detail".
# One short append is atomic, so no lock is needed.
ev_log() {
    local ts="${4:-$(now_ms)}"
    printf '%s|%s|%s|%s\n' "$ts" "$1" "$2" "${3:-}" >> "$EVENTS_LOG"
}

# runs under the lock
_jt_add_locked() {
    local owner="$1" cmd="$2" prio="$3" burst="$4" mem="$5" arr="$6" id=0 ts
    if [[ -s "$COUNTER_FILE" ]]; then
        id=$(<"$COUNTER_FILE")
    fi
    id=$((id + 1))
    printf '%s\n' "$id" > "$COUNTER_FILE"
    ts=$(now_ms)
    printf '%s|%s|%s|%s|%s|%s|%s|NEW|-|-|%s|-|-\n' \
        "$id" "$owner" "$cmd" "$prio" "$burst" "$mem" "$arr" "$ts" >> "$JOB_TABLE"
    ev_log "$id" SUBMIT "arrival_ms=$arr" "$ts"
    echo "$id"
}

# jt_add <owner> <cmd> <prio> <burst_ms> <mem_kb> <arrival_ms>  -> echoes job_id
# The SUBMIT event carries arrival_ms so the reporter can work from the log alone:
#   absolute arrival = SUBMIT timestamp + arrival_ms
jt_add() {
    with_lock _jt_add_locked "$@"
}

# jt_row <id>: raw row
jt_row() {
    JT_ID="$1" awk -F'|' '$1 == ENVIRON["JT_ID"] { print; exit }' "$JOB_TABLE"
}

# jt_get <id> <field>
jt_get() {
    local col="${JT_COL[$2]}"
    [[ -n "$col" ]] || { echo "jt_get: unknown field '$2'" >&2; return 1; }
    JT_ID="$1" JT_COL_IDX="$col" awk -F'|' '
        BEGIN { id = ENVIRON["JT_ID"]; c = ENVIRON["JT_COL_IDX"] + 0 }
        $1 == id { print $c; exit }
    ' "$JOB_TABLE"
}

# jt_ids [STATE]: ids, one per line, optionally only jobs in STATE
jt_ids() {
    if [[ -n "$1" ]]; then
        JT_STATE="$1" awk -F'|' '$8 == ENVIRON["JT_STATE"] { print $1 }' "$JOB_TABLE"
    else
        awk -F'|' '{ print $1 }' "$JOB_TABLE"
    fi
}

# runs under the lock: _jt_set_fields_locked <id> <col_idx> <val> [<col_idx> <val> ...]
_jt_set_fields_locked() {
    local id="$1"; shift
    local tmp n=0
    local -a env_args=("JT_ID=$id")
    while (( $# >= 2 )); do
        n=$((n + 1))
        env_args+=("JT_C${n}=$1" "JT_V${n}=$2")
        shift 2
    done
    env_args+=("JT_NPAIRS=$n")
    tmp=$(mktemp "$RUNTIME/.jt.XXXXXX") || return 1
    if env "${env_args[@]}" awk -F'|' -v OFS='|' '
        BEGIN {
            id = ENVIRON["JT_ID"]
            n = ENVIRON["JT_NPAIRS"] + 0
            for (i = 1; i <= n; i++) {
                cols[i] = ENVIRON["JT_C" i] + 0
                vals[i] = ENVIRON["JT_V" i]
            }
        }
        $1 == id {
            for (i = 1; i <= n; i++) $cols[i] = vals[i]
        }
        { print }
    ' "$JOB_TABLE" > "$tmp" && mv "$tmp" "$JOB_TABLE"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# runs under the lock
_jt_set_locked() {
    _jt_set_fields_locked "$@"
}

# jt_set_fields <id> <field> <val> [<field> <val> ...]: atomic multi-field update
jt_set_fields() {
    local id="$1"; shift
    (( $# >= 2 && $# % 2 == 0 )) || { echo "jt_set_fields: need field value pairs" >&2; return 1; }
    local -a args=("$id")
    local field val col
    while (( $# >= 2 )); do
        field="$1"; val="$2"; shift 2
        col="${JT_COL[$field]}"
        [[ -n "$col" ]] || { echo "jt_set_fields: unknown field '$field'" >&2; return 1; }
        [[ "$val" != *"|"* && "$val" != *$'\n'* ]] || { echo "jt_set_fields: invalid value" >&2; return 1; }
        args+=("$col" "$val")
    done
    with_lock _jt_set_fields_locked "${args[@]}"
}

# jt_set <id> <field> <val>: atomic single-field update
jt_set() {
    jt_set_fields "$1" "$2" "$3"
}

_jt_recover_interrupted_locked() {
    local id="$1" row state
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 0
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ _ <<< "$row"
    if [[ "$state" == "RUNNING" || "$state" == "STOPPED" ]]; then
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" - \
            "${JT_COL[kill_reason]}" USER || return 1
        ev_log "$id" KILL_USER "crash_recovery state_was=$state"
    fi
}

# jt_recover_interrupted <id>: mark a crashed RUNNING/STOPPED job TERMINATED.
jt_recover_interrupted() {
    with_lock _jt_recover_interrupted_locked "$1"
}

_jt_reset_to_new_locked() {
    local id="$1" row state kill_reason
    row=$(jt_row "$id")
    [[ -n "$row" ]] || return 0
    IFS='|' read -r _ _ _ _ _ _ _ state _ _ _ _ kill_reason <<< "$row"
    [[ "$state" == "READY" ]] || return 0
    if [[ "$kill_reason" == "USER" ]]; then
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" TERMINATED \
            "${JT_COL[exit_code]}" - \
            "${JT_COL[part_id]}" - \
            "${JT_COL[kill_reason]}" USER || return 1
        ev_log "$id" KILL_USER "crash_recovery state_was=READY"
    else
        _jt_set_fields_locked "$id" \
            "${JT_COL[state]}" NEW \
            "${JT_COL[part_id]}" - \
            "${JT_COL[pid]}" - || return 1
    fi
}

# jt_reset_to_new <id>: reset an unstarted READY job back to NEW on recovery.
jt_reset_to_new() {
    with_lock _jt_reset_to_new_locked "$1"
}
