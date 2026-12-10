#!/usr/bin/env bash
# reporter.sh - ShellOS Gantt chart, live dashboard, and metrics reporting.
#
# Divided into two clearly marked sections per CONTRACT.md:
#   Section 1 (Arnob): rep_gantt, rep_dashboard
#   Section 2 (Raju):  rep_metrics

# ==============================================================================
# SECTION 1: DISPLAY VIEWS — Arnob (rep_gantt, rep_dashboard)
# ==============================================================================

_rep_read_daemon_conf() {
    _REP_SLOTS="${SLOTS:-2}"
    _REP_QUANTUM_MS="${QUANTUM_MS:-500}"
    local conf="$RUNTIME/daemon.conf" k v
    [[ -r "$conf" ]] || return 0
    while IFS='=' read -r k v; do
        case "$k" in
            SLOTS)
                [[ "$v" =~ ^[0-9]+$ && "$v" -gt 0 ]] && _REP_SLOTS="$v"
                ;;
            QUANTUM_MS)
                [[ "$v" =~ ^[0-9]+$ && "$v" -gt 0 ]] && _REP_QUANTUM_MS="$v"
                ;;
        esac
    done < "$conf"
}

_rep_tput_available() {
    [[ -t 1 && "${TERM:-dumb}" != "dumb" && "${TERM:-}" != "unknown" ]] \
        && command -v tput >/dev/null 2>&1
}

_rep_tput() {
    _rep_tput_available || return 0
    tput "$@" 2>/dev/null || true
}

# rep_gantt [--width N]: ASCII execution timeline across CPU slots and jobs.
rep_gantt() {
    local width=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -w|--width)
                [[ "$2" =~ ^[0-9]+$ && "$2" -ge 20 ]] || {
                    echo "gantt: --width must be an integer >= 20" >&2
                    return 1
                }
                width="$2"; shift 2 ;;
            *)
                echo "gantt: unknown option '$1'" >&2
                return 1 ;;
        esac
    done

    if [[ ! -s "$EVENTS_LOG" ]]; then
        echo "No events recorded in $EVENTS_LOG."
        return 0
    fi

    if [[ -z "$width" ]]; then
        local cols=80
        if command -v tput >/dev/null 2>&1; then
            cols=$(tput cols 2>/dev/null) || cols=80
        fi
        [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
        width=$(( cols - 22 ))
        (( width < 40 )) && width=40
        (( width > 72 )) && width=72
    fi

    _rep_read_daemon_conf
    local now
    now=$(now_ms)

    NOW_MS="$now" CHART_W="$width" CFG_SLOTS="$_REP_SLOTS" awk -F'|' '
    function clamp(v, lo, hi) {
        if (v < lo) return lo
        if (v > hi) return hi
        return v
    }
    function end_symbol(reason) {
        if (reason == "STOP") return "*"
        if (reason == "END") return "|"
        if (reason == "KILL_USER" || reason == "KILL_MEM" || reason == "KILL_STOP") return "!"
        if (reason == "OPEN") return ">"
        return "|"
    }
    function paint_slice(grid, last_col, c1, c2, jid, reason,    ech, lbl, len, pos, ch, i, k) {
        ech = end_symbol(reason)
        lbl = "J" jid
        if (c1 <= last_col && last_col + 1 < W) {
            c1 = last_col + 1
            if (c2 < c1) c2 = c1
        }
        len = c2 - c1 + 1
        if (len <= 1) {
            grid[c1] = ech
            return c1
        }
        if (len == 2) {
            grid[c1] = (length(jid) == 1 ? jid : "J")
            grid[c2] = ech
            return c2
        }
        for (i = 0; i < len - 1; i++) {
            pos = c1 + i
            if (i < length(lbl)) {
                ch = substr(lbl, i + 1, 1)
            } else {
                ch = "#"
            }
            grid[pos] = ch
        }
        grid[c2] = ech
        return c2
    }
    function join_grid(grid,    s, i) {
        s = ""
        for (i = 0; i < W; i++) {
            s = s ((i in grid) ? grid[i] : " ")
        }
        return s
    }
    BEGIN {
        now_ms = ENVIRON["NOW_MS"] + 0
        W = ENVIRON["CHART_W"] + 0
        cfg_slots = ENVIRON["CFG_SLOTS"] + 0
        if (cfg_slots < 1) cfg_slots = 1
        n_slices = 0
        n_gaps = 0
        n_jobs = 0
        t_min = ""
        t_max = ""
    }
    NF >= 3 {
        ts = $1 + 0
        jid = $2
        ev = $3
        det = (NF >= 4 ? $4 : "")

        if (!(jid in job_seen)) {
            job_seen[jid] = 1
            job_list[++n_jobs] = jid
        }

        if (ev == "START") {
            if (t_min == "" || ts < t_min) t_min = ts
            open_start[jid] = ts
            is_open[jid] = 1
            stopped_start[jid] = ""
        } else if (ev == "STOP") {
            if (is_open[jid]) {
                n_slices++
                s_jid[n_slices] = jid
                s_t1[n_slices] = open_start[jid]
                s_t2[n_slices] = ts
                s_end[n_slices] = "STOP"
                is_open[jid] = 0
            }
            stopped_start[jid] = ts
        } else if (ev == "CONT") {
            if (stopped_start[jid] != "") {
                n_gaps++
                g_jid[n_gaps] = jid
                g_t1[n_gaps] = stopped_start[jid]
                g_t2[n_gaps] = ts
                g_end[n_gaps] = "CONT"
                stopped_start[jid] = ""
            }
            open_start[jid] = ts
            is_open[jid] = 1
        } else if (ev == "END" || ev == "KILL_USER" || ev == "KILL_MEM" || ev == "KILL_STOP") {
            final_ev[jid] = ev
            final_det[jid] = det
            if (is_open[jid]) {
                n_slices++
                s_jid[n_slices] = jid
                s_t1[n_slices] = open_start[jid]
                s_t2[n_slices] = ts
                s_end[n_slices] = ev
                is_open[jid] = 0
            }
            if (stopped_start[jid] != "") {
                n_gaps++
                g_jid[n_gaps] = jid
                g_t1[n_gaps] = stopped_start[jid]
                g_t2[n_gaps] = ts
                g_end[n_gaps] = ev
                stopped_start[jid] = ""
            }
        }
    }
    END {
        for (j = 1; j <= n_jobs; j++) {
            jid = job_list[j]
            if (is_open[jid]) {
                end_t = (now_ms > open_start[jid] ? now_ms : open_start[jid])
                n_slices++
                s_jid[n_slices] = jid
                s_t1[n_slices] = open_start[jid]
                s_t2[n_slices] = end_t
                s_end[n_slices] = "OPEN"
                if (final_ev[jid] == "") final_ev[jid] = "RUNNING"
            } else if (stopped_start[jid] != "") {
                end_t = (now_ms > stopped_start[jid] ? now_ms : stopped_start[jid])
                n_gaps++
                g_jid[n_gaps] = jid
                g_t1[n_gaps] = stopped_start[jid]
                g_t2[n_gaps] = end_t
                g_end[n_gaps] = "OPEN"
                if (final_ev[jid] == "") final_ev[jid] = "STOPPED"
            }
        }

        if (n_slices == 0) {
            print "No CPU execution slices recorded in events.log."
            for (j = 1; j <= n_jobs; j++) {
                jid = job_list[j]
                if (final_ev[jid] != "") {
                    printf "  J%-4s 0ms (%s%s)\n", jid, final_ev[jid], (final_det[jid] != "" ? " " final_det[jid] : "")
                }
            }
            exit 0
        }

        for (i = 1; i <= n_slices; i++) {
            if (t_max == "" || s_t2[i] > t_max) t_max = s_t2[i]
            j_run_ms[s_jid[i]] += (s_t2[i] - s_t1[i])
            j_slices[s_jid[i]]++
        }
        for (i = 1; i <= n_gaps; i++) {
            if (g_t2[i] > t_max) t_max = g_t2[i]
        }
        if (t_max <= t_min) t_max = t_min + 1
        span = t_max - t_min

        # Sort slice indices by start time, end time, numeric job id
        for (i = 1; i <= n_slices; i++) ord[i] = i
        for (i = 2; i <= n_slices; i++) {
            cur = ord[i]
            k = i - 1
            while (k >= 1) {
                p = ord[k]
                if (s_t1[p] > s_t1[cur] || \
                    (s_t1[p] == s_t1[cur] && s_t2[p] > s_t2[cur]) || \
                    (s_t1[p] == s_t1[cur] && s_t2[p] == s_t2[cur] && (s_jid[p] + 0) > (s_jid[cur] + 0))) {
                    ord[k + 1] = ord[k]
                    k--
                } else {
                    break
                }
            }
            ord[k + 1] = cur
        }

        # Sort job_list numerically
        for (i = 2; i <= n_jobs; i++) {
            cur = job_list[i]
            k = i - 1
            while (k >= 1 && (job_list[k] + 0) > (cur + 0)) {
                job_list[k + 1] = job_list[k]
                k--
            }
            job_list[k + 1] = cur
        }

        # Greedy CPU slot assignment
        max_lane = cfg_slots
        for (l = 1; l <= max_lane; l++) lane_free[l] = -1
        for (i = 1; i <= n_slices; i++) {
            idx = ord[i]
            assigned = 0
            for (l = 1; l <= max_lane; l++) {
                if (lane_free[l] <= s_t1[idx]) {
                    assigned = l
                    break
                }
            }
            if (!assigned) {
                max_lane++
                assigned = max_lane
            }
            s_lane[idx] = assigned
            lane_free[assigned] = s_t2[idx]
        }

        # Label width
        lbl_w = 9
        for (l = 1; l <= max_lane; l++) {
            if (length("Slot " l) > lbl_w) lbl_w = length("Slot " l)
        }
        for (j = 1; j <= n_jobs; j++) {
            if (length("J" job_list[j]) > lbl_w) lbl_w = length("J" job_list[j])
        }

        printf "=== ShellOS Gantt Chart (span: 0ms .. %dms, slices: %d, slots: %d) ===\n", \
            span, n_slices, cfg_slots

        # Time axis ruler
        t_mid = int(span / 2)
        s0 = "0ms"
        sm = "+" t_mid "ms"
        se = "+" span "ms"
        pad_lbl = sprintf("%-" lbl_w "s", "Time")
        mid_pos = int(W / 2)
        end_pos = W - length(se)
        axis_lbl = ""
        for (i = 0; i < W; i++) axis_c[i] = " "
        for (i = 1; i <= length(s0) && (i - 1) < W; i++) axis_c[i - 1] = substr(s0, i, 1)
        m_start = mid_pos - int(length(sm) / 2)
        if (m_start > length(s0)) {
            for (i = 1; i <= length(sm) && (m_start + i - 1) < end_pos; i++) {
                axis_c[m_start + i - 1] = substr(sm, i, 1)
            }
        }
        if (end_pos >= length(s0)) {
            for (i = 1; i <= length(se) && (end_pos + i - 1) < W; i++) {
                axis_c[end_pos + i - 1] = substr(se, i, 1)
            }
        }
        for (i = 0; i < W; i++) axis_lbl = axis_lbl axis_c[i]
        printf "%-" lbl_w "s  %s\n", pad_lbl, axis_lbl

        ruler = ""
        for (i = 0; i < W; i++) {
            if (i == mid_pos) ruler = ruler "+"
            else ruler = ruler "-"
        }
        printf "%-" lbl_w "s +%s+\n", "", ruler

        # CPU Slot lanes
        for (l = 1; l <= max_lane; l++) {
            delete lane_grid
            last_c = -1
            for (i = 1; i <= n_slices; i++) {
                idx = ord[i]
                if (s_lane[idx] != l) continue
                c1 = clamp(int((s_t1[idx] - t_min) * W / span), 0, W - 1)
                c2 = (s_t2[idx] == t_max ? W - 1 : clamp(int((s_t2[idx] - t_min) * W / span), c1, W - 1))
                last_c = paint_slice(lane_grid, last_c, c1, c2, s_jid[idx], s_end[idx])
            }
            printf "%-" lbl_w "s [%s]\n", "Slot " l, join_grid(lane_grid)
        }

        print ""
        print "Per-Job Timeline:"
        for (j = 1; j <= n_jobs; j++) {
            jid = job_list[j]
            delete j_grid
            # Stopped gaps first
            for (i = 1; i <= n_gaps; i++) {
                if (g_jid[i] != jid) continue
                c1 = clamp(int((g_t1[i] - t_min) * W / span), 0, W - 1)
                c2 = (g_t2[i] == t_max ? W - 1 : clamp(int((g_t2[i] - t_min) * W / span), c1, W - 1))
                for (c = c1; c <= c2; c++) j_grid[c] = "."
                if (g_end[i] == "KILL_USER" || g_end[i] == "KILL_MEM" || g_end[i] == "KILL_STOP") {
                    j_grid[c2] = "!"
                }
            }
            # Active slices on top
            last_c = -1
            for (i = 1; i <= n_slices; i++) {
                idx = ord[i]
                if (s_jid[idx] != jid) continue
                c1 = clamp(int((s_t1[idx] - t_min) * W / span), 0, W - 1)
                c2 = (s_t2[idx] == t_max ? W - 1 : clamp(int((s_t2[idx] - t_min) * W / span), c1, W - 1))
                last_c = paint_slice(j_grid, last_c, c1, c2, jid, s_end[idx])
            }
            outcome = (final_ev[jid] != "" ? final_ev[jid] : "ACTIVE")
            if (final_det[jid] != "" && outcome == "END") {
                outcome = outcome " " final_det[jid]
            }
            printf "%-" lbl_w "s [%s] %5dms  %s (%d %s)\n", \
                "J" jid, join_grid(j_grid), j_run_ms[jid] + 0, outcome, \
                j_slices[jid] + 0, ((j_slices[jid] + 0) == 1 ? "slice" : "slices")
        }

        print "Legend: J<id> start  # running  . stopped(RR)  * STOP  | END  ! KILL_USER/KILL_MEM  > active"
    }' "$EVENTS_LOG"
}

_rep_render_dashboard_frame() {
    _rep_read_daemon_conf

    local d_status="STOPPED" dpid=""
    if [[ -f "$PID_FILE" ]]; then
        dpid=$(<"$PID_FILE") 2>/dev/null || dpid=""
        if is_shellos_pid "$dpid" start; then
            d_status="RUNNING (pid $dpid)"
        else
            d_status="STOPPED (stale pid)"
        fi
    fi

    local policy="$DEFAULT_POLICY"
    if [[ -r "$POLICY_FILE" ]]; then
        IFS= read -r policy < "$POLICY_FILE" 2>/dev/null || policy="$DEFAULT_POLICY"
        policy="${policy//[[:space:]]/}"
        [[ -n "$policy" ]] || policy="$DEFAULT_POLICY"
    fi

    local now_str
    now_str=$(date '+%Y-%m-%d %H:%M:%S')

    # Single awk pass over job_table.db for state counts, slot usage, and compact job list.
    local jt_summary running_cnt=0
    if [[ -s "$JOB_TABLE" ]]; then
        jt_summary=$(awk -F'|' '
            {
                st[$8]++
                total++
                rows[total] = $0
            }
            END {
                printf "RUNNING_CNT=%d\n", st["RUNNING"] + 0
                printf "Jobs: total=%d  RUNNING=%d  STOPPED=%d  READY=%d  WAITING_MEM=%d  NEW=%d  TERMINATED=%d\n", \
                    total + 0, st["RUNNING"] + 0, st["STOPPED"] + 0, st["READY"] + 0, \
                    st["WAITING_MEM"] + 0, st["NEW"] + 0, st["TERMINATED"] + 0
                printf "%-4s %-8s %-4s %-7s %-7s %-7s %-11s %-7s %-5s %-8s %s\n", \
                    "ID", "OWNER", "PRIO", "BURST", "MEM_KB", "ARR_MS", "STATE", "PID", "PART", "EXIT/K", "CMD"
                shown = 0
                for (i = 1; i <= total && shown < 10; i++) {
                    split(rows[i], f, "|")
                    if (f[8] != "TERMINATED") {
                        ex = (f[13] != "-" ? f[13] : f[12])
                        printf "%-4s %-8s %-4s %-7s %-7s %-7s %-11s %-7s %-5s %-8s %s\n", \
                            f[1], f[2], f[4], f[5], f[6], f[7], f[8], f[9], f[10], ex, f[3]
                        shown++
                    }
                }
                start_term = total - (10 - shown) + 1
                if (start_term < 1) start_term = 1
                for (i = start_term; i <= total && shown < 10; i++) {
                    split(rows[i], f, "|")
                    if (f[8] == "TERMINATED") {
                        ex = (f[13] != "-" ? f[13] : f[12])
                        printf "%-4s %-8s %-4s %-7s %-7s %-7s %-11s %-7s %-5s %-8s %s\n", \
                            f[1], f[2], f[4], f[5], f[6], f[7], f[8], f[9], f[10], ex, f[3]
                        shown++
                    }
                }
            }
        ' "$JOB_TABLE")
        running_cnt="${jt_summary%%$'\n'*}"
        running_cnt="${running_cnt#RUNNING_CNT=}"
        jt_summary="${jt_summary#*$'\n'}"
    else
        jt_summary="Jobs: total=0  RUNNING=0  STOPPED=0  READY=0  WAITING_MEM=0  NEW=0  TERMINATED=0"
    fi

    # Build CPU slot utilization bar without touching slots.fifo.
    local bar_w=16 busy="$running_cnt" total_slots="$_REP_SLOTS" free_slots fill i bar=""
    (( busy > total_slots )) && busy="$total_slots"
    free_slots=$(( total_slots - busy ))
    (( free_slots < 0 )) && free_slots=0
    fill=$(( busy * bar_w / total_slots ))
    for (( i = 0; i < bar_w; i++ )); do
        if (( i < fill )); then bar+="#"; else bar+="."; fi
    done

    # Optional memory manager status if lib/memmgr.sh is loaded/present.
    local mm_out=""
    if [[ -f "$SHELLOS_HOME/lib/memmgr.sh" ]] && ! declare -F mm_status >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "$SHELLOS_HOME/lib/memmgr.sh"
    fi
    if declare -F mm_status >/dev/null 2>&1; then
        mm_out=$(mm_status 2>/dev/null || true)
    fi

    # Recent events from events.log (last 8).
    local ev_out=""
    if [[ -s "$EVENTS_LOG" ]]; then
        ev_out=$(awk -F'|' '
            { lines[NR] = $0; n = NR }
            END {
                s = n - 7; if (s < 1) s = 1
                for (i = s; i <= n; i++) {
                    split(lines[i], f, "|")
                    printf "  %-14s  J%-4s  %-10s  %s\n", f[1], f[2], f[3], f[4]
                }
            }
        ' "$EVENTS_LOG")
    else
        ev_out="  (no events recorded)"
    fi

    _DASH_FRAME=""
    _DASH_FRAME+="=== ShellOS Live Dashboard ($now_str) ==="$'\n'
    _DASH_FRAME+="Daemon: $d_status | Policy: $policy | Quantum: ${_REP_QUANTUM_MS}ms | Poll: ${POLL_MS}ms"$'\n'
    _DASH_FRAME+="CPU Slots: [$bar] $busy/$total_slots busy ($free_slots free)"$'\n'
    _DASH_FRAME+=""$'\n'
    _DASH_FRAME+="$jt_summary"$'\n'
    if [[ -n "$mm_out" ]]; then
        _DASH_FRAME+=""$'\n'
        _DASH_FRAME+="Memory Manager:"$'\n'
        _DASH_FRAME+="$mm_out"$'\n'
    fi
    _DASH_FRAME+=""$'\n'
    _DASH_FRAME+="Recent Events (latest 8):"$'\n'
    _DASH_FRAME+="$ev_out"$'\n'
}

_rep_dash_restore() {
    _rep_tput cnorm
}

# rep_dashboard [--once] [-i SEC] [-n COUNT]: tput live refresh loop.
rep_dashboard() {
    local interval="0.5" max_iters=0 once=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --once|-1)
                once=1; max_iters=1; shift ;;
            -i|--interval)
                [[ "$2" =~ ^[0-9]+(\.[0-9]+)?$ ]] || {
                    echo "dashboard: --interval must be a non-negative number" >&2
                    return 1
                }
                interval="$2"; shift 2 ;;
            -n|--count)
                [[ "$2" =~ ^[0-9]+$ && "$2" -gt 0 ]] || {
                    echo "dashboard: --count must be a positive integer" >&2
                    return 1
                }
                max_iters="$2"; shift 2 ;;
            *)
                echo "dashboard: unknown option '$1'" >&2
                return 1 ;;
        esac
    done

    local use_tput=0
    if (( ! once )) && _rep_tput_available; then
        use_tput=1
    fi

    local dash_stop=0
    if (( use_tput )); then
        _rep_tput civis
        _rep_tput clear
        trap '_rep_dash_restore; echo; exit 0' INT TERM
        trap '_rep_dash_restore' EXIT
    else
        trap 'dash_stop=1' INT TERM
    fi

    local iter=0 el_seq="" ed_seq="" line key=""
    if (( use_tput )); then
        el_seq=$(_rep_tput el)
        ed_seq=$(_rep_tput ed)
    fi

    while (( ! dash_stop )); do
        iter=$((iter + 1))
        _rep_render_dashboard_frame

        if (( use_tput )); then
            _rep_tput cup 0 0
            while IFS= read -r line; do
                printf '%s%s\n' "$line" "$el_seq"
            done <<< "$_DASH_FRAME"
            printf 'Press q or Ctrl-C to exit.%s\n%s' "$el_seq" "$ed_seq"
        else
            (( iter > 1 )) && printf '%s\n' "----------------------------------------------------------------"
            printf '%s' "$_DASH_FRAME"
        fi

        if (( max_iters > 0 && iter >= max_iters )); then
            break
        fi

        if [[ -t 0 ]]; then
            if read -r -s -n 1 -t "$interval" key 2>/dev/null; then
                [[ "$key" == "q" || "$key" == "Q" ]] && break
            fi
        else
            sleep "$interval"
        fi
    done

    if (( use_tput )); then
        _rep_dash_restore
        trap - INT TERM EXIT
    else
        trap - INT TERM
    fi
}

# ==============================================================================
# SECTION 2: METRICS — Raju (rep_metrics)
# ==============================================================================

_rep_bc_norm() {
    local v="$1"
    [[ "$v" == .* ]] && v="0$v"
    printf '%s' "$v"
}

# rep_metrics: per-job and average WT/TAT/RT from events.log via bc.
rep_metrics() {
    if [[ ! -s "$EVENTS_LOG" ]]; then
        echo "No events recorded in $EVENTS_LOG."
        return 0
    fi
    command -v bc >/dev/null 2>&1 || {
        echo "rep_metrics: 'bc' is required but not installed" >&2
        return 1
    }

    local extracted
    extracted=$(awk -F'|' '
        NF >= 3 {
            ts = $1 + 0
            jid = $2
            ev = $3
            det = (NF >= 4 ? $4 : "")

            if (!(jid in seen)) {
                seen[jid] = 1
                jobs[++n_jobs] = jid
                run_time[jid] = 0
            }

            if (ev == "SUBMIT") {
                arr_off = 0
                if (det ~ /arrival_ms=[0-9]+/) {
                    arr_str = det
                    sub(/^.*arrival_ms=/, "", arr_str)
                    sub(/[^0-9].*$/, "", arr_str)
                    arr_off = arr_str + 0
                }
                arrival[jid] = ts + arr_off
                if (min_arr == "" || arrival[jid] < min_arr) min_arr = arrival[jid]
            } else if (ev == "START") {
                if (!(jid in first_start)) first_start[jid] = ts
                run_start[jid] = ts
                is_run[jid] = 1
            } else if (ev == "STOP") {
                if (is_run[jid]) {
                    run_time[jid] += (ts - run_start[jid])
                    is_run[jid] = 0
                }
            } else if (ev == "CONT") {
                run_start[jid] = ts
                is_run[jid] = 1
            } else if (ev == "END" || ev == "KILL_USER" || ev == "KILL_MEM" || ev == "KILL_STOP") {
                if (is_run[jid]) {
                    run_time[jid] += (ts - run_start[jid])
                    is_run[jid] = 0
                }
                t_fin[jid] = ts
                outcome[jid] = (ev == "END" && det != "" ? ev " " det : ev)
                excl[jid] = (ev == "KILL_STOP" ? 1 : 0)
            }
        }
        END {
            if (n_jobs == 0) exit 0
            for (i = 2; i <= n_jobs; i++) {
                cur = jobs[i]
                k = i - 1
                while (k >= 1 && (jobs[k] + 0) > (cur + 0)) {
                    jobs[k + 1] = jobs[k]
                    k--
                }
                jobs[k + 1] = cur
            }
            for (i = 1; i <= n_jobs; i++) {
                jid = jobs[i]
                arr = (jid in arrival ? arrival[jid] : "-")
                rel = (jid in arrival && min_arr != "" ? arrival[jid] - min_arr : "-")
                fs  = (jid in first_start ? first_start[jid] : "-")
                fin = (jid in t_fin ? t_fin[jid] : "-")
                out = (jid in outcome ? outcome[jid] : "ACTIVE")
                printf "%s|%s|%s|%s|%s|%d|%s|%d\n", jid, out, arr, fs, fin, run_time[jid] + 0, rel, excl[jid] + 0
            }
        }
    ' "$EVENTS_LOG")

    if [[ -z "$extracted" ]]; then
        echo "No jobs recorded in $EVENTS_LOG."
        return 0
    fi

    local -a jids=() outcomes=() arrs=() starts=() fins=() runs=() rel_arrs=() excls=()
    local jid out arr fs fin run rel ex
    while IFS='|' read -r jid out arr fs fin run rel ex; do
        jids+=("$jid")
        outcomes+=("$out")
        arrs+=("$arr")
        starts+=("$fs")
        fins+=("$fin")
        runs+=("$run")
        rel_arrs+=("$rel")
        excls+=("$ex")
    done <<< "$extracted"

    local bc_script=""
    bc_script+="sum_rt=0; n_rt=0; sum_tat=0; sum_wt=0; n_done=0"$'\n'

    local i n="${#jids[@]}"
    local -a has_rt=() has_done=()
    for (( i = 0; i < n; i++ )); do
        if [[ "${arrs[$i]}" != "-" && "${starts[$i]}" != "-" ]]; then
            has_rt[$i]=1
            if (( excls[i] )); then
                bc_script+="rt = (${starts[$i]} - ${arrs[$i]}); if (rt < 0) rt = 0; rt"$'\n'
            else
                bc_script+="rt = (${starts[$i]} - ${arrs[$i]}); if (rt < 0) rt = 0; rt; sum_rt += rt; n_rt += 1"$'\n'
            fi
        else
            has_rt[$i]=0
        fi
        if [[ "${arrs[$i]}" != "-" && "${fins[$i]}" != "-" ]]; then
            has_done[$i]=1
            if (( excls[i] )); then
                bc_script+="tat = (${fins[$i]} - ${arrs[$i]}); if (tat < 0) tat = 0; wt = (tat - ${runs[$i]}); if (wt < 0) wt = 0; tat; wt"$'\n'
            else
                bc_script+="tat = (${fins[$i]} - ${arrs[$i]}); if (tat < 0) tat = 0; wt = (tat - ${runs[$i]}); if (wt < 0) wt = 0; tat; wt; sum_tat += tat; sum_wt += wt; n_done += 1"$'\n'
            fi
        else
            has_done[$i]=0
        fi
    done

    bc_script+="scale=2"$'\n'
    bc_script+="avg_rt = 0; if (n_rt > 0) avg_rt = sum_rt / n_rt; avg_rt"$'\n'
    bc_script+="avg_tat = 0; if (n_done > 0) avg_tat = sum_tat / n_done; avg_tat"$'\n'
    bc_script+="avg_wt = 0; if (n_done > 0) avg_wt = sum_wt / n_done; avg_wt"$'\n'

    local -a bc_vals=()
    mapfile -t bc_vals < <(printf '%s' "$bc_script" | bc)

    local idx=0 rt_val tat_val wt_val run_val n_rt_cnt=0 n_done_cnt=0 n_excl_cnt=0
    echo "=== ShellOS Performance Metrics ==="
    printf '%-4s %-16s %-8s %-8s %-8s %-8s %s\n' \
        "ID" "OUTCOME" "ARR(ms)" "RT(ms)" "TAT(ms)" "WT(ms)" "RUN(ms)"
    for (( i = 0; i < n; i++ )); do
        rt_val="-"
        tat_val="-"
        wt_val="-"
        run_val="${runs[$i]}"
        if (( has_rt[i] )); then
            rt_val="${bc_vals[$idx]}"
            idx=$((idx + 1))
            (( ! excls[i] )) && n_rt_cnt=$((n_rt_cnt + 1))
        fi
        if (( has_done[i] )); then
            tat_val="${bc_vals[$idx]}"
            wt_val="${bc_vals[$((idx + 1))]}"
            idx=$((idx + 2))
            if (( excls[i] )); then
                n_excl_cnt=$((n_excl_cnt + 1))
            else
                n_done_cnt=$((n_done_cnt + 1))
            fi
        else
            run_val="-"
        fi
        printf '%-4s %-16s %-8s %-8s %-8s %-8s %s\n' \
            "${jids[$i]}" "${outcomes[$i]}" "${rel_arrs[$i]}" "$rt_val" "$tat_val" "$wt_val" "$run_val"
    done

    local avg_rt avg_tat avg_wt
    avg_rt=$(_rep_bc_norm "${bc_vals[$idx]}")
    avg_tat=$(_rep_bc_norm "${bc_vals[$((idx + 1))]}")
    avg_wt=$(_rep_bc_norm "${bc_vals[$((idx + 2))]}")

    echo "---"
    if (( n_excl_cnt > 0 )); then
        printf 'Completed jobs: %d/%d (RT samples: %d, excluded KILL_STOP: %d)\n' \
            "$n_done_cnt" "$n" "$n_rt_cnt" "$n_excl_cnt"
    else
        printf 'Completed jobs: %d/%d (RT samples: %d)\n' "$n_done_cnt" "$n" "$n_rt_cnt"
    fi
    if (( n_rt_cnt > 0 )); then
        printf 'Avg RT:  %s ms\n' "$avg_rt"
    else
        echo "Avg RT:  -"
    fi
    if (( n_done_cnt > 0 )); then
        printf 'Avg TAT: %s ms\n' "$avg_tat"
        printf 'Avg WT:  %s ms\n' "$avg_wt"
    else
        echo "Avg TAT: -"
        echo "Avg WT:  -"
    fi
}
