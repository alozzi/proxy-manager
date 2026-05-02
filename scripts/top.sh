#!/bin/bash
# proxy top — htop-style live monitor for the forward-proxy.
#
# Same architecture as vpn top: background probes update cached state at
# per-component cadences; a single render thread repaints from cache with
# cursor-positioned writes. CPU stays near zero in steady state.

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
source "$SCRIPT_DIR/config.sh"

# ─── ANSI ─────────────────────────────────────────────────────────────────
ESC=$'\033'
ALT_ON="${ESC}[?1049h"; ALT_OFF="${ESC}[?1049l"
CUR_HIDE="${ESC}[?25l"; CUR_SHOW="${ESC}[?25h"
WRAP_OFF="${ESC}[?7l"; WRAP_ON="${ESC}[?7h"
HOME="${ESC}[H"; CLR_EOL="${ESC}[K"; CLR_SCR="${ESC}[2J"
B="${ESC}[1m"; D="${ESC}[2m"; R="${ESC}[0m"
FG_RED="${ESC}[31m"; FG_GRN="${ESC}[32m"; FG_YEL="${ESC}[33m"
FG_CYA="${ESC}[36m"; FG_MAG="${ESC}[35m"; FG_BLU="${ESC}[34m"
# High-contrast pulse pair (used for alert flashes — see render_pulse).
FG_PULSE_A="${ESC}[1;97;41m"   # bold + white fg + red bg (alarm box)
FG_PULSE_B="${ESC}[1;91m"      # bold + bright red fg, default bg

move() { printf '%s[%d;%dH' "$ESC" "$1" "$2"; }

# ─── Terminal geometry ────────────────────────────────────────────────────
COLS=80; LINES=24
update_dims() {
    COLS=$(tput cols 2>/dev/null || echo 80)
    LINES=$(tput lines 2>/dev/null || echo 24)
    COLS=$((COLS - 1))                          # 1-col right gutter
    NEED_REPAINT=1
}
update_dims
NEED_REPAINT=1
trap update_dims WINCH

# ─── State dir ────────────────────────────────────────────────────────────
STATE_DIR=$(mktemp -d /tmp/proxy-top.XXXXXX)
PROBE_PIDS=()
PAUSED=0
SHOW_LOG=1
SHOW_HELP=0
RENDER_FRAME=0

s_set() { printf '%s' "$2" > "$STATE_DIR/$1.tmp" && mv "$STATE_DIR/$1.tmp" "$STATE_DIR/$1"; }
s_get() { [ -f "$STATE_DIR/$1" ] && cat "$STATE_DIR/$1" || printf '%s' "${2:-}"; }
s_paused() { [ -f "$STATE_DIR/paused" ]; }

hist_push() {
    local f="$STATE_DIR/$1.hist" v="$2" max="${3:-256}"
    { [ -f "$f" ] && cat "$f"; echo "$v"; } | tail -n "$max" > "$f.tmp" && mv "$f.tmp" "$f"
}

# ─── Probes ───────────────────────────────────────────────────────────────
probe_clock() { s_set clock "$(date +%H:%M:%S)"; }

probe_container() {
    local new_state container_id started
    container_id=$(docker ps --filter "name=^${CONTAINER_NAME}$" --format '{{.ID}}' 2>/dev/null | head -1)
    if [ -n "$container_id" ]; then
        new_state="up"
        started=$(docker inspect -f '{{.State.StartedAt}}' "$CONTAINER_NAME" 2>/dev/null)
        if [ -n "$started" ]; then
            local since
            since=$(date -d "$started" +%s 2>/dev/null)
            [ -n "$since" ] && s_set container_since "$since"
        fi
    else
        new_state="down"
    fi

    # Disconnect alarm: arm a 60s window on transition out of "up". OSC 9/777
    # fires a one-shot desktop notification (cmux/iTerm2/urxvt).
    local prev; prev=$(s_get container '')
    if [[ "$prev" == "up" && "$new_state" != "up" ]]; then
        local until_us=$(( ${EPOCHREALTIME/./} + 60000000 ))
        s_set alarm_until_us "$until_us"
        rm -f "$STATE_DIR/muted"
        {
            printf '\033]9;Proxy container stopped\a'
            printf '\033]777;notify;Proxy container stopped;%s is no longer running\a' "$CONTAINER_NAME"
        } > /dev/tty 2>/dev/null
    fi
    s_set container "$new_state"
}

probe_auth_manager() {
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
        s_set auth_mgr "running:$(cat "$PID_FILE")"
    else
        s_set auth_mgr "stopped"
    fi
    # Track last successful auth refresh from log.
    if [ -f "$LOG_FILE" ]; then
        local line
        line=$(grep "Auth refreshed" "$LOG_FILE" 2>/dev/null | tail -1)
        if [ -n "$line" ]; then
            local ts="${line:0:19}"
            local epoch
            epoch=$(date -d "$ts" +%s 2>/dev/null)
            [ -n "$epoch" ] && s_set last_refresh_epoch "$epoch"
        fi
    fi
}

probe_upstream_tcp() {
    if nc -zw2 "$UPSTREAM_HOST" "$UPSTREAM_PORT" 2>/dev/null; then
        s_set upstream_tcp "ok"
    else
        s_set upstream_tcp "fail"
    fi
}

probe_vpn() {
    # Advisory only — proxy works without VPN for direct/external sites.
    if command -v tailscale >/dev/null 2>&1; then
        local exit_id
        exit_id=$(sudo -n tailscale status --json 2>/dev/null \
                  | yq -p json -r '.ExitNodeStatus.ID // ""' 2>/dev/null)
        if [ -n "$exit_id" ]; then s_set vpn "up"; return; fi
    fi
    if ip route 2>/dev/null | grep -q ' dev tun'; then
        s_set vpn "up"
    else
        s_set vpn "down"
    fi
}

probe_cron() {
    if crontab -l 2>/dev/null | grep -q "$CRON_TAG"; then
        s_set cron "enabled"
    else
        s_set cron "disabled"
    fi
}

probe_log() {
    [ -f "$LOG_FILE" ] || { s_set log ""; return; }
    tail -n 500 "$LOG_FILE" > "$STATE_DIR/log.tmp" && mv "$STATE_DIR/log.tmp" "$STATE_DIR/log"
}

# Static-config snapshot: how many entries are configured for each kind of
# routing decision and when the corresponding file was last edited. Cheap.
probe_routing() {
    count_lines() {
        [ -f "$1" ] || { echo 0; return; }
        grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null | wc -l
    }
    file_age() {
        [ -f "$1" ] || { echo "—"; return; }
        local mt; mt=$(stat -c '%Y' "$1" 2>/dev/null)
        [ -z "$mt" ] && { echo "—"; return; }
        local age=$(( $(date +%s) - mt ))
        if   (( age < 60 ));      then printf '%ds' "$age"
        elif (( age < 3600 ));    then printf '%dm' $((age/60))
        elif (( age < 86400 ));   then printf '%dh' $((age/3600))
        elif (( age < 86400*30 ));then printf '%dd' $((age/86400))
        else                           printf '%dmo' $((age/(86400*30)))
        fi
    }
    s_set routing_bypass    "$(count_lines "$BYPASS_FILE")"
    s_set routing_upstream  "$(count_lines "$DOMAINS_FILE")"
    s_set routing_services  "$(count_lines "$PORTS_FILE")"
    s_set routing_age_bypass    "$(file_age "$BYPASS_FILE")"
    s_set routing_age_upstream  "$(file_age "$DOMAINS_FILE")"
    s_set routing_age_services  "$(file_age "$PORTS_FILE")"
}

# Live access-log probe. Reads the squid container's /var/log/squid/access.log
# via `docker exec`, computes:
#   • a fresh per-minute request count, appended to a 1440-sample circular
#     history (= 24h at one-minute resolution); sparkline downsamples that
#     to whatever column width is available.
#   • top destination hosts over the last 24 hours, split by hierarchy
#     (DIRECT vs PARENT — i.e. bypass route vs upstream-proxy route).
#   • a total request count across the 24h window.
#
# On the first invocation, the per-minute history is *backfilled* from the
# log so the sparkline shows real history immediately rather than building
# up from zero.
probe_access() {
    container_running_quick() {
        docker ps --filter "name=^${CONTAINER_NAME}$" --format '{{.Names}}' 2>/dev/null \
            | grep -q "^${CONTAINER_NAME}$"
    }
    if ! container_running_quick; then
        s_set access_rate 0
        s_set total_24h 0
        s_set top_hosts ""
        hist_push access_rate 0 1440
        return
    fi

    local raw="$STATE_DIR/.access.raw"
    local now; now=$(date +%s)
    local cut_24h=$((now - 86400))

    # Stream-filter the entire access.log down to the last 24 hours. Awk does
    # the timestamp comparison on the wire so we don't materialize gigabytes.
    docker exec "$CONTAINER_NAME" cat /var/log/squid/access.log 2>/dev/null \
        | awk -v cut="$cut_24h" '$1 + 0 >= cut' > "$raw"

    if [ ! -s "$raw" ]; then
        s_set access_rate 0
        s_set total_24h 0
        s_set top_hosts ""
        hist_push access_rate 0 1440
        rm -f "$raw"
        return
    fi

    # Current minute's request count — the freshest sparkline sample.
    local rate
    rate=$(awk -v cut=$((now - 60)) '$1 + 0 >= cut' "$raw" | wc -l)
    s_set access_rate "$rate"

    # First-run backfill: bin every entry into per-minute buckets relative to
    # `now` so the sparkline starts populated with real 24h history.
    if [ ! -f "$STATE_DIR/access_backfilled" ]; then
        awk -v now="$now" '
            BEGIN { for (i = 0; i < 1440; i++) bucket[i] = 0 }
            {
                age_min = int((now - $1) / 60)
                if (age_min >= 1 && age_min < 1440) bucket[1439 - age_min]++
            }
            END {
                # Emit 1439 historical buckets; the current minute is appended
                # below by hist_push so this single render frame already shows
                # a fully-populated 24h sparkline.
                for (i = 0; i < 1439; i++) print bucket[i]
            }
        ' "$raw" > "$STATE_DIR/access_rate.hist"
        echo "$rate" >> "$STATE_DIR/access_rate.hist"
        touch "$STATE_DIR/access_backfilled"
    else
        hist_push access_rate "$rate" 1440
    fi

    # 24h total request count.
    s_set total_24h "$(wc -l < "$raw")"

    # Single awk pass that does two things:
    #   1) Per-host: total / direct / parent / other counts → top_hosts (used
    #      by the Traffic section).
    #   2) Per-rule: every entry in bypass.txt / domains.txt / ports.txt gets
    #      its own counter; every access-log hit increments the counter of
    #      whichever rule it matched. This is what the Network section's
    #      right column displays — the *rules themselves* with traffic
    #      annotated, including zero-hit rules so the full list is visible.
    #
    # Squid dstdomain semantics: a leading dot matches the domain itself
    # plus any subdomain; otherwise exact host match.
    local hosts_out="$STATE_DIR/.hosts_unsorted"
    local bx_rules_out="$STATE_DIR/.bx_rules"
    local up_rules_out="$STATE_DIR/.up_rules"
    local sv_rules_out="$STATE_DIR/.sv_rules"
    awk -v bypass_file="$BYPASS_FILE" \
        -v upstream_file="$DOMAINS_FILE" \
        -v service_file="$PORTS_FILE" \
        -v hosts_out="$hosts_out" \
        -v bx_rules_out="$bx_rules_out" \
        -v up_rules_out="$up_rules_out" \
        -v sv_rules_out="$sv_rules_out" \
        -v now_ts="$now" '
        # load_list keeps both the matching keys (stripped of leading dot
        # and trailing :port for matching efficiency) and the original
        # rule string (for display + the per-rule output map).
        function load_list(file, exact, wild, orig,    line, raw, key, k) {
            k = 0
            while ((getline line < file) > 0) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
                if (line == "" || line ~ /^#/) continue
                raw = line
                sub(/:[0-9]+$/, "", line)
                if (substr(line, 1, 1) == ".") {
                    key = substr(line, 2)
                    wild[key] = raw
                } else {
                    exact[line] = raw
                }
                orig[++k] = raw
            }
            close(file)
        }
        # rule_for returns the original rule string a host matches, or "".
        function rule_for(host, exact, wild,    p) {
            if (host in exact) return exact[host]
            for (p in wild)
                if (host == p || host ~ ("\\." p "$")) return wild[p]
            return ""
        }
        BEGIN {
            load_list(bypass_file,   bx_exact, bx_wild, bx_orig)
            load_list(upstream_file, up_exact, up_wild, up_orig)
            load_list(service_file,  sv_exact, sv_wild, sv_orig)
        }
        {
            url = $7
            sub(/[?#].*$/, "", url)
            sub(/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//, "", url)
            sub(/\/.*$/, "", url)
            sub(/:[0-9]+$/, "", url)

            hier = $9
            sub(/\/.*$/, "", hier)

            count[url]++
            if (hier ~ /PARENT/)      parent[url]++
            else if (hier ~ /DIRECT/) direct[url]++
            else                      other[url]++

            # Per-host hourly buckets for the time-series sparkline.
            # 60 buckets across 24h = 24 minutes per bucket. Bucket 59 is
            # "right now"; bucket 0 is "24h ago".
            age = now_ts - ($1 + 0)
            if (age >= 0 && age < 86400) {
                b = 59 - int(age * 60 / 86400)
                if (b < 0) b = 0
                if (b > 59) b = 59
                hist[url SUBSEP b]++
            }

            r = rule_for(url, bx_exact, bx_wild); if (r != "") bx_hits[r]++
            r = rule_for(url, up_exact, up_wild); if (r != "") up_hits[r]++
            r = rule_for(url, sv_exact, sv_wild); if (r != "") sv_hits[r]++
        }
        END {
            for (h in count) {
                d = direct[h]+0; p = parent[h]+0; o = other[h]+0
                # Build CSV of 60 bucket counts so the renderer can draw a
                # time-series sparkline per host.
                bs = ""
                for (b = 0; b < 60; b++) {
                    bs = bs (b == 0 ? "" : ",") (hist[h SUBSEP b]+0)
                }
                printf "%d\t%d\t%d\t%d\t%s\t%s\n", count[h], d, p, o, h, bs > hosts_out
            }
            # Iterate the original (configured) rule list so zero-hit rules
            # are still emitted — the user wants to see their full ruleset.
            for (i = 1; i in bx_orig; i++) {
                r = bx_orig[i]; c = (r in bx_hits) ? bx_hits[r] : 0
                printf "%d\t%s\n", c, r > bx_rules_out
            }
            for (i = 1; i in up_orig; i++) {
                r = up_orig[i]; c = (r in up_hits) ? up_hits[r] : 0
                printf "%d\t%s\n", c, r > up_rules_out
            }
            for (i = 1; i in sv_orig; i++) {
                r = sv_orig[i]; c = (r in sv_hits) ? sv_hits[r] : 0
                printf "%d\t%s\n", c, r > sv_rules_out
            }
        }
    ' "$raw"

    # Top hosts (for Traffic section).
    sort -t$'\t' -k1,1 -rn "$hosts_out" | head -10 > "$STATE_DIR/top_hosts.tmp"
    mv "$STATE_DIR/top_hosts.tmp" "$STATE_DIR/top_hosts"

    # Per-rule: sort by hit count desc, keep top 20. Includes zero-hit rules
    # so dormant configuration is still visible (just sorted to the bottom).
    [ -f "$bx_rules_out" ] && sort -t$'\t' -k1,1 -rn "$bx_rules_out" | head -20 > "$STATE_DIR/rules_bypass"   || : > "$STATE_DIR/rules_bypass"
    [ -f "$up_rules_out" ] && sort -t$'\t' -k1,1 -rn "$up_rules_out" | head -20 > "$STATE_DIR/rules_upstream" || : > "$STATE_DIR/rules_upstream"
    [ -f "$sv_rules_out" ] && sort -t$'\t' -k1,1 -rn "$sv_rules_out" | head -20 > "$STATE_DIR/rules_service"  || : > "$STATE_DIR/rules_service"

    rm -f "$raw" "$hosts_out" "$bx_rules_out" "$up_rules_out" "$sv_rules_out"
}

# Single coordinator: fires direct + upstream URL probes in parallel and
# only appends to either history once both complete. Uses HEAD via the local
# proxy and parses the curl `time_total` so the latency reflects what
# applications experience.
probe_urls() {
    local direct_raw="$STATE_DIR/.url_direct.raw"
    local up_raw="$STATE_DIR/.url_up.raw"
    local prod_raw="$STATE_DIR/.url_prod.raw"
    rm -f "$direct_raw" "$up_raw" "$prod_raw"

    # -k (insecure) because corporate parent proxies often MITM TLS for
    # upstream-routed traffic — we just want a reachability+latency probe,
    # not a cert-validity check. Browsers handle the corporate CA via OS
    # trust store; this script doesn't need to.
    if [ -n "$TEST_DIRECT_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_DIRECT_URL" \
            --connect-timeout 4 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$direct_raw" 2>/dev/null ) &
    fi
    if [ -n "$TEST_UPSTREAM_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_UPSTREAM_URL" \
            --connect-timeout 4 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$up_raw" 2>/dev/null ) &
    fi
    if [ -n "$TEST_PRODUCTION_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_PRODUCTION_URL" \
            --connect-timeout 4 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$prod_raw" 2>/dev/null ) &
    fi
    wait

    parse_url_result direct     "$direct_raw" "$TEST_DIRECT_URL"
    parse_url_result upstream   "$up_raw"     "$TEST_UPSTREAM_URL"
    parse_url_result production "$prod_raw"   "$TEST_PRODUCTION_URL"
    rm -f "$direct_raw" "$up_raw" "$prod_raw"
}

# Convert a curl -w output line into ok:<ms>/fail/skip + history push.
parse_url_result() {
    local key="$1" file="$2" url="$3"
    local statefile_val="${key}_url"
    local hist_key="url_${key}"

    if [ -z "$url" ]; then
        s_set "$statefile_val" "skip"
        return
    fi
    if [ ! -s "$file" ]; then
        s_set "$statefile_val" "fail"
        hist_push "$hist_key" 0
        return
    fi
    local code time_s
    read -r code time_s < "$file"
    if [[ "$code" =~ ^(200|201|204|301|302|303|307|308)$ ]]; then
        local ms
        ms=$(awk -v t="$time_s" 'BEGIN{ printf "%.1f", t*1000 }')
        s_set "$statefile_val" "ok:$ms:$code"
        hist_push "$hist_key" "$ms"
    else
        s_set "$statefile_val" "fail:$code"
        hist_push "$hist_key" 0
    fi
}

probe_alarm() {
    local until_us; until_us=$(s_get alarm_until_us '')
    [ -z "$until_us" ] && return
    local now_us=${EPOCHREALTIME/./}
    if (( now_us < until_us )); then
        [ -f "$STATE_DIR/muted" ] || printf '\a' > /dev/tty 2>/dev/null
    else
        rm -f "$STATE_DIR/alarm_until_us" "$STATE_DIR/muted"
    fi
}

# ─── Probe loops ──────────────────────────────────────────────────────────
probe_loop() {
    local fn="$1" period="$2"
    trap 'true' USR1
    while true; do
        s_paused || "$fn"
        local now sleep_for
        now=$(date +%s.%N)
        sleep_for=$(awk -v n="$now" -v p="$period" \
            'BEGIN{ s=(int(n/p)+1)*p - n; if (s<0.001) s+=p; printf "%.3f", s }')
        sleep "$sleep_for" &
        wait $! 2>/dev/null
    done
}

start_probes() {
    probe_loop probe_clock          1   & PROBE_PIDS+=($!)
    probe_loop probe_container      1   & PROBE_PIDS+=($!)
    probe_loop probe_auth_manager   1   & PROBE_PIDS+=($!)
    probe_loop probe_log            1   & PROBE_PIDS+=($!)
    probe_loop probe_urls           1   & PROBE_PIDS+=($!)
    probe_loop probe_access        60   & PROBE_PIDS+=($!)
    probe_loop probe_upstream_tcp   5   & PROBE_PIDS+=($!)
    probe_loop probe_vpn            5   & PROBE_PIDS+=($!)
    probe_loop probe_routing       30   & PROBE_PIDS+=($!)
    probe_loop probe_cron          60   & PROBE_PIDS+=($!)
    probe_loop probe_alarm          1   & PROBE_PIDS+=($!)
}

wake_probes() {
    local pid; for pid in "${PROBE_PIDS[@]}"; do kill -USR1 "$pid" 2>/dev/null; done
}

stop_probes() {
    local pid; for pid in "${PROBE_PIDS[@]}"; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
    PROBE_PIDS=()
}

# ─── Box & layout helpers (identical structure to vpn top) ────────────────
sw() {
    case "$1" in
        ok|up|ON|active|enabled|running|reachable|OK|Configured) printf '%s●%s %s' "$FG_GRN" "$R" "$2" ;;
        warn|partial)                                            printf '%s●%s %s' "$FG_YEL" "$R" "$2" ;;
        *)                                                       printf '%s●%s %s' "$FG_RED" "$R" "$2" ;;
    esac
}

shopt -s extglob
vlen() {
    local s="${1//$'\e['*([0-9;])[a-zA-Z]/}"
    printf '%d' "${#s}"
}

pad_r() {
    local n=$1 s=$2 v
    v=$(vlen "$s")
    local p=$((n - v))
    (( p < 0 )) && { printf '%s' "$s"; return; }
    printf '%s%*s' "$s" "$p" ''
}

trunc_v() {
    local n=$1 s=$2 v
    v=$(vlen "$s")
    (( v <= n )) && { printf '%s' "$s"; return; }
    local plain="${s//$'\e['*([0-9;])[a-zA-Z]/}"
    printf '%s%s' "${plain:0:$((n-1))}" '…'
}

hr() {
    local n=$1 c="${2:-─}" out=""
    local i; for ((i=0; i<n; i++)); do out+="$c"; done
    printf '%s' "$out"
}

box_top() {
    local title="$1" w=$2
    local right=$((w - ${#title} - 5))
    (( right < 1 )) && right=1
    printf '%s┌─ %s%s %s%s%s┐%s' \
        "$D" "$R" \
        "$B$FG_CYA$title$R" \
        "$D" "$(hr "$right")" "" "$R"
}

box_bot() {
    local w=$1
    printf '%s└%s┘%s' "$D" "$(hr $((w - 2)))" "$R"
}

box_row() {
    local w=$1 content=$2
    local inner=$((w - 4))
    local v; v=$(vlen "$content")
    if (( v > inner )); then
        content=$(trunc_v "$inner" "$content")
    fi
    printf '%s│%s %s %s│%s' "$D" "$R" "$(pad_r "$inner" "$content")" "$D" "$R"
}

# ─── Sparkline ────────────────────────────────────────────────────────────
SPARK_CHARS=(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)
# sparkline KEY [TARGET_W]
#   KEY       — name of the .hist file under $STATE_DIR (without extension)
#   TARGET_W  — optional: bucket-average the input down to TARGET_W samples.
#               Useful when the history is much longer than the column width
#               (e.g. 1440 minutes of access data into a ~76-char box).
sparkline() {
    local f="$STATE_DIR/$1.hist"
    local target_w="${2:-0}"
    [ -f "$f" ] || { printf ''; return; }

    local vals
    if (( target_w > 0 )); then
        # Awk-driven bucket-averaging: faster than a bash for-loop and runs
        # in a single subshell. Falls through to identity when N <= TARGET_W.
        mapfile -t vals < <(awk -v w="$target_w" '
            { v[NR] = $1 + 0 }
            END {
                if (NR == 0) exit
                if (NR <= w) { for (i=1; i<=NR; i++) print v[i]; exit }
                for (i=0; i<w; i++) {
                    s = int(i * NR / w) + 1
                    e = int((i+1) * NR / w)
                    if (e < s) e = s
                    sum = 0; cnt = 0
                    for (j=s; j<=e; j++) { sum += v[j]; cnt++ }
                    print (cnt > 0 ? int(sum/cnt) : 0)
                }
            }
        ' "$f")
    else
        mapfile -t vals < "$f"
    fi
    [ ${#vals[@]} -eq 0 ] && return

    # Zero-value buckets are treated as "no data" (no probe / no traffic in
    # that minute) and render as blank space, NOT as the lowest sparkline
    # glyph. Otherwise long stretches of zero-traffic look like a low wall
    # of ▁ chars which falsely implies activity. min/max are computed over
    # non-zero values so the visible range maps to the actual signal.
    local min max v out="" any_nonzero=0
    min=999999; max=0
    for v in "${vals[@]}"; do
        local i; i=${v%.*}; i=${i:-0}
        (( i == 0 )) && continue
        any_nonzero=1
        (( i < min )) && min=$i
        (( i > max )) && max=$i
    done
    if (( any_nonzero == 0 )); then
        # Genuinely zero history — show a flat ground line of dim ▁ so
        # the user can tell the sparkline area exists but is silent.
        for v in "${vals[@]}"; do out+="${SPARK_CHARS[0]}"; done
        printf '%s' "$out"; return
    fi
    local range=$((max - min))
    (( range == 0 )) && range=1
    for v in "${vals[@]}"; do
        local i; i=${v%.*}; i=${i:-0}
        if (( i == 0 )); then
            out+=" "
        else
            local idx=$(( (i - min) * 6 / range ))
            (( idx < 0 )) && idx=0; (( idx > 6 )) && idx=6
            out+="${SPARK_CHARS[$idx]}"
        fi
    done
    printf '%s' "$out"
}

# ─── Time format helpers ──────────────────────────────────────────────────
fmt_uptime() {
    local s=$1 h m
    h=$((s/3600)); m=$(((s%3600)/60)); s=$((s%60))
    if (( h > 0 )); then printf '%dh %02dm' "$h" "$m"
    elif (( m > 0 )); then printf '%dm %02ds' "$m" "$s"
    else printf '%ds' "$s"; fi
}

# ─── Cell builders ────────────────────────────────────────────────────────
cell_kv() { printf '%-*s %s' "$1" "$2" "$3"; }

# Build the TOTP refresh progress bar — 10-char filled-block bar showing
# elapsed fraction of the current TOTP step. Filled chars are dim-cyan,
# empty chars are dim, with the seconds counter on the right.
build_totp_bar() {
    local now=$(date +%s)
    local elapsed=$(( now % TOTP_PERIOD ))
    local remaining=$(( TOTP_PERIOD - elapsed ))
    local bar_w=12
    local fill=$(( elapsed * bar_w / TOTP_PERIOD ))
    local empty=$(( bar_w - fill ))
    local color="$FG_CYA"
    # Tint orange when we're inside the refresh-margin window (about to roll).
    (( remaining <= REFRESH_MARGIN )) && color="$FG_YEL"
    local f e
    f=$(hr "$fill" "█")
    e=$(hr "$empty" "░")
    printf '%s%s%s%s%s%s   %s%2ds%s' "$color" "$f" "$R" "$D" "$e" "$R" "$D" "$remaining" "$R"
}

# Service is split into two quarter-columns inside its half-width box:
#   left  — runtime: container + uptime, profile, listen port
#   right — manager: auth-manager process, cron auto-startup
build_service_rows() {
    local lw=10
    local container auth_mgr cron container_since
    container=$(s_get container 'unknown')
    auth_mgr=$(s_get auth_mgr 'unknown')
    cron=$(s_get cron 'unknown')
    container_since=$(s_get container_since '')

    SERVICE_LEFT_ROWS=()
    SERVICE_RIGHT_ROWS=()

    # Left: container status (uptime inline in dim parens), profile, listen.
    local cstate
    case "$container" in
        up)
            local uptime_text=""
            if [ -n "$container_since" ]; then
                local age=$(( $(date +%s) - container_since ))
                uptime_text="  ${D}($(fmt_uptime $age))$R"
            fi
            cstate="$(sw ok Running)$uptime_text" ;;
        down) cstate="$(sw fail Stopped)" ;;
        *)    cstate="$D— probing —$R" ;;
    esac
    SERVICE_LEFT_ROWS+=("$(cell_kv $lw 'Container' "$cstate")")
    SERVICE_LEFT_ROWS+=("$(cell_kv $lw 'Profile' "$FG_CYA$PROFILE$R")")
    SERVICE_LEFT_ROWS+=("$(cell_kv $lw 'Listen' "$FG_CYA:${LOCAL_PORT}$R")")

    # Right: auth-manager + cron auto-startup.
    case "$auth_mgr" in
        running:*) SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auth mgr' "$(sw ok Running)   ${D}PID ${auth_mgr#running:}$R")") ;;
        stopped)   SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auth mgr' "$(sw fail Stopped)")") ;;
        *)         SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auth mgr' "$D—$R")") ;;
    esac
    case "$cron" in
        enabled)  SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auto-start' "$(sw ok Enabled)")") ;;
        disabled) SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auto-start' "${D}Disabled$R")") ;;
        *)        SERVICE_RIGHT_ROWS+=("$(cell_kv $lw 'Auto-start' "$D—$R")") ;;
    esac
}

# Authentication is split into two quarter-columns inside its half-width box:
#   left  — credentials: user, last refresh, static password size
#   right — TOTP: live progress bar, secret size, refresh margin
build_auth_rows() {
    local lw=12
    local last_refresh_epoch
    last_refresh_epoch=$(s_get last_refresh_epoch '')

    AUTH_LEFT_ROWS=()
    AUTH_RIGHT_ROWS=()

    AUTH_LEFT_ROWS+=("$(cell_kv $lw 'User' "$FG_CYA$AUTH_USER$R")")
    if [ -n "$last_refresh_epoch" ]; then
        local age=$(( $(date +%s) - last_refresh_epoch ))
        local age_color="$D"
        (( age > TOTP_PERIOD * 2 )) && age_color="$FG_YEL"
        AUTH_LEFT_ROWS+=("$(cell_kv $lw 'Last refresh' "${age_color}$(fmt_uptime $age) ago$R")")
    else
        AUTH_LEFT_ROWS+=("$(cell_kv $lw 'Last refresh' "$D—$R")")
    fi
    if [ -n "$AUTH_TOTP_SECRET" ]; then
        AUTH_LEFT_ROWS+=("$(cell_kv $lw 'Static pwd' "${D}${#AUTH_PASSWORD} chars$R")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw 'TOTP refresh' "$(build_totp_bar)")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw 'TOTP secret' "${D}${#AUTH_TOTP_SECRET} chars$R")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw 'Margin' "${D}${REFRESH_MARGIN}s pre-roll$R")")
    else
        # Token mode: no TOTP. The 'Static pwd' is the access token itself.
        AUTH_LEFT_ROWS+=("$(cell_kv $lw 'Token' "${D}${#AUTH_PASSWORD} chars$R")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw 'Auth mode' "${FG_YEL}static token$R")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw 'Refresh' "${D}manual via 'proxy token NEW'$R")")
        AUTH_RIGHT_ROWS+=("$(cell_kv $lw '' "")")
    fi
}

# Append a per-category rule panel (header + sorted rule lines) to the
# named array. Used by both Network columns. Each rule line is "count rule"
# from $STATE_DIR/$rules_file; zero-hit rules are dimmed.
_append_rule_panel() {
    local arr_name=$1 title=$2 color=$3 rules_file=$4 list_count=$5 last_age=$6 max_rules=$7
    local file="$STATE_DIR/$rules_file"
    local age_tag=""
    [ -n "$last_age" ] && [ "$last_age" != "—" ] && age_tag="   ${D}(edited ${last_age} ago)$R"
    local noun="entries"
    [ "$list_count" = "1" ] && noun="entry"
    local header
    header=$(printf '%s%s%s %s· %s %s%s%s' \
        "$B$color" "$title" "$R" "$D" "$list_count" "$noun" "$R" "$age_tag")
    eval "$arr_name+=(\"\$header\")"

    if [ ! -f "$file" ] || [ ! -s "$file" ]; then
        eval "$arr_name+=(\"   \${D}(empty list)\$R\")"
        eval "$arr_name+=(\"\")"
        return
    fi
    local n=0 line row
    while IFS=$'\t' read -r count rule; do
        (( n >= max_rules )) && break
        local r="$rule"
        [ "${#r}" -gt 38 ] && r="${r:0:37}…"
        if [ "$count" = "0" ]; then
            row=$(printf '  %s%6s  %s%s' "$D" "$count" "$r" "$R")
        else
            row=$(printf '  %s%6s%s  %s' "$color" "$count" "$R" "$r")
        fi
        eval "$arr_name+=(\"\$row\")"
        ((n++))
    done < "$file"
    eval "$arr_name+=(\"\")"   # spacer between panels
}

# Network LEFT column: connectivity (Upstream/VPN with the URL inline) +
# the Upstream and Services rule panels. The Lists summary row is gone —
# the per-category panels make it redundant.
build_network_rows() {
    local lw=10
    local upstream_tcp vpn
    upstream_tcp=$(s_get upstream_tcp 'unknown')
    vpn=$(s_get vpn 'unknown')

    NET_ROWS=()
    case "$upstream_tcp" in
        ok)   NET_ROWS+=("$(cell_kv $lw 'Upstream' "$(sw ok Reachable)   ${D}${UPSTREAM_HOST}:${UPSTREAM_PORT}$R")") ;;
        fail) NET_ROWS+=("$(cell_kv $lw 'Upstream' "$(sw fail Unreachable) ${D}${UPSTREAM_HOST}:${UPSTREAM_PORT}$R")") ;;
        *)    NET_ROWS+=("$(cell_kv $lw 'Upstream' "$D— ${UPSTREAM_HOST}:${UPSTREAM_PORT}$R")") ;;
    esac
    case "$vpn" in
        up)   NET_ROWS+=("$(cell_kv $lw 'VPN' "$(sw ok Connected)   ${D}(advisory)$R")") ;;
        down) NET_ROWS+=("$(cell_kv $lw 'VPN' "${FG_YEL}● Not connected$R   ${D}(advisory)$R")") ;;
        *)    NET_ROWS+=("$(cell_kv $lw 'VPN' "$D—$R")") ;;
    esac
    NET_ROWS+=("")
    _append_rule_panel NET_ROWS "Upstream" "$FG_CYA" rules_upstream \
        "$(s_get routing_upstream 0)" "$(s_get routing_age_upstream '—')" 20
    _append_rule_panel NET_ROWS "Services" "$FG_MAG" rules_service \
        "$(s_get routing_services 0)" "$(s_get routing_age_services '—')" 20
}

# Network RIGHT column: just the Bypass rule panel (it's the longest list,
# so it gets its own column).
build_network_right_rows() {
    NET_RIGHT_ROWS=()
    _append_rule_panel NET_RIGHT_ROWS "Bypass" "$FG_GRN" rules_bypass \
        "$(s_get routing_bypass 0)" "$(s_get routing_age_bypass '—')" 20
}

build_probe_row() {
    local label=$1 val=$2 hist_key=$3 target=$4 left_w=$5 spark_w=$6
    local target_w=24

    local left
    case "$val" in
        ok:*)
            local rest="${val#ok:}"
            local ms="${rest%%:*}"
            local code="${rest##*:}"
            left=$(printf '%-9s %s%-*s%s  %s%6s ms%s  %s%s%s' \
                "$label" "$D" "$target_w" "$target" "$R" \
                "$FG_GRN" "$ms" "$R" \
                "$D" "$code" "$R") ;;
        fail:*)
            local code="${val#fail:}"
            left=$(printf '%-9s %s%-*s%s  %sFAIL %s%s' \
                "$label" "$D" "$target_w" "$target" "$R" \
                "$FG_RED" "${code:-—}" "$R") ;;
        fail)
            left=$(printf '%-9s %s%-*s%s  %sFAIL%s' \
                "$label" "$D" "$target_w" "$target" "$R" "$FG_RED" "$R") ;;
        skip)
            left=$(printf '%-9s %s(not configured)%s' "$label" "$D" "$R") ;;
        *)
            left=$(printf '%-9s %s%-*s%s  %s—%s' \
                "$label" "$D" "$target_w" "$target" "$R" "$D" "$R") ;;
    esac
    left=$(pad_r "$left_w" "$left")

    local spark; spark=$(sparkline "$hist_key")
    local spark_v; spark_v=$(vlen "$spark")
    if (( spark_v < spark_w )); then
        spark=$(printf '%*s%s' $((spark_w - spark_v)) '' "$spark")
    elif (( spark_v > spark_w )); then
        local plain="${spark//$'\e['*([0-9;])[a-zA-Z]/}"
        spark="${plain: -$spark_w}"
    fi

    printf '%s    %s%s%s' "$left" "$FG_CYA" "$spark" "$R"
}

# Build a top-host table row. Uses the same left/spark layout as the latency
# probes so widths line up vertically, but the right side shows the count
# split (direct / parent / other) instead of a sparkline.
build_top_host_row() {
    local count=$1 direct=$2 parent=$3 other=$4 host=$5 buckets_csv=$6
    local left_w=$7 spark_w=$8

    # Cap host length so it doesn't blow past left_w.
    local host_w=$((left_w - 14))
    (( host_w < 16 )) && host_w=16
    [ "${#host}" -gt "$host_w" ] && host="${host:0:$((host_w-1))}…"

    local left
    left=$(printf '%5d %s%-*s%s' \
        "$count" "$D" "$host_w" "$host" "$R")
    left=$(pad_r "$left_w" "$left")

    # Tally with exact direct/parent split. %-5d so up to 99999 aligns
    # cleanly column-wise across rows; bar takes the remaining spark_w.
    local tally
    tally=$(printf '%sd:%s%-5d %sp:%s%-5d' "$D" "$R" "$direct" "$D" "$R" "$parent")
    local tally_v; tally_v=$(vlen "$tally")
    local bar_w=$((spark_w - tally_v - 1))
    (( bar_w < 4 )) && bar_w=4

    # Color the row by the dominant routing class. Colors match the per-list
    # panels in the Network section so the same meaning carries across:
    #   green = host's traffic went DIRECT (bypassed upstream)
    #   cyan  = host's traffic went via the upstream PARENT proxy
    #   red   = failures (HIER_NONE / 503 / etc.) dominate
    local color="$D"
    if (( direct > parent && direct > other )); then color="$FG_GRN"
    elif (( parent > direct && parent > other )); then color="$FG_CYA"
    elif (( other > 0 ));                        then color="$FG_RED"
    fi

    # Time-series sparkline of this host's traffic over the last 24h. Uses
    # the same downsampling+blank-zero logic as the global rate sparkline,
    # so quiet hours render as actual blank space instead of misleading
    # low-block walls. Buckets are 24min each (60 buckets across 24h).
    local spark; spark=$(time_sparkline "$buckets_csv" "$bar_w")

    printf '%s    %s%s%s %s' "$left" "$color" "$spark" "$R" "$tally"
}

# Render a time-series sparkline from a CSV of bucket counts. Same semantics
# as sparkline() but operates on inline data instead of a hist file.
time_sparkline() {
    local csv=$1 target_w=$2
    local IFS=','; local -a vals; vals=($csv); IFS=$' \t\n'
    local n=${#vals[@]}
    [ "$n" -eq 0 ] && return

    # Downsample if more buckets than target columns.
    if (( n > target_w )); then
        local ds; ds=$(printf '%s\n' "${vals[@]}" | awk -v w="$target_w" '
            { v[NR] = $1 + 0 }
            END {
                if (NR == 0) exit
                for (i = 0; i < w; i++) {
                    s = int(i * NR / w) + 1
                    e = int((i+1) * NR / w)
                    if (e < s) e = s
                    sum = 0; cnt = 0
                    for (j = s; j <= e; j++) { sum += v[j]; cnt++ }
                    printf "%d\n", (cnt > 0) ? int(sum/cnt) : 0
                }
            }')
        IFS=$'\n'; vals=($ds); IFS=$' \t\n'
        n=${#vals[@]}
    fi

    local min max v out="" any_nz=0
    min=999999; max=0
    for v in "${vals[@]}"; do
        local i=${v%.*}; i=${i:-0}
        (( i == 0 )) && continue
        any_nz=1
        (( i < min )) && min=$i
        (( i > max )) && max=$i
    done
    if (( any_nz == 0 )); then
        # All buckets empty for this host — render blanks. The user should see
        # nothing where there's nothing.
        for v in "${vals[@]}"; do out+=" "; done
        printf '%s' "$out"; return
    fi
    local range=$((max - min))
    (( range == 0 )) && range=1
    for v in "${vals[@]}"; do
        local i=${v%.*}; i=${i:-0}
        if (( i == 0 )); then
            out+=" "
        else
            local idx=$(( (i - min) * 6 / range ))
            (( idx < 0 )) && idx=0; (( idx > 6 )) && idx=6
            out+="${SPARK_CHARS[$idx]}"
        fi
    done

    # Right-pad to target_w if downsampling produced fewer chars.
    local v_now; v_now=$(vlen "$out")
    if (( v_now < target_w )); then
        out=$(printf '%*s%s' $((target_w - v_now)) '' "$out")
    fi
    printf '%s' "$out"
}

# Build the rate row. The 1440-sample history (= 24h at 1-min resolution)
# is bucket-averaged into spark_w columns by the sparkline helper so the
# whole day fits whatever width the layout gives us.
build_rate_row() {
    local left_w=$1 spark_w=$2
    local rate total_24h
    rate=$(s_get access_rate '0')
    total_24h=$(s_get total_24h '0')

    local left
    left=$(printf '%-9s %s%-*s%s  %s%4s req/min%s  %s%s req/24h%s' \
        "rate" "$D" 24 "(last min, 24h hist)" "$R" \
        "$FG_CYA" "$rate" "$R" \
        "$D" "$total_24h" "$R")
    left=$(pad_r "$left_w" "$left")

    local spark; spark=$(sparkline access_rate "$spark_w")
    local spark_v; spark_v=$(vlen "$spark")
    if (( spark_v < spark_w )); then
        spark=$(printf '%*s%s' $((spark_w - spark_v)) '' "$spark")
    elif (( spark_v > spark_w )); then
        local plain="${spark//$'\e['*([0-9;])[a-zA-Z]/}"
        spark="${plain: -$spark_w}"
    fi
    printf '%s    %s%s%s' "$left" "$FG_CYA" "$spark" "$R"
}

build_log_line() {
    local line=$1
    if [[ "$line" == *"[PROXY]"* ]]; then
        local ts="${line:0:19}" msg="${line#*\[PROXY\] }"
        local lower="${msg,,}" color="$D"
        case "$lower" in
            *error*|*fail*)            color="$FG_RED" ;;
            *refreshed*|*started*)     color="$FG_GRN" ;;
            *stopped*|*stopping*)      color="$FG_YEL" ;;
        esac
        printf '%s%s%s  %s%s%s' "$D" "$ts" "$R" "$color" "$msg" "$R"
    else
        printf '                     %s%s%s' "$D" "$line" "$R"
    fi
}

# ─── Frame render ─────────────────────────────────────────────────────────
render() {
    ((RENDER_FRAME++))
    if (( NEED_REPAINT == 1 )); then
        printf '%s' "$CLR_SCR"
        NEED_REPAINT=0
    fi

    local clk pause_lbl
    clk=$(s_get clock '--:--:--')
    (( PAUSED == 1 )) && pause_lbl="${FG_YEL}[PAUSED]${R}" || pause_lbl=""

    build_service_rows
    build_auth_rows
    build_network_rows
    build_network_right_rows

    # Disconnect-alarm banner.
    local alarm_lbl=""
    local alarm_end; alarm_end=$(s_get alarm_until_us '')
    if [ -n "$alarm_end" ]; then
        local _now_us=${EPOCHREALTIME/./}
        local remain_us=$((alarm_end - _now_us))
        if (( remain_us > 0 )); then
            local remain_s=$((remain_us / 1000000 + 1))
            local _color
            if (( _now_us / 500000 % 2 == 0 )); then _color="$FG_PULSE_A"
            else                                     _color="$FG_PULSE_B"
            fi
            local muted_tag=""
            [ -f "$STATE_DIR/muted" ] && muted_tag="$D [MUTED]$R"
            alarm_lbl=$(printf '%s 🚨 CONTAINER DOWN %ss%s%s' "$_color" "$remain_s" "$R" "$muted_tag")
        fi
    fi

    # Geometry
    local two_col=0; (( COLS >= 100 )) && two_col=1
    local left_w right_w
    if (( two_col == 1 )); then
        left_w=$((COLS / 2))
        right_w=$((COLS - left_w))
    else
        left_w=$COLS; right_w=0
    fi

    # Service + Auth boxes each have an internal quarter-column split.
    # Section height = max of: serviceL, serviceR, authL, authR.
    local s_l=${#SERVICE_LEFT_ROWS[@]} s_r=${#SERVICE_RIGHT_ROWS[@]}
    local a_l=${#AUTH_LEFT_ROWS[@]}    a_r=${#AUTH_RIGHT_ROWS[@]}
    local serv_n=$(( s_l > s_r ? s_l : s_r ))
    local auth_n=$(( a_l > a_r ? a_l : a_r ))
    local top_n
    if (( two_col == 1 )); then
        top_n=$(( serv_n > auth_n ? serv_n : auth_n ))
    else
        # Stacked: serviceL + serviceR + authL + authR + 3 separators
        top_n=$(( s_l + s_r + a_l + a_r + 3 ))
    fi
    # Network section height = max(left_rows, right_rows) when two-column,
    # else stacked. Right column has per-category panels which dominate.
    local net_left=${#NET_ROWS[@]} net_right=${#NET_RIGHT_ROWS[@]}
    local net_n
    if (( two_col == 1 )); then
        net_n=$(( net_left > net_right ? net_left : net_right ))
    else
        net_n=$(( net_left + 1 + net_right ))
    fi
    local hdr_h=2 top_h=$((top_n + 2)) net_h=$((net_n + 2)) probes_h=5
    local keybar_h=1
    local log_h=$((LINES - hdr_h - top_h - net_h - probes_h - keybar_h))
    (( log_h < 3 )) && log_h=3

    # 1. Header
    move 1 1
    printf '%s%sproxy top%s   %sprofile:%s %s   %sclock:%s %s   %s%s%s' \
        "$B" "$FG_MAG" "$R" "$D" "$R" "$PROFILE" "$D" "$R" "$clk" \
        "$pause_lbl" "$alarm_lbl" "$CLR_EOL"
    move 2 1
    printf '%s%s%s%s' "$D" "$(hr "$COLS")" "$R" "$CLR_EOL"

    # 2. Service | Auth (two boxes side-by-side, each internally split into
    # quarter columns: Service = runtime|manager, Auth = creds|TOTP).
    local row_y=3

    # Combine left + right quarters of one half-width box into one row.
    # Inner = box_w - 4 (│+space+space+│); divider " │ " takes 3.
    quarter_combine() {
        local box_w=$1 left=$2 right=$3
        local inner=$((box_w - 4))
        local q=$(( (inner - 3) / 2 ))
        local lp; lp=$(pad_r "$q" "$left")
        printf '%s %s│%s %s' "$lp" "$D" "$R" "$right"
    }

    if (( two_col == 1 )); then
        move $row_y 1; printf '%s%s%s' "$(box_top 'Service' "$left_w")" "$(box_top 'Authentication' "$right_w")" "$CLR_EOL"
        ((row_y++))
        local i
        for ((i=0; i<top_n; i++)); do
            move $row_y 1
            local s_row a_row
            s_row=$(quarter_combine "$left_w"  "${SERVICE_LEFT_ROWS[i]:-}" "${SERVICE_RIGHT_ROWS[i]:-}")
            a_row=$(quarter_combine "$right_w" "${AUTH_LEFT_ROWS[i]:-}"    "${AUTH_RIGHT_ROWS[i]:-}")
            printf '%s%s%s' \
                "$(box_row "$left_w"  "$s_row")" \
                "$(box_row "$right_w" "$a_row")" \
                "$CLR_EOL"
            ((row_y++))
        done
        move $row_y 1; printf '%s%s%s' "$(box_bot "$left_w")" "$(box_bot "$right_w")" "$CLR_EOL"
        ((row_y++))
    else
        # Single-column fallback: just stack everything (no internal split).
        move $row_y 1; printf '%s%s' "$(box_top 'Service' "$COLS")" "$CLR_EOL"; ((row_y++))
        local r
        for r in "${SERVICE_LEFT_ROWS[@]}";  do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        for r in "${SERVICE_RIGHT_ROWS[@]}"; do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        move $row_y 1; printf '%s%s%s' "$D├$(hr $((COLS - 2)))┤$R" "" "$CLR_EOL"; ((row_y++))
        for r in "${AUTH_LEFT_ROWS[@]}";   do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        for r in "${AUTH_RIGHT_ROWS[@]}";  do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))
    fi
    unset -f quarter_combine

    # 3. Network (full width box; internally two-column when wide enough)
    move $row_y 1; printf '%s%s' "$(box_top 'Network' "$COLS")" "$CLR_EOL"; ((row_y++))
    if (( two_col == 1 )); then
        local inner=$((COLS - 4))
        local lhalf=$(( (inner - 3) / 2 ))   # 3 = " │ "
        local rhalf=$(( inner - lhalf - 3 ))
        local i
        for ((i=0; i<net_n; i++)); do
            local lrow="${NET_ROWS[i]:-}"
            local rrow="${NET_RIGHT_ROWS[i]:-}"
            local lv; lv=$(vlen "$lrow")
            (( lv > lhalf )) && lrow=$(trunc_v "$lhalf" "$lrow")
            local rv; rv=$(vlen "$rrow")
            (( rv > rhalf )) && rrow=$(trunc_v "$rhalf" "$rrow")
            local combined; combined=$(printf '%s %s│%s %s' \
                "$(pad_r "$lhalf" "$lrow")" "$D" "$R" "$rrow")
            move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$combined")" "$CLR_EOL"
            ((row_y++))
        done
    else
        for r in "${NET_ROWS[@]}";       do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        move $row_y 1; printf '%s%s%s' "$D├$(hr $((COLS - 2)))┤$R" "" "$CLR_EOL"; ((row_y++))
        for r in "${NET_RIGHT_ROWS[@]}"; do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
    fi
    move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))

    # 4. Probes (full width, sparklines aligned with right column above)
    local du uu pu
    du=$(s_get direct_url '—'); uu=$(s_get upstream_url '—'); pu=$(s_get production_url '—')
    local probe_left_w probe_spark_w
    if (( two_col == 1 )); then
        probe_left_w=$((left_w - 4))
        probe_spark_w=$((right_w - 4))
    else
        probe_left_w=$(((COLS - 4) / 2 - 2))
        probe_spark_w=$((COLS - 4 - probe_left_w - 4))
    fi
    (( probe_spark_w < 8 )) && probe_spark_w=8

    move $row_y 1; printf '%s%s' "$(box_top 'Probes' "$COLS")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_probe_row 'direct'     "$du" url_direct     "$TEST_DIRECT_URL"   "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_probe_row 'upstream'   "$uu" url_upstream   "${TEST_UPSTREAM_URL:-(not set)}"   "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_probe_row 'production' "$pu" url_production "${TEST_PRODUCTION_URL:-(not set)}" "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))

    # 5. Traffic — live request rate + top destinations from access.log.
    # Hidden when too narrow / no data so we don't waste vertical space.
    local top_hosts; top_hosts=$(s_get top_hosts '')
    local n_hosts=0
    [ -n "$top_hosts" ] && n_hosts=$(grep -c . <<< "$top_hosts")
    # Cap visible host rows to whatever's left after log gets a 5-row minimum.
    local max_hosts=8
    local traffic_h=$((3 + n_hosts))                 # top + rate + bot + N hosts
    (( n_hosts > max_hosts )) && { traffic_h=$((3 + max_hosts)); n_hosts=$max_hosts; }

    if (( n_hosts > 0 )); then
        move $row_y 1; printf '%s%s' "$(box_top 'Traffic' "$COLS")" "$CLR_EOL"; ((row_y++))
        move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_rate_row "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
        local i=0
        while IFS=$'\t' read -r count direct parent other host buckets_csv; do
            (( i >= max_hosts )) && break
            move $row_y 1
            printf '%s%s' "$(box_row "$COLS" "$(build_top_host_row "$count" "$direct" "$parent" "$other" "$host" "$buckets_csv" "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"
            ((row_y++)); ((i++))
        done <<< "$top_hosts"
        move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))
        # Subtract the consumed rows from log_h.
        log_h=$((log_h - traffic_h))
        (( log_h < 3 )) && log_h=3
    fi

    # 6. Log (bottom-anchored)
    if (( SHOW_LOG == 1 )); then
        move $row_y 1; printf '%s%s' "$(box_top 'Log' "$COLS")" "$CLR_EOL"; ((row_y++))
        local log; log=$(s_get log '')
        local -a lines=()
        if [ -n "$log" ]; then mapfile -t lines <<< "$log"; fi
        local visible=$((log_h - 2))
        local start=0; (( ${#lines[@]} > visible )) && start=$(( ${#lines[@]} - visible ))
        local i
        for ((i=0; i<visible; i++)); do
            move $row_y 1
            local idx=$((start + i))
            if (( idx < ${#lines[@]} )); then
                printf '%s%s' "$(box_row "$COLS" "$(build_log_line "${lines[idx]}")")" "$CLR_EOL"
            else
                printf '%s%s' "$(box_row "$COLS" "")" "$CLR_EOL"
            fi
            ((row_y++))
        done
        move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))
    fi

    # 6. Keybar
    move $LINES 1
    local kb=""
    kb+="$B$FG_BLU q $R${D}quit$R  "
    kb+="$B$FG_BLU r $R${D}refresh$R  "
    kb+="$B$FG_BLU space $R${D}pause$R  "
    kb+="$B$FG_BLU l $R${D}log$R  "
    kb+="$B$FG_BLU u $R${D}up$R  "
    kb+="$B$FG_BLU d $R${D}down$R  "
    kb+="$B$FG_BLU t $R${D}refresh-auth$R  "
    kb+="$B$FG_BLU m $R${D}mute$R  "
    kb+="$B$FG_BLU ? $R${D}help$R"
    printf '%s%s' "$kb" "$CLR_EOL"

    # 7. Help overlay
    if (( SHOW_HELP == 1 )); then
        local hy=$((LINES / 2 - 5))
        (( hy < 3 )) && hy=3
        local hx=$((COLS / 2 - 26))
        (( hx < 1 )) && hx=1
        local helps=(
            "q / Esc       quit"
            "r             refresh now (wake all probes)"
            "space         pause / resume probes"
            "l             toggle log pane"
            "u             start  proxy + auth manager"
            "d             stop   proxy + auth manager"
            "t             force a one-shot auth refresh"
            "m             mute disconnect alarm beep"
            "? / h         toggle this help"
        )
        move $hy $hx; printf '%s' "$(box_top 'Help' 54)"
        local i
        for ((i=0; i<${#helps[@]}; i++)); do
            move $((hy + 1 + i)) $hx
            printf '%s' "$(box_row 54 "${helps[i]}")"
        done
        move $((hy + 1 + ${#helps[@]})) $hx
        printf '%s' "$(box_bot 54)"
    fi
}

# ─── Confirm (footer prompt) ──────────────────────────────────────────────
confirm() {
    local msg="$1" key
    move "$LINES" 1
    printf '%s%s %s [y/N]%s ' "$B$FG_YEL" "$msg" "$R" "$CLR_EOL"
    IFS= read -rsn1 key
    [[ "$key" == "y" || "$key" == "Y" ]]
}

# ─── Run a manager command outside alt-screen ─────────────────────────────
run_managed() {
    printf '%s%s%s%s' "$WRAP_ON" "$CUR_SHOW" "$ALT_OFF" "$R"
    "$SCRIPT_DIR/manager.sh" "$@"
    printf '\n%spress any key to return…%s' "$D" "$R"
    IFS= read -rsn1 _
    printf '%s%s%s' "$ALT_ON" "$CUR_HIDE" "$WRAP_OFF"
    NEED_REPAINT=1
    wake_probes
}

# ─── Cleanup ──────────────────────────────────────────────────────────────
cleanup() {
    stop_probes
    rm -rf "$STATE_DIR"
    printf '%s%s%s' "$WRAP_ON" "$CUR_SHOW" "$ALT_OFF"
    stty echo 2>/dev/null
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# ─── Main ─────────────────────────────────────────────────────────────────
main() {
    if [ ! -t 1 ]; then
        echo "proxy top requires a TTY. Use 'proxy status' for one-shot output." >&2
        exit 1
    fi

    printf '%s%s%s%s' "$ALT_ON" "$CUR_HIDE" "$WRAP_OFF" "$CLR_SCR"
    stty -echo 2>/dev/null

    start_probes
    sleep 0.05
    wake_probes

    while true; do
        render
        local key=""
        IFS= read -rsn1 -t 0.1 key
        case "$key" in
            q|Q) break ;;
            $'\e')
                local rest=""; IFS= read -rsn2 -t 0.01 rest
                [ -z "$rest" ] && break ;;
            r|R) wake_probes ;;
            ' ')
                if (( PAUSED == 0 )); then
                    PAUSED=1; touch "$STATE_DIR/paused"
                else
                    PAUSED=0; rm -f "$STATE_DIR/paused"; wake_probes
                fi ;;
            l|L) SHOW_LOG=$((1 - SHOW_LOG)); NEED_REPAINT=1 ;;
            m|M)
                [ -f "$STATE_DIR/alarm_until_us" ] && touch "$STATE_DIR/muted" ;;
            u|U)
                if confirm "Start proxy container + auth manager?"; then
                    run_managed up
                fi
                NEED_REPAINT=1 ;;
            d|D)
                if confirm "Stop proxy container + auth manager?"; then
                    run_managed down
                fi
                NEED_REPAINT=1 ;;
            t|T)
                if confirm "Force an immediate auth refresh now?"; then
                    run_managed update
                fi
                NEED_REPAINT=1 ;;
            '?'|h|H) SHOW_HELP=$((1 - SHOW_HELP)); NEED_REPAINT=1 ;;
        esac
    done
}

main "$@"
