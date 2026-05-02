#!/bin/bash
# Probe library — sourced by both manager.sh (which runs the probes as
# part of the long-lived daemon) and top.sh (which reads the resulting
# state files for display).
#
# Probes write to $STATE_DIR (defined in config.sh — a stable path
# shared between the writer and reader, NOT the per-run mktemp dir we
# used to allocate inside top.sh). Top doesn't start probes anymore;
# the daemon does. That way history persists across `proxy top`
# invocations and traffic data is harvested even when top isn't open.

# ─── State helpers (used by writer + reader) ─────────────────────────────
s_set() { printf '%s' "$2" > "$STATE_DIR/$1.tmp" && mv "$STATE_DIR/$1.tmp" "$STATE_DIR/$1"; }
s_get() { [ -f "$STATE_DIR/$1" ] && cat "$STATE_DIR/$1" || printf '%s' "${2:-}"; }
s_paused() { [ -f "$STATE_DIR/paused" ]; }

# Append a numeric sample to a circular history (default 256 samples).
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
    # fires a one-shot desktop notification (cmux/iTerm2/urxvt). When run
    # inside the headless daemon there's no /dev/tty, so the notify printf
    # silently fails — that's fine, top still shows the visual banner.
    local prev; prev=$(s_get container '')
    if [[ "$prev" == "up" && "$new_state" != "up" ]]; then
        local until_us=$(( ${EPOCHREALTIME/./} + 60000000 ))
        s_set alarm_until_us "$until_us"
        s_set alarm_message "CONTAINER DOWN"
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
    # Track last successful auth refresh from the manager log.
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
    local new_state="down"
    if command -v tailscale >/dev/null 2>&1; then
        local exit_id
        exit_id=$(sudo -n tailscale status --json 2>/dev/null \
                  | yq -p json -r '.ExitNodeStatus.ID // ""' 2>/dev/null)
        [ -n "$exit_id" ] && new_state="up"
    fi
    if [ "$new_state" = "down" ] && ip route 2>/dev/null | grep -q ' dev tun'; then
        new_state="up"
    fi

    # Alarm on VPN drop. Bypass-list internal hosts and upstream-routed
    # traffic both depend on VPN reachability, so a drop is a real
    # outage from the proxy user's perspective. Same 60s alarm window
    # + OSC notification pattern as the container probe.
    local prev; prev=$(s_get vpn '')
    if [[ "$prev" == "up" && "$new_state" != "up" ]]; then
        local until_us=$(( ${EPOCHREALTIME/./} + 60000000 ))
        s_set alarm_until_us "$until_us"
        s_set alarm_message "VPN DISCONNECTED"
        rm -f "$STATE_DIR/muted"
        {
            printf '\033]9;VPN disconnected\a'
            printf '\033]777;notify;VPN disconnected;Internal hosts and upstream proxy are unreachable\a'
        } > /dev/tty 2>/dev/null
    fi
    s_set vpn "$new_state"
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

# Live access-log analyzer. Heavy (~600ms full-scan) but runs at 60s
# cadence. See top.sh for the original detailed comment block; this is
# a verbatim move into the shared library.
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

    local rate
    rate=$(awk -v cut=$((now - 60)) '$1 + 0 >= cut' "$raw" | wc -l)
    s_set access_rate "$rate"

    if [ ! -f "$STATE_DIR/access_backfilled" ]; then
        awk -v now="$now" '
            BEGIN { for (i = 0; i < 1440; i++) bucket[i] = 0 }
            {
                age_min = int((now - $1) / 60)
                if (age_min >= 1 && age_min < 1440) bucket[1439 - age_min]++
            }
            END {
                for (i = 0; i < 1439; i++) print bucket[i]
            }
        ' "$raw" > "$STATE_DIR/access_rate.hist"
        echo "$rate" >> "$STATE_DIR/access_rate.hist"
        touch "$STATE_DIR/access_backfilled"
    else
        hist_push access_rate "$rate" 1440
    fi

    s_set total_24h "$(wc -l < "$raw")"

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

            # Field 4 is "cache_action/status_code" e.g. TCP_TUNNEL/200 or
            # TCP_TUNNEL/407 or TCP_DENIED/403. Strip the cache_action and
            # treat anything >= 400 as a failure regardless of hierarchy
            # (FIRSTUP_PARENT/407 is auth rejected by upstream — even though
            # the route was "parent", the request did NOT succeed).
            status = $4
            sub(/^[^\/]*\//, "", status)
            status_n = status + 0

            hier = $9
            sub(/\/.*$/, "", hier)

            is_failure = (status_n >= 400) || (hier ~ /HIER_NONE/)

            count[url]++
            if (is_failure) {
                other[url]++
            } else if (hier ~ /PARENT/) {
                parent[url]++
            } else if (hier ~ /DIRECT/) {
                direct[url]++
            } else {
                other[url]++
            }

            age = now_ts - ($1 + 0)
            if (age >= 0 && age < 86400) {
                b = 59 - int(age * 60 / 86400)
                if (b < 0) b = 0
                if (b > 59) b = 59
                hist[url SUBSEP b]++
                if (is_failure) {
                    fail_hist[url SUBSEP b]++
                }
            }

            r = rule_for(url, bx_exact, bx_wild); if (r != "") bx_hits[r]++
            r = rule_for(url, up_exact, up_wild); if (r != "") up_hits[r]++
            r = rule_for(url, sv_exact, sv_wild); if (r != "") sv_hits[r]++
        }
        END {
            for (h in count) {
                d = direct[h]+0; p = parent[h]+0; o = other[h]+0
                bs = ""; fs = ""
                for (b = 0; b < 60; b++) {
                    sep = (b == 0) ? "" : ","
                    bs = bs sep (hist[h SUBSEP b]+0)
                    fs = fs sep (fail_hist[h SUBSEP b]+0)
                }
                printf "%d\t%d\t%d\t%d\t%s\t%s\t%s\n", count[h], d, p, o, h, bs, fs > hosts_out
            }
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

    sort -t$'\t' -k1,1 -rn "$hosts_out" | head -10 > "$STATE_DIR/top_hosts.tmp"
    mv "$STATE_DIR/top_hosts.tmp" "$STATE_DIR/top_hosts"

    [ -f "$bx_rules_out" ] && sort -t$'\t' -k1,1 -rn "$bx_rules_out" | head -20 > "$STATE_DIR/rules_bypass"   || : > "$STATE_DIR/rules_bypass"
    [ -f "$up_rules_out" ] && sort -t$'\t' -k1,1 -rn "$up_rules_out" | head -20 > "$STATE_DIR/rules_upstream" || : > "$STATE_DIR/rules_upstream"
    [ -f "$sv_rules_out" ] && sort -t$'\t' -k1,1 -rn "$sv_rules_out" | head -20 > "$STATE_DIR/rules_service"  || : > "$STATE_DIR/rules_service"

    rm -f "$raw" "$hosts_out" "$bx_rules_out" "$up_rules_out" "$sv_rules_out"
}

probe_urls() {
    # --max-time bounds the WHOLE operation (TLS handshake, request, body).
    # --connect-timeout alone only bounds the TCP connect — a curl that
    # gets past connect but stalls mid-handshake hangs forever, blocks
    # `wait` below, and freezes every subsequent url sample.
    local direct_raw="$STATE_DIR/.url_direct.raw"
    local up_raw="$STATE_DIR/.url_up.raw"
    local prod_raw="$STATE_DIR/.url_prod.raw"
    rm -f "$direct_raw" "$up_raw" "$prod_raw"

    if [ -n "$TEST_DIRECT_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_DIRECT_URL" \
            --connect-timeout 4 --max-time 8 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$direct_raw" 2>/dev/null ) &
    fi
    if [ -n "$TEST_UPSTREAM_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_UPSTREAM_URL" \
            --connect-timeout 4 --max-time 8 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$up_raw" 2>/dev/null ) &
    fi
    if [ -n "$TEST_PRODUCTION_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -k -I "$TEST_PRODUCTION_URL" \
            --connect-timeout 4 --max-time 8 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$prod_raw" 2>/dev/null ) &
    fi
    wait

    parse_url_result direct     "$direct_raw" "$TEST_DIRECT_URL"
    parse_url_result upstream   "$up_raw"     "$TEST_UPSTREAM_URL"
    parse_url_result production "$prod_raw"   "$TEST_PRODUCTION_URL"
    rm -f "$direct_raw" "$up_raw" "$prod_raw"
}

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
        # Headless daemon has no /dev/tty so the BEL silently fails; the
        # visual alarm banner in top.sh still fires. When top is open in
        # an interactive shell, /dev/tty resolves there and the bell
        # reaches the user's terminal.
        [ -f "$STATE_DIR/muted" ] || printf '\a' > /dev/tty 2>/dev/null
    else
        rm -f "$STATE_DIR/alarm_until_us" "$STATE_DIR/muted" "$STATE_DIR/alarm_message"
    fi
}

# ─── Token introspection (only meaningful when token-fetch-cmd is set) ────
# Periodically calls an info endpoint (configured separately or derived
# from the fetch URL) to get the current token's expiry. The daemon also
# does the actual rotation in run_continuous; this probe is read-only —
# it just surfaces the metadata to the dashboard.
probe_token_info() {
    [ -z "$AUTH_TOKEN_FETCH_CMD" ] && return
    [ -z "$AUTH_SESSION_COOKIE" ] && return
    # Best-effort: derive an /info URL from the /generate URL by swapping
    # the last path segment. If user wants something different they can
    # set auth.token-info-cmd in the future.
    local info_url
    info_url=$(printf '%s' "$AUTH_TOKEN_FETCH_CMD" \
              | grep -oE 'https?://[^ ]+/secure_proxy/token/generate' \
              | head -1)
    info_url="${info_url%/generate}/info"
    [ -z "$info_url" ] && return

    local resp
    resp=$(PROXY_SESSION_COOKIE="$AUTH_SESSION_COOKIE" \
           curl -sf -H "Cookie: session=${AUTH_SESSION_COOKIE}" "$info_url" \
           --connect-timeout 5 2>/dev/null)
    [ -z "$resp" ] && { s_set token_status "fetch-failed"; return; }

    # /token/info shape: {"has_token":true,"token":{"token":"…","expires_at":"…","revoked":…}}
    local token expires_at revoked
    token=$(echo "$resp"      | yq -p json -r '.token.token // ""'      2>/dev/null)
    expires_at=$(echo "$resp" | yq -p json -r '.token.expires_at // ""' 2>/dev/null)
    revoked=$(echo "$resp"    | yq -p json -r '.token.revoked // false' 2>/dev/null)

    [ -n "$token" ] && s_set token_value "$token"
    if [ -n "$expires_at" ] && [ "$expires_at" != "null" ]; then
        local exp_epoch
        exp_epoch=$(date -d "$expires_at" +%s 2>/dev/null)
        [ -n "$exp_epoch" ] && s_set token_expires_epoch "$exp_epoch"
    fi
    [ "$revoked" = "true" ] && s_set token_status "revoked" || s_set token_status "ok"
}

# ─── Probe loop runner ────────────────────────────────────────────────────
# Each probe function is invoked at its target cadence, aligned to the
# wall-clock grid so multiple probes with the same period stay phase-
# locked regardless of how long their work takes. SIGUSR1 wakes a sleep
# early (used by `proxy top`'s 'r' key for force-refresh).
probe_loop() {
    # Close fd 200 (the daemon's flock fd) so this probe's children — and
    # in particular any orphaned `sleep` left behind by an aggressive
    # kill — don't keep the lock alive. flock is held per-open-file-
    # description; the lock releases only when EVERY inherited fd closes.
    # Without this, a single backgrounded sleep can prevent the next
    # daemon from starting (its flock -n fails) for the duration of the
    # sleep's natural lifetime.
    exec 200>&- 2>/dev/null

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

# Spawn all probes. Caller (manager.sh) is responsible for tracking the
# returned PIDs (in PROBE_PIDS array) and killing them on shutdown.
# Daemon's clock probe is omitted — that's a top-only display concern.
start_probes() {
    PROBE_PIDS=()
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
    if [ -n "$AUTH_TOKEN_FETCH_CMD" ]; then
        probe_loop probe_token_info 30  & PROBE_PIDS+=($!)
    fi
    # Persist PIDs so `proxy top` (a separate process) can SIGUSR1 them
    # for force-refresh.
    printf '%s\n' "${PROBE_PIDS[@]}" > "$STATE_DIR/probe_pids"
}

wake_probes() {
    [ -f "$STATE_DIR/probe_pids" ] || return
    local pid
    while IFS= read -r pid; do
        [ -n "$pid" ] && kill -USR1 "$pid" 2>/dev/null
    done < "$STATE_DIR/probe_pids"
}

stop_probes() {
    local pid
    if [ ${#PROBE_PIDS[@]} -gt 0 ]; then
        for pid in "${PROBE_PIDS[@]}"; do kill "$pid" 2>/dev/null; done
        wait 2>/dev/null
        PROBE_PIDS=()
    elif [ -f "$STATE_DIR/probe_pids" ]; then
        while IFS= read -r pid; do
            [ -n "$pid" ] && kill "$pid" 2>/dev/null
        done < "$STATE_DIR/probe_pids"
    fi
    rm -f "$STATE_DIR/probe_pids"
}
