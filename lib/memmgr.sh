#!/usr/bin/env bash
# memmgr.sh - ShellOS memory manager supporting MFT and MVT (first/best/worst fit).
#
# Bookkeeping persists under $RUNTIME (mem.conf, mem_blocks.db) guarded by
# $RUNTIME/.mem.lock (fd 7) so subshell calls like $(mm_alloc ...) and separate
# processes like `shellos dashboard` see consistent state without conflicting
# with jobtable's flock on fd 9.

# ---- Internal locking & config helpers --------------------------------------

_mm_with_lock() {
    if [[ "${SHELLOS_NO_LOCK:-0}" == "1" ]]; then
        "$@"
        return $?
    fi
    local lock="$RUNTIME/.mem.lock"
    mkdir -p "$RUNTIME" || return 1
    (
        flock -x 7 || exit 1
        "$@"
    ) 7>"$lock"
}

_mm_read_conf() {
    local conf="$RUNTIME/mem.conf" k v
    [[ -r "$conf" ]] || return 1
    _MM_MODE="" _MM_FIT="" _MM_TOTAL_KB="" _MM_NEXT_ID=0
    while IFS='=' read -r k v; do
        case "$k" in
            mode)     _MM_MODE="$v" ;;
            fit)      _MM_FIT="$v" ;;
            total_kb) _MM_TOTAL_KB="$v" ;;
            next_id)  _MM_NEXT_ID="$v" ;;
        esac
    done < "$conf"
    [[ -n "$_MM_MODE" && -n "$_MM_FIT" && "$_MM_TOTAL_KB" =~ ^[0-9]+$ ]]
}

_mm_write_conf_atomic() {
    local mode="$1" fit="$2" total_kb="$3" next_id="$4" tmp
    tmp=$(mktemp "$RUNTIME/.memconf.XXXXXX") || return 1
    if printf 'mode=%s\nfit=%s\ntotal_kb=%s\nnext_id=%s\n' \
        "$mode" "$fit" "$total_kb" "$next_id" > "$tmp" \
        && mv "$tmp" "$RUNTIME/mem.conf"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

# ---- Locked operations ------------------------------------------------------

_mm_init_locked() {
    local mode="$1" fit="$2" sizes_csv="$3"
    local -a sizes=()
    IFS=',' read -r -a sizes <<< "$sizes_csv"

    local tmp_blk total=0 base=0 i sz
    tmp_blk=$(mktemp "$RUNTIME/.memblk.XXXXXX") || return 1

    if [[ "$mode" == "MFT" ]]; then
        for (( i = 0; i < ${#sizes[@]}; i++ )); do
            sz="${sizes[$i]}"
            printf 'p%d|%d|%d|-|0\n' "$i" "$base" "$sz" >> "$tmp_blk"
            base=$(( base + sz ))
            total=$(( total + sz ))
        done
    else
        total="${sizes[0]}"
        printf -- '-|0|%d|-|0\n' "$total" > "$tmp_blk"
    fi

    if mv "$tmp_blk" "$RUNTIME/mem_blocks.db" \
        && _mm_write_conf_atomic "$mode" "$fit" "$total" 0; then
        return 0
    fi
    rm -f "$tmp_blk"
    return 1
}

_mm_alloc_locked() {
    local job_id="$1" req_kb="$2"
    _mm_read_conf || return 1
    local blocks="$RUNTIME/mem_blocks.db"
    [[ -f "$blocks" ]] || return 1

    local tmp_out tmp_blk
    tmp_out=$(mktemp "$RUNTIME/.mmres.XXXXXX") || return 1
    tmp_blk=$(mktemp "$RUNTIME/.memblk.XXXXXX") || { rm -f "$tmp_out"; return 1; }

    if ! MM_JOB_ID="$job_id" MM_REQ_KB="$req_kb" MM_MODE="$_MM_MODE" \
        MM_FIT="$_MM_FIT" MM_NEXT_ID="$_MM_NEXT_ID" \
        awk -F'|' '
        BEGIN {
            jid = ENVIRON["MM_JOB_ID"]
            req = ENVIRON["MM_REQ_KB"] + 0
            mode = ENVIRON["MM_MODE"]
            fit = ENVIRON["MM_FIT"]
            next_id = ENVIRON["MM_NEXT_ID"] + 0
            dup = 0
            best_idx = 0
            best_sz = 0
        }
        {
            n = NR
            p[n] = $1; b[n] = $2 + 0; s[n] = $3 + 0; j[n] = $4; r[n] = $5 + 0
            if (j[n] == jid) dup = 1
            if (j[n] == "-" && s[n] >= req) {
                if (best_idx == 0) {
                    best_idx = n; best_sz = s[n]
                } else if (fit == "best" && s[n] < best_sz) {
                    best_idx = n; best_sz = s[n]
                } else if (fit == "worst" && s[n] > best_sz) {
                    best_idx = n; best_sz = s[n]
                }
            }
        }
        END {
            if (dup || best_idx == 0) exit 1
            if (mode == "MFT") {
                part_id = p[best_idx]
                limit_kb = s[best_idx]
                new_next = next_id
                j[best_idx] = jid
                r[best_idx] = req
                printf "ALLOC|%s|%d|%d\n", part_id, limit_kb, new_next
                for (i = 1; i <= n; i++) {
                    printf "%s|%d|%d|%s|%d\n", p[i], b[i], s[i], j[i], r[i]
                }
            } else {
                part_id = "b" next_id
                limit_kb = req
                new_next = next_id + 1
                printf "ALLOC|%s|%d|%d\n", part_id, limit_kb, new_next
                for (i = 1; i <= n; i++) {
                    if (i == best_idx) {
                        printf "%s|%d|%d|%s|%d\n", part_id, b[i], req, jid, req
                        if (s[i] > req) {
                            printf "-|%d|%d|-|0\n", b[i] + req, s[i] - req
                        }
                    } else {
                        printf "%s|%d|%d|%s|%d\n", p[i], b[i], s[i], j[i], r[i]
                    }
                }
            }
        }
    ' "$blocks" > "$tmp_out"; then
        rm -f "$tmp_out" "$tmp_blk"
        return 1
    fi

    local header tag part_id limit_kb new_next
    {
        IFS= read -r header
        cat > "$tmp_blk"
    } < "$tmp_out"
    rm -f "$tmp_out"

    IFS='|' read -r tag part_id limit_kb new_next <<< "$header"
    if [[ "$tag" != "ALLOC" ]]; then
        rm -f "$tmp_blk"
        return 1
    fi

    if ! mv "$tmp_blk" "$blocks"; then
        rm -f "$tmp_blk"
        return 1
    fi
    if [[ "$new_next" != "$_MM_NEXT_ID" ]]; then
        _mm_write_conf_atomic "$_MM_MODE" "$_MM_FIT" "$_MM_TOTAL_KB" "$new_next" || return 1
    fi

    printf '%s|%s\n' "$part_id" "$limit_kb"
    return 0
}

_mm_free_locked() {
    local job_id="$1"
    _mm_read_conf || return 0
    local blocks="$RUNTIME/mem_blocks.db"
    [[ -f "$blocks" ]] || return 0

    local tmp_blk
    tmp_blk=$(mktemp "$RUNTIME/.memblk.XXXXXX") || return 1

    if MM_JOB_ID="$job_id" MM_MODE="$_MM_MODE" awk -F'|' '
        BEGIN {
            jid = ENVIRON["MM_JOB_ID"]
            mode = ENVIRON["MM_MODE"]
        }
        {
            n = NR
            p[n] = $1; b[n] = $2 + 0; s[n] = $3 + 0; j[n] = $4; r[n] = $5 + 0
            if (j[n] == jid) {
                j[n] = "-"
                r[n] = 0
                if (mode == "MVT") p[n] = "-"
            }
        }
        END {
            if (mode == "MVT") {
                out_n = 0
                for (i = 1; i <= n; i++) {
                    if (out_n > 0 && o_j[out_n] == "-" && j[i] == "-") {
                        o_s[out_n] += s[i]
                    } else {
                        out_n++
                        o_p[out_n] = p[i]
                        o_b[out_n] = b[i]
                        o_s[out_n] = s[i]
                        o_j[out_n] = j[i]
                        o_r[out_n] = r[i]
                    }
                }
                for (i = 1; i <= out_n; i++) {
                    printf "%s|%d|%d|%s|%d\n", o_p[i], o_b[i], o_s[i], o_j[i], o_r[i]
                }
            } else {
                for (i = 1; i <= n; i++) {
                    printf "%s|%d|%d|%s|%d\n", p[i], b[i], s[i], j[i], r[i]
                }
            }
        }
    ' "$blocks" > "$tmp_blk" && mv "$tmp_blk" "$blocks"; then
        return 0
    fi
    rm -f "$tmp_blk"
    return 1
}

_mm_status_locked() {
    if ! _mm_read_conf || [[ ! -f "$RUNTIME/mem_blocks.db" ]]; then
        echo "memmgr: not initialized"
        return 0
    fi

    MM_MODE="$_MM_MODE" MM_FIT="$_MM_FIT" MM_TOTAL="$_MM_TOTAL_KB" awk -F'|' '
        BEGIN {
            mode = ENVIRON["MM_MODE"]
            fit = ENVIRON["MM_FIT"]
            total = ENVIRON["MM_TOTAL"] + 0
            used_kb = 0; free_kb = 0; n_free = 0; max_free = 0; int_frag = 0
        }
        {
            n = NR
            p[n] = $1; b[n] = $2 + 0; s[n] = $3 + 0; j[n] = $4; r[n] = $5 + 0
            if (j[n] == "-") {
                free_kb += s[n]
                n_free++
                if (s[n] > max_free) max_free = s[n]
            } else {
                used_kb += s[n]
                if (mode == "MFT" && s[n] > r[n]) {
                    int_frag += (s[n] - r[n])
                }
            }
        }
        END {
            ext_frag = (mode == "MVT" && n_free > 1 ? free_kb - max_free : 0)
            printf "Mode: %s | Fit: %s | Total: %d KB | Used: %d KB | Free: %d KB\n",
                mode, fit, total, used_kb, free_kb
            printf "  %-6s %-10s %-10s %-7s %-7s %-9s %s\n",
                "PART", "BASE_KB", "SIZE_KB", "STATUS", "JOB", "REQ_KB", "INT_FRAG_KB"
            for (i = 1; i <= n; i++) {
                if (j[i] == "-") {
                    st = "FREE"; jlbl = "-"; req_out = 0; ifrag = 0
                } else {
                    st = "USED"; jlbl = "J" j[i]; req_out = r[i]
                    ifrag = (mode == "MFT" && s[i] > r[i] ? s[i] - r[i] : 0)
                }
                printf "  %-6s %-10d %-10d %-7s %-7s %-9d %d\n",
                    p[i], b[i], s[i], st, jlbl, req_out, ifrag
            }
            printf "Fragmentation: internal=%d KB | external=%d KB (free_blocks=%d, largest_free=%d KB)\n",
                int_frag, ext_frag, n_free, max_free
        }
    ' "$RUNTIME/mem_blocks.db"
}

# ---- Public Contract API ----------------------------------------------------

# mm_init <MFT|MVT> <first|best|worst> <sizes_csv>
mm_init() {
    local mode="$1" fit="$2" sizes_csv="$3"
    case "$mode" in
        MFT|MVT) ;;
        *) echo "mm_init: mode must be MFT or MVT (got '$mode')" >&2; return 1 ;;
    esac
    case "$fit" in
        first|best|worst) ;;
        *) echo "mm_init: fit must be first, best, or worst (got '$fit')" >&2; return 1 ;;
    esac
    [[ -n "$sizes_csv" ]] || { echo "mm_init: sizes_csv is required" >&2; return 1; }

    local -a sizes=()
    local sz
    IFS=',' read -r -a sizes <<< "$sizes_csv"
    (( ${#sizes[@]} > 0 )) || { echo "mm_init: empty sizes_csv" >&2; return 1; }
    for sz in "${sizes[@]}"; do
        [[ "$sz" =~ ^[0-9]+$ && "$sz" -gt 0 ]] || {
            echo "mm_init: all sizes must be positive integers (got '$sz')" >&2
            return 1
        }
        [[ "$mode" == "MVT" ]] && break
    done

    _mm_with_lock _mm_init_locked "$mode" "$fit" "$sizes_csv"
}

# mm_alloc <job_id> <mem_kb>: echoes "part_id|limit_kb" and returns 0 on fit; 1 otherwise.
mm_alloc() {
    local job_id="$1" mem_kb="$2"
    [[ -n "$job_id" && "$job_id" != *"|"* && "$job_id" != *$'\n'* ]] || return 1
    [[ "$mem_kb" =~ ^[0-9]+$ && "$mem_kb" -gt 0 ]] || return 1
    _mm_with_lock _mm_alloc_locked "$job_id" "$mem_kb"
}

# mm_free <job_id>: release job's partition/block (MVT coalesces adjacent free blocks).
mm_free() {
    local job_id="$1"
    [[ -n "$job_id" && "$job_id" != *"|"* && "$job_id" != *$'\n'* ]] || return 0
    _mm_with_lock _mm_free_locked "$job_id"
}

# mm_status: print blocks plus internal and external fragmentation.
mm_status() {
    _mm_with_lock _mm_status_locked
}
