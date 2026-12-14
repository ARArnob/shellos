#!/usr/bin/env bash

_replay_calibrate() {
    local target_ms="$1" cpu_job="$SHELLOS_HOME/tests/sample_jobs/cpu_job.sh"
    local s e ms
    if [[ -n "${CPU_ITERS_PER_UNIT:-}" ]]; then
        s=$(now_ms)
        "$cpu_job" 2 >/dev/null
        e=$(now_ms)
        ms=$(( (e - s) / 2 ))
        (( ms < 1 )) && ms=1
        _REPLAY_UNIT_MS="$ms"
        return 0
    fi
    local guess=200000 round target2=$(( target_ms * 2 ))
    for round in 1 2 3; do
        s=$(now_ms)
        CPU_ITERS_PER_UNIT="$guess" "$cpu_job" 2 >/dev/null
        e=$(now_ms)
        ms=$(( e - s ))
        (( ms < 1 )) && ms=1
        guess=$(( guess * target2 / ms ))
        (( guess < 1000 )) && guess=1000
    done
    export CPU_ITERS_PER_UNIT="$guess"
    s=$(now_ms)
    "$cpu_job" 2 >/dev/null
    e=$(now_ms)
    ms=$(( (e - s) / 2 ))
    (( ms < 1 )) && ms=1
    _REPLAY_UNIT_MS="$ms"
}

_replay_theoretical() {
    local policy="$1" slots="$2" quantum="$3" jobs_spec="$4"
    SIM_POLICY="$policy" SIM_SLOTS="$slots" SIM_QUANTUM="$quantum" SIM_JOBS="$jobs_spec" \
    awk '
        BEGIN {
            pol = ENVIRON["SIM_POLICY"]
            slots = ENVIRON["SIM_SLOTS"] + 0
            quantum = ENVIRON["SIM_QUANTUM"] + 0
            n = split(ENVIRON["SIM_JOBS"], raw, ";")
            n_jobs = 0
            for (i = 1; i <= n; i++) {
                if (raw[i] == "") continue
                split(raw[i], f, ",")
                n_jobs++
                jid[n_jobs] = f[1] + 0
                arr[n_jobs] = f[2] + 0
                burst[n_jobs] = f[3] + 0
                prio[n_jobs] = f[4] + 0
                rem[n_jobs] = burst[n_jobs]
                fs[n_jobs] = -1
                fin[n_jobs] = -1
            }

            for (s = 1; s <= slots; s++) {
                run_id[s] = 0
                slice[s] = 0
            }
            q_head = 1; q_tail = 0; done_cnt = 0; t = 0

            while (done_cnt < n_jobs) {
                for (i = 1; i <= n_jobs; i++) {
                    if (arr[i] == t) {
                        q_tail++
                        rq[q_tail] = i
                    }
                }
                if (t > 0) {
                    for (s = 1; s <= slots; s++) {
                        j = run_id[s]
                        if (j > 0) {
                            rem[j]--
                            slice[s]++
                            if (rem[j] <= 0) {
                                fin[j] = t
                                run_id[s] = 0
                                slice[s] = 0
                                done_cnt++
                            }
                        }
                    }
                }
                if (done_cnt >= n_jobs) break

                if (pol == "rr" && q_head <= q_tail) {
                    for (s = 1; s <= slots; s++) {
                        j = run_id[s]
                        if (j > 0 && slice[s] >= quantum) {
                            q_tail++
                            rq[q_tail] = j
                            run_id[s] = 0
                            slice[s] = 0
                        }
                    }
                }

                for (s = 1; s <= slots; s++) {
                    if (run_id[s] != 0) continue
                    if (q_head > q_tail) break

                    pick_pos = 0
                    if (pol == "rr") {
                        pick_pos = q_head
                    } else {
                        for (p = q_head; p <= q_tail; p++) {
                            c = rq[p]
                            if (pick_pos == 0) {
                                pick_pos = p
                                continue
                            }
                            b = rq[pick_pos]
                            better = 0
                            if (pol == "sjf") {
                                if (burst[c] < burst[b] || \
                                    (burst[c] == burst[b] && arr[c] < arr[b]) || \
                                    (burst[c] == burst[b] && arr[c] == arr[b] && jid[c] < jid[b])) better = 1
                            } else if (pol == "priority") {
                                if (prio[c] < prio[b] || \
                                    (prio[c] == prio[b] && arr[c] < arr[b]) || \
                                    (prio[c] == prio[b] && arr[c] == arr[b] && jid[c] < jid[b])) better = 1
                            } else {
                                if (arr[c] < arr[b] || (arr[c] == arr[b] && jid[c] < jid[b])) better = 1
                            }
                            if (better) pick_pos = p
                        }
                    }
                    j = rq[pick_pos]
                    for (p = pick_pos; p < q_tail; p++) rq[p] = rq[p + 1]
                    q_tail--
                    if (fs[j] < 0) fs[j] = t
                    run_id[s] = j
                    slice[s] = 0
                }
                t++
            }

            sum_rt = 0; sum_tat = 0; sum_wt = 0
            for (i = 1; i <= n_jobs; i++) {
                rt = fs[i] - arr[i]
                tat = fin[i] - arr[i]
                wt = tat - burst[i]
                sum_rt += rt; sum_tat += tat; sum_wt += wt
                printf "JOB|%d|%d|%d|%d|%d\n", jid[i], rt, tat, wt, fs[i]
            }
            printf "AVG|%.2f|%.2f|%.2f\n", sum_rt / n_jobs, sum_tat / n_jobs, sum_wt / n_jobs
        }
    '
}

_replay_cleanup_dir() {
    local rt_dir="${1:-}"
    if [[ -n "$rt_dir" && -d "$rt_dir" ]]; then
        if [[ -f "$rt_dir/scheduler.pid" ]]; then
            local dpid=""
            dpid=$(<"$rt_dir/scheduler.pid") 2>/dev/null || dpid=""
            if [[ -n "$dpid" ]] && is_shellos_pid "$dpid" start; then
                SHELLOS_RUNTIME="$rt_dir" "$SHELLOS_HOME/bin/shellos" stop >/dev/null 2>&1 || true
            fi
        fi
        rm -rf "$rt_dir"
    fi
}

_replay_run_one() {
    local policy="$1" slots="$2" quantum="$3" unit_ms="$4" show_table="$5"
    local cpu_job="$SHELLOS_HOME/tests/sample_jobs/cpu_job.sh"
    local rt_dir
    rt_dir=$(mktemp -d) || die "replay: failed to create temp runtime"
    _REPLAY_ACTIVE_RT="$rt_dir"

    local b1=$(( 4 * unit_ms )) b2=$(( 1 * unit_ms )) b3=$(( 3 * unit_ms )) b4=$(( 2 * unit_ms ))
    local shellos_bin="$SHELLOS_HOME/bin/shellos"

    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" start -s "$slots" -p "$policy" -q "$quantum" -d >/dev/null \
        || { _replay_cleanup_dir "$rt_dir"; _REPLAY_ACTIVE_RT=""; return 1; }

    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" submit -a 250 -p 4 -b "$b1" -m 32768 -- "$cpu_job" 4 >/dev/null
    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" submit -a 450 -p 3 -b "$b2" -m 49152 -- "$cpu_job" 1 >/dev/null
    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" submit -a 650 -p 1 -b "$b3" -m 65536 -- "$cpu_job" 3 >/dev/null
    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" submit -a 850 -p 2 -b "$b4" -m 32768 -- "$cpu_job" 2 >/dev/null

    local tries=0 active=1
    while (( tries < 1200 )); do
        active=$(awk -F'|' '$8 != "TERMINATED" { c++ } END { print c+0 }' "$rt_dir/job_table.db")
        (( active == 0 )) && break
        sleep 0.05
        tries=$((tries + 1))
    done

    SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" stop >/dev/null || true

    if (( active != 0 )); then
        _replay_cleanup_dir "$rt_dir"
        _REPLAY_ACTIVE_RT=""
        die "replay: timed out waiting for $policy workload to finish"
    fi

    local bad_exits rep_out switches meas_order
    bad_exits=$(awk -F'|' '$8 != "TERMINATED" || $12 != 0 { c++ } END { print c+0 }' "$rt_dir/job_table.db")
    rep_out=$(SHELLOS_RUNTIME="$rt_dir" "$shellos_bin" report)
    switches=$(awk -F'|' '$3 == "STOP" { c++ } END { print c+0 }' "$rt_dir/events.log")
    meas_order=$(awk -F'|' '$3 == "START" { printf "%s,", $2 }' "$rt_dir/events.log")

    local -a meas_arr=() meas_rt=() meas_tat=() meas_wt=() meas_run=()
    local avg_meas_rt="0" avg_meas_tat="0" avg_meas_wt="0"
    local line c_id c_out c_arr c_rt c_tat c_wt c_run
    while IFS= read -r line; do
        if [[ "$line" =~ ^[0-9]+[[:space:]] ]]; then
            read -r c_id c_out _ <<< "$line"
            if [[ "$c_out" == "END" ]]; then
                read -r c_id _ _ c_arr c_rt c_tat c_wt c_run <<< "$line"
            else
                read -r c_id _ c_arr c_rt c_tat c_wt c_run <<< "$line"
            fi
            meas_arr[$c_id]="$c_arr"
            meas_rt[$c_id]="$c_rt"
            meas_tat[$c_id]="$c_tat"
            meas_wt[$c_id]="$c_wt"
            meas_run[$c_id]="$c_run"
        elif [[ "$line" == "Avg RT:"* ]]; then
            avg_meas_rt=$(awk '{ print $3 }' <<< "$line")
        elif [[ "$line" == "Avg TAT:"* ]]; then
            avg_meas_tat=$(awk '{ print $3 }' <<< "$line")
        elif [[ "$line" == "Avg WT:"* ]]; then
            avg_meas_wt=$(awk '{ print $3 }' <<< "$line")
        fi
    done <<< "$rep_out"

    local jobs_spec
    jobs_spec="1,${meas_arr[1]:-0},$b1,4;2,${meas_arr[2]:-150},$b2,3;3,${meas_arr[3]:-300},$b3,1;4,${meas_arr[4]:-450},$b4,2"
    local theo_out
    theo_out=$(_replay_theoretical "$policy" "$slots" "$quantum" "$jobs_spec")

    local -a theo_rt=() theo_tat=() theo_wt=() theo_fs=()
    local avg_theo_rt="0" avg_theo_tat="0" avg_theo_wt="0"
    local tag f1 f2 f3 f4 f5
    while IFS='|' read -r tag f1 f2 f3 f4 f5; do
        if [[ "$tag" == "JOB" ]]; then
            theo_rt[$f1]="$f2"
            theo_tat[$f1]="$f3"
            theo_wt[$f1]="$f4"
            theo_fs[$f1]="$f5"
        elif [[ "$tag" == "AVG" ]]; then
            avg_theo_rt="$f1"
            avg_theo_tat="$f2"
            avg_theo_wt="$f3"
        fi
    done <<< "$theo_out"

    local theo_order
    theo_order=$(for jid in 1 2 3 4; do printf '%s:%s\n' "${theo_fs[$jid]}" "$jid"; done | sort -t: -k1,1n -k2,2n | awk -F: '{ printf "%s,", $2 }')

    local tol=900 overall_pass=1 jid drt dtat dwt status_str
    local timing_enforced="${_REPLAY_TIMING_ENFORCED:-1}"
    local rr_slice_n=0 rr_slice_mean=0 rr_slice_max_over=0 rr_slice_bad=0
    local rr_enforced="no" rr_sum_run=0 rr_sum_limit=0 rr_sum_ok=1 rr_lower_ok=1 rr_tat_ok=1 rr_tat_str="n/a"
    local -a job_burst=(0 "$b1" "$b2" "$b3" "$b4")
    local total_burst=$(( b1 + b2 + b3 + b4 ))
    local tat_limit=$(( total_burst + 150 * switches + 600 ))
    rr_sum_limit=$(( (16 * total_burst + 5000) / 10 ))
    local -a row_status=()
    for jid in 1 2 3 4; do
        if (( bad_exits > 0 )) || [[ "${meas_rt[$jid]:--}" == "-" ]]; then
            row_status[$jid]="FAIL"
            overall_pass=0
            continue
        fi
        if [[ "$policy" == "rr" ]]; then
            local sw_delta sign="+" row_ok=1 jb="${job_burst[$jid]}"
            local r_ms="${meas_run[$jid]:-0}"
            sw_delta=$(( meas_tat[jid] - theo_tat[jid] ))
            (( sw_delta < 0 )) && sign=""

            if ! is_int "$r_ms"; then
                row_ok=0
                rr_lower_ok=0
            else
                rr_sum_run=$(( rr_sum_run + r_ms ))
                if (( r_ms * 10 < 8 * jb )); then
                    row_ok=0
                    rr_lower_ok=0
                fi
            fi

            if (( slots == 1 )); then
                rr_tat_str="ok"
                if (( meas_tat[jid] > tat_limit )); then
                    row_ok=0
                    rr_tat_ok=0
                fi
            fi

            if (( row_ok )); then
                row_status[$jid]="PASS (model ${sign}${sw_delta}ms)"
            elif (( ! timing_enforced )); then
                row_status[$jid]="PASS (model ${sign}${sw_delta}ms, not enforced)"
            else
                row_status[$jid]="FAIL (model ${sign}${sw_delta}ms)"
                overall_pass=0
            fi
        else
            drt=$(( meas_rt[jid] - theo_rt[jid] )); (( drt < 0 )) && drt=$(( -drt ))
            dtat=$(( meas_tat[jid] - theo_tat[jid] )); (( dtat < 0 )) && dtat=$(( -dtat ))
            dwt=$(( meas_wt[jid] - theo_wt[jid] )); (( dwt < 0 )) && dwt=$(( -dwt ))
            if (( drt <= tol && dtat <= tol && dwt <= tol )) && { (( slots != 1 )) || [[ "$meas_order" == "$theo_order" ]]; }; then
                row_status[$jid]="PASS"
            else
                row_status[$jid]="FAIL"
                overall_pass=0
            fi
        fi
    done

    if [[ "$policy" == "rr" ]]; then
        (( ! rr_tat_ok )) && rr_tat_str="FAIL"
        if (( rr_sum_run * 10 > 16 * total_burst + 5000 )); then
            rr_sum_ok=0
            (( timing_enforced )) && overall_pass=0
        fi
        IFS='|' read -r rr_slice_n rr_slice_mean rr_slice_max_over rr_slice_bad < <(
            awk -F'|' -v q="$quantum" -v poll="$POLL_MS" '
                $3 == "START" || $3 == "CONT" { start_ts[$2] = $1 + 0 }
                $3 == "END" || $3 ~ /^KILL_/ { delete start_ts[$2] }
                $3 == "STOP" && ($2 in start_ts) {
                    len = ($1 + 0) - start_ts[$2]
                    delete start_ts[$2]
                    n++
                    sum += len
                    over = len - q
                    if (n == 1 || over > max_over) max_over = over
                    if (len < (q - poll) || len > (q + 250)) bad++
                }
                END {
                    mean = (n > 0) ? sprintf("%.0f", sum / n) : "0"
                    printf "%d|%s|%d|%d\n", n+0, mean, max_over+0, bad+0
                }
            ' "$rt_dir/events.log"
        )
        if (( slots == 1 )); then
            rr_enforced="yes"
            (( rr_slice_bad > 0 )) && overall_pass=0
            (( switches == 0 )) && overall_pass=0
        else
            rr_enforced="no"
        fi
    fi

    _replay_cleanup_dir "$rt_dir"
    _REPLAY_ACTIVE_RT=""

    if (( overall_pass )); then
        status_str="PASS"
        if [[ "$policy" == "rr" ]]; then
            if (( timing_enforced )); then
                status_str="PASS (incl. switch overhead)"
            else
                status_str="PASS (timing checks not enforced: host busy)"
            fi
        fi
    else
        status_str="FAIL"
    fi

    if (( show_table )); then
        echo "=== ShellOS Replay: $policy (slots=$slots, quantum=${quantum}ms, unit=${unit_ms}ms) ==="
        printf '%-4s %-8s %-8s %-9s %-9s %-8s %-8s %s\n' \
            "ID" "THEO_RT" "MEAS_RT" "THEO_TAT" "MEAS_TAT" "THEO_WT" "MEAS_WT" "STATUS"
        for jid in 1 2 3 4; do
            printf '%-4s %-8s %-8s %-9s %-9s %-8s %-8s %s\n' \
                "$jid" "${theo_rt[$jid]}" "${meas_rt[$jid]:--}" \
                "${theo_tat[$jid]}" "${meas_tat[$jid]:--}" \
                "${theo_wt[$jid]}" "${meas_wt[$jid]:--}" "${row_status[$jid]}"
        done
        echo "---"
        printf 'THEO Avg: RT=%s ms | TAT=%s ms | WT=%s ms\n' \
            "$avg_theo_rt" "$avg_theo_tat" "$avg_theo_wt"
        printf 'MEAS Avg: RT=%s ms | TAT=%s ms | WT=%s ms\n' \
            "$avg_meas_rt" "$avg_meas_tat" "$avg_meas_wt"
        if [[ "$policy" == "rr" ]]; then
            local rr_work_str="ok" rr_work_disp rr_tat_disp
            (( ! rr_lower_ok || ! rr_sum_ok )) && rr_work_str="FAIL"
            if (( timing_enforced )); then
                rr_work_disp="work $rr_work_str (sum(run)=${rr_sum_run}/${rr_sum_limit}ms)"
                rr_tat_disp="TAT bound $rr_tat_str"
            else
                rr_work_disp="work $rr_work_str (not enforced) (sum(run)=${rr_sum_run}/${rr_sum_limit}ms)"
                if (( slots == 1 )); then
                    rr_tat_disp="TAT bound $rr_tat_str (not enforced)"
                else
                    rr_tat_disp="TAT bound n/a (not enforced)"
                fi
            fi
            echo "Note: RR includes expected SIGSTOP/SIGCONT context-switch and POLL_MS (${POLL_MS}ms) overhead (STOP events: $switches)."
            echo "RR checks: slices $rr_slice_n, mean $rr_slice_mean ms, max overshoot $rr_slice_max_over ms (limit 250, enforced: $rr_enforced) | $rr_work_disp | $rr_tat_disp"
        fi
        echo "Result: $status_str"
    fi

    _REPLAY_LAST_RES="$policy|$avg_meas_rt|$avg_meas_tat|$avg_meas_wt|$status_str"
    (( overall_pass ))
}

_replay_sample_cpu_pct() {
    local _ u1 n1 s1 id1 iw1 iq1 si1 st1 u2 n2 s2 id2 iw2 iq2 si2 st2
    local tot1 tot2 busy1 busy2 dt db
    read -r _ u1 n1 s1 id1 iw1 iq1 si1 st1 _ < /proc/stat || { echo 0; return 0; }
    sleep 1
    read -r _ u2 n2 s2 id2 iw2 iq2 si2 st2 _ < /proc/stat || { echo 0; return 0; }
    tot1=$(( ${u1:-0} + ${n1:-0} + ${s1:-0} + ${id1:-0} + ${iw1:-0} + ${iq1:-0} + ${si1:-0} + ${st1:-0} ))
    tot2=$(( ${u2:-0} + ${n2:-0} + ${s2:-0} + ${id2:-0} + ${iw2:-0} + ${iq2:-0} + ${si2:-0} + ${st2:-0} ))
    busy1=$(( tot1 - ${id1:-0} - ${iw1:-0} ))
    busy2=$(( tot2 - ${id2:-0} - ${iw2:-0} ))
    dt=$(( tot2 - tot1 ))
    db=$(( busy2 - busy1 ))
    if (( dt > 0 && db >= 0 )); then
        echo $(( db * 100 / dt ))
    else
        echo 0
    fi
}

cmd_replay() {
    local policy="$DEFAULT_POLICY" compare=0 quantum="$QUANTUM_MS" slots=1
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p|--policy)
                [[ $# -ge 2 ]] || die "replay: $1 requires a policy"
                policy="$2"; shift 2 ;;
            -q|--quantum)
                [[ $# -ge 2 ]] || die "replay: $1 requires ms"
                quantum="$2"; shift 2 ;;
            -s|--slots)
                [[ $# -ge 2 ]] || die "replay: $1 requires slot count"
                slots="$2"; shift 2 ;;
            -c|--compare)
                compare=1; shift ;;
            fcfs|sjf|priority|rr)
                policy="$1"; shift ;;
            *)
                die "replay: unknown option '$1'" ;;
        esac
    done

    is_int "$quantum" && (( quantum > 0 )) || die "replay: --quantum must be a positive integer"
    is_int "$slots" && (( slots > 0 )) || die "replay: --slots must be a positive integer"
    [[ " $VALID_POLICIES " == *" $policy "* ]] || die "replay: policy must be one of: $VALID_POLICIES"

    _REPLAY_ACTIVE_RT=""
    trap '_replay_cleanup_dir "${_REPLAY_ACTIVE_RT:-}"' INT TERM EXIT

    _REPLAY_TIMING_ENFORCED=1
    local host_busy_pct
    host_busy_pct=$(_replay_sample_cpu_pct)
    if (( host_busy_pct >= 25 )); then
        echo "WARNING: host is busy (${host_busy_pct}% CPU in use). RR timing checks c and d are informational in this run; use an idle machine for a real result." >&2
        _REPLAY_TIMING_ENFORCED=0
    fi

    local target_unit="${REPLAY_UNIT_MS:-250}"
    is_int "$target_unit" && (( target_unit > 0 )) || target_unit=250
    _replay_calibrate "$target_unit"
    local unit_ms="$_REPLAY_UNIT_MS"

    if (( compare )); then
        local -a rows=()
        local pol any_fail=0
        echo "Running 4-policy comparison (slots=$slots, quantum=${quantum}ms, unit=${unit_ms}ms)..."
        for pol in fcfs sjf priority rr; do
            _replay_run_one "$pol" "$slots" "$quantum" "$unit_ms" 0 || any_fail=1
            rows+=("$_REPLAY_LAST_RES")
        done
        echo
        echo "=== ShellOS Replay Policy Comparison (slots=$slots, quantum=${quantum}ms, unit=${unit_ms}ms) ==="
        printf '%-10s %-13s %-13s %-13s %s\n' \
            "Policy" "Avg RT(ms)" "Avg TAT(ms)" "Avg WT(ms)" "Status"
        local r p art atat awt st
        for r in "${rows[@]}"; do
            IFS='|' read -r p art atat awt st <<< "$r"
            printf '%-10s %-13s %-13s %-13s %s\n' "$p" "$art" "$atat" "$awt" "$st"
        done
        trap - INT TERM EXIT
        return "$any_fail"
    else
        local rc=0
        _replay_run_one "$policy" "$slots" "$quantum" "$unit_ms" 1 || rc=$?
        trap - INT TERM EXIT
        return "$rc"
    fi
}
