#!/bin/bash
# Proxy Manager — auth refresher, container control, status, tests.
#
# Refreshes the upstream proxy's per-request password (static + TOTP) just
# before each TOTP rollover, re-renders squid.conf from the template, and
# restarts the local Squid container so the new credentials take effect.

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
source "$SCRIPT_DIR/config.sh"
source "$SCRIPT_DIR/probes.sh"

log_message() {
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "$(date +'%Y-%m-%d %H:%M:%S') [PROXY] $1" >> "$LOG_FILE"
    echo "[PROXY] $1"
}

# ─── Auth helpers ─────────────────────────────────────────────────────────
generate_totp() {
    oathtool --totp --base32 "$AUTH_TOTP_SECRET" 2>/dev/null
}

# Seconds until the next TOTP rollover at the given epoch (default: now).
totp_remaining() {
    local now="${1:-$(date +%s)}"
    echo $((TOTP_PERIOD - (now % TOTP_PERIOD)))
}

# ─── Squid config rendering ───────────────────────────────────────────────
# Render squid.conf from template. The auth string depends on mode:
#   - TOTP mode (auth.totp-secret set):    user:static-pw,TOTP
#   - Token mode (auth.totp-secret blank): user:static-pw     (just the token)
render_squid_conf() {
    local login
    if [ -n "$AUTH_TOTP_SECRET" ]; then
        local totp; totp=$(generate_totp)
        if [ -z "$totp" ]; then
            log_message "ERROR: TOTP generation failed (oathtool returned empty)"
            return 1
        fi
        login="${AUTH_USER}:${AUTH_PASSWORD},${totp}"
    else
        login="${AUTH_USER}:${AUTH_PASSWORD}"
    fi

    # Build CUSTOM_PORTS section from ports.txt — one line per service:
    #   .host.example.com:9000   →  acl SSL_ports port 9000
    local custom_ports=""
    if [ -f "$PORTS_FILE" ]; then
        local ports_seen=""
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "$line" ]] && continue
            local p="${line##*:}"
            [[ "$p" =~ ^[0-9]+$ ]] || continue
            [[ " $ports_seen " == *" $p "* ]] && continue
            ports_seen+=" $p"
            custom_ports+="acl SSL_ports port $p"$'\n'
        done < "$PORTS_FILE"
    fi
    custom_ports="${custom_ports%$'\n'}"

    if [ ! -f "$SQUID_TEMPLATE" ]; then
        log_message "ERROR: Template not found: $SQUID_TEMPLATE"
        return 1
    fi

    local tmp="${SQUID_CONFIG}.tmp"
    sed \
        -e "s|{{LOCAL_PORT}}|$LOCAL_PORT|g" \
        -e "s|{{UPSTREAM_HOST}}|$UPSTREAM_HOST|g" \
        -e "s|{{UPSTREAM_PORT}}|$UPSTREAM_PORT|g" \
        -e "s|{{AUTH_LOGIN}}|$login|g" \
        "$SQUID_TEMPLATE" > "$tmp"
    # Inject custom ports (multi-line replacement).
    awk -v ports="$custom_ports" '
        /\{\{CUSTOM_PORTS\}\}/ { print ports; next }
        { print }
    ' "$tmp" > "$tmp.2" && mv "$tmp.2" "$tmp"
    # In-place rewrite via `cat >` keeps the SAME inode. `mv` would replace
    # the file with a fresh inode, which breaks Docker's bind-mount: the
    # container ends up holding the old inode and `squid -k reconfigure`
    # fails with a "Stale file handle" error. cat-redirect lets us hot-
    # reload squid instead of restarting the whole container.
    cat "$tmp" > "$SQUID_CONFIG"
    rm -f "$tmp"
}

# ─── Container control ────────────────────────────────────────────────────
container_running() {
    docker ps --filter "name=^${CONTAINER_NAME}$" --format '{{.Names}}' 2>/dev/null \
        | grep -q "^${CONTAINER_NAME}$"
}

container_uptime() {
    docker inspect -f '{{.State.StartedAt}}' "$CONTAINER_NAME" 2>/dev/null
}

start_container() {
    if container_running; then
        log_message "Container already running: $CONTAINER_NAME"
        return 0
    fi
    # Ensure squid.conf has been rendered at least once (first-run case).
    [ -f "$SQUID_CONFIG" ] || render_squid_conf
    log_message "Starting container: $CONTAINER_NAME"
    (cd "$INSTALL_DIR" && \
        PROFILE="$PROFILE" LOCAL_PORT="$LOCAL_PORT" \
        docker compose up -d 2>&1) | tee -a "$LOG_FILE" >/dev/null
}

restart_container() {
    log_message "Restarting container: $CONTAINER_NAME"
    if container_running; then
        docker restart "$CONTAINER_NAME" >/dev/null 2>&1
    else
        start_container
    fi
}

# Hot-reload squid inside the running container without dropping connections.
# Falls back to `docker restart` on failure.
reload_squid() {
    if ! container_running; then
        start_container
        return $?
    fi
    if docker exec "$CONTAINER_NAME" squid -k reconfigure >/dev/null 2>&1; then
        return 0
    fi
    log_message "Hot reload failed; falling back to container restart"
    docker restart "$CONTAINER_NAME" >/dev/null 2>&1
}

stop_container() {
    if container_running; then
        log_message "Stopping container: $CONTAINER_NAME"
        docker stop "$CONTAINER_NAME" >/dev/null 2>&1
    fi
}

# ─── Auth refresh ─────────────────────────────────────────────────────────
update_proxy_auth() {
    log_message "Refreshing proxy auth (render + hot reload)"
    if ! render_squid_conf; then
        return 1
    fi
    reload_squid
    if container_running; then
        log_message "Auth refreshed; container healthy"
        return 0
    fi
    log_message "ERROR: Container not running after reload"
    return 1
}

# ─── VPN reachability (best-effort, no hard dep) ──────────────────────────
# Used only as advisory in status — the proxy can be useful without VPN.
is_vpn_connected() {
    # Tailscale (preferred): check ExitNodeStatus.ID via JSON if available.
    if command -v tailscale >/dev/null 2>&1; then
        local exit_id
        exit_id=$(sudo -n tailscale status --json 2>/dev/null \
                  | yq -p json -r '.ExitNodeStatus.ID // ""' 2>/dev/null)
        [ -n "$exit_id" ] && return 0
    fi
    # Fallback: any tun device suggests some VPN is up.
    ip route 2>/dev/null | grep -q ' dev tun' && return 0
    return 1
}

# ─── Status display ───────────────────────────────────────────────────────
C_RESET='\033[0m'
C_BOLD='\033[1m'
C_DIM='\033[2m'
C_GREEN='\033[32m'
C_RED='\033[31m'
C_YELLOW='\033[33m'
C_CYAN='\033[36m'

BOX_W=60
printf -v HR_LINE '%*s' $BOX_W ''
HR_LINE=${HR_LINE// /─}
printf -v DOT_LINE '%*s' 57 ''
DOT_LINE=${DOT_LINE// /┈}

print_header() {
    local title="$1"
    local inner=$((BOX_W - 2))
    local pad=$(( (inner - ${#title}) / 2 ))
    printf "${C_BOLD}"
    printf '┌%s┐\n' "$HR_LINE"
    printf '│%*s%s%*s  │\n' $pad '' "$title" $(( inner - pad - ${#title} )) ''
    printf '├%s┤\n' "$HR_LINE"
    printf "${C_RESET}"
}
print_row() {
    local label="$1" value="$2" color="${3:-$C_RESET}"
    printf "│  %-24s ${color}%-32s${C_RESET} │\n" "$label" "$value"
}
print_section() {
    printf "│  ${C_BOLD}${C_CYAN}%-57s${C_RESET} │\n" "$1"
    printf '│  %s │\n' "$DOT_LINE"
}
print_footer() { printf '└%s┘\n' "$HR_LINE"; }

show_status() {
    print_header "PROXY STATUS"

    print_section "Service"
    if container_running; then
        print_row "Container" "Running" "$C_GREEN"
        local started; started=$(container_uptime)
        if [ -n "$started" ]; then
            local since
            since=$(date -d "$started" +%s 2>/dev/null)
            if [ -n "$since" ]; then
                local age=$(( $(date +%s) - since ))
                local h=$((age/3600)) m=$(((age%3600)/60))
                print_row "Uptime" "${h}h ${m}m" "$C_DIM"
            fi
        fi
    else
        print_row "Container" "Stopped" "$C_RED"
    fi
    print_row "Profile" "$PROFILE" "$C_CYAN"
    print_row "Local listen" "$LOCAL_PORT" "$C_DIM"
    print_row "Upstream" "${UPSTREAM_HOST}:${UPSTREAM_PORT}" "$C_DIM"

    if [ -f "$LOCK_FILE" ]; then
        if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
            print_row "Auth manager" "Running (PID $(cat "$PID_FILE"))" "$C_GREEN"
        else
            print_row "Auth manager" "Lock present, no PID" "$C_YELLOW"
        fi
    else
        print_row "Auth manager" "Stopped" "$C_DIM"
    fi

    if crontab -l 2>/dev/null | grep -q "$CRON_TAG"; then
        print_row "Auto-startup" "Enabled" "$C_GREEN"
    else
        print_row "Auto-startup" "Disabled" "$C_DIM"
    fi

    printf '│  %-57s │\n' ""
    print_section "Authentication"
    print_row "User" "$AUTH_USER" "$C_CYAN"
    local remain; remain=$(totp_remaining)
    print_row "TOTP refresh in" "${remain}s" "$C_DIM"

    printf '│  %-57s │\n' ""
    print_section "Connectivity"
    if nc -zw2 "$UPSTREAM_HOST" "$UPSTREAM_PORT" 2>/dev/null; then
        print_row "Upstream reachable" "Yes" "$C_GREEN"
    else
        print_row "Upstream reachable" "No" "$C_RED"
    fi
    if is_vpn_connected; then
        print_row "VPN" "Connected" "$C_GREEN"
    else
        print_row "VPN" "Not connected (advisory)" "$C_YELLOW"
    fi
    if container_running; then
        local code
        code=$(curl -x "http://localhost:${LOCAL_PORT}" -I "$TEST_DIRECT_URL" \
               --connect-timeout 5 -s -o /dev/null -w "%{http_code}" 2>/dev/null)
        if [[ "$code" =~ ^(200|201|204|301|302|303|307|308)$ ]]; then
            print_row "Direct test" "OK ($code)" "$C_GREEN"
        else
            print_row "Direct test" "FAILED (${code:-no-response})" "$C_RED"
        fi
    fi
    print_footer
}

# ─── Test ─────────────────────────────────────────────────────────────────
test_connectivity() {
    local url="${1:-$TEST_DIRECT_URL}"
    print_header "PROXY TEST"
    print_section "Target: $url"
    local code
    code=$(curl -x "http://localhost:${LOCAL_PORT}" -I "$url" \
           --connect-timeout 5 -s -o /dev/null -w "%{http_code}" 2>/dev/null)
    if [[ "$code" =~ ^(200|201|204|301|302|303|307|308)$ ]]; then
        print_row "Through local proxy" "OK ($code)" "$C_GREEN"
    else
        print_row "Through local proxy" "FAILED (${code:-no-response})" "$C_RED"
    fi
    if [ -n "$TEST_UPSTREAM_URL" ] && [ "$url" = "$TEST_DIRECT_URL" ]; then
        local code2
        code2=$(curl -x "http://localhost:${LOCAL_PORT}" -I "$TEST_UPSTREAM_URL" \
                --connect-timeout 5 -s -o /dev/null -w "%{http_code}" 2>/dev/null)
        if [[ "$code2" =~ ^(200|201|204|301|302|303|307|308)$ ]]; then
            print_row "Via upstream proxy" "OK ($code2)" "$C_GREEN"
        else
            print_row "Via upstream proxy" "FAILED (${code2:-no-response})" "$C_RED"
        fi
    fi
    print_footer
}

# ─── Continuous loop ──────────────────────────────────────────────────────
# Refresh proxy auth `refresh-margin` seconds before each TOTP rollover.
run_continuous() {
    log_message "Auth manager started"
    # Spawn the probe fleet so `proxy top` and any other reader sees a
    # continuously-updated $STATE_DIR. Probes are children of this
    # process; the EXIT trap below kills them on shutdown.
    start_probes
    log_message "Probes started (${#PROBE_PIDS[@]} workers)"

    trap 'log_message "Auth manager shutting down"; stop_probes; rm -f "$LOCK_FILE" "$PID_FILE"; exit 0' INT TERM HUP

    update_proxy_auth

    # Critical: every backgrounded `sleep` in this loop closes fd 200
    # (the lock fd) via `200>&-`. Otherwise the sleep child inherits the
    # lock fd and a kill-9 of the daemon leaves the orphaned sleep
    # holding the lock until its sleep duration elapses naturally —
    # blocking the next `proxy up` (its flock fails). This is the same
    # reason probe_loop closes fd 200 at entry.
    if [ -n "$AUTH_TOTP_SECRET" ]; then
        # TOTP mode: refresh just before each rollover.
        while [ ! -f "$STOPPED_FILE" ]; do
            local remain; remain=$(totp_remaining)
            local sleep_for=$((remain - REFRESH_MARGIN))
            (( sleep_for <= 0 )) && sleep_for=$((sleep_for + TOTP_PERIOD))
            sleep "$sleep_for" 200>&- &
            wait $! 2>/dev/null
            [ -f "$STOPPED_FILE" ] && break
            update_proxy_auth
        done
    elif [ -n "$AUTH_TOKEN_FETCH_CMD" ]; then
        # Token-fetch mode: wake every AUTH_TOKEN_REFRESH_INTERVAL seconds,
        # but only actually call the fetch cmd when the live token is
        # within AUTH_TOKEN_REFRESH_THRESHOLD seconds of expiring. The
        # current expiry is published by probe_token_info into
        # $STATE_DIR/token_expires_epoch — read it on each tick.
        # Skipping when the token is comfortably valid avoids hammering
        # the API and prevents spurious "cookie expired" log spam if the
        # cookie ever drifts out of sync.
        log_message "Token-fetch mode: tick=${AUTH_TOKEN_REFRESH_INTERVAL}s, refresh-when-ttl<${AUTH_TOKEN_REFRESH_THRESHOLD}s"
        while [ ! -f "$STOPPED_FILE" ]; do
            sleep "$AUTH_TOKEN_REFRESH_INTERVAL" 200>&- & wait $! 2>/dev/null
            [ -f "$STOPPED_FILE" ] && break

            local expires_at ttl
            expires_at=$(cat "$STATE_DIR/token_expires_epoch" 2>/dev/null || true)
            if [ -n "$expires_at" ]; then
                ttl=$(( expires_at - $(date +%s) ))
                if (( ttl > AUTH_TOKEN_REFRESH_THRESHOLD )); then
                    # Token still has plenty of life — don't fetch.
                    continue
                fi
                log_message "Token TTL ${ttl}s < threshold ${AUTH_TOKEN_REFRESH_THRESHOLD}s — refreshing"
            else
                # No expiry info yet (probe hasn't run or info call
                # failed). Fetch once to bootstrap so future ticks have
                # something to compare against.
                log_message "No token expiry info yet — fetching to bootstrap"
            fi
            fetch_token >/dev/null 2>&1 || \
                log_message "Token refresh failed (cookie expired? See 'proxy refresh-token' for details)"
        done
    else
        # Static-token mode (no fetch cmd): manual rotation only via
        # `proxy token NEW`. Idle until stopped.
        log_message "Static-token mode: no periodic refresh (configure auth.token-fetch-cmd to automate)"
        while [ ! -f "$STOPPED_FILE" ]; do
            sleep 60 200>&- & wait $! 2>/dev/null
        done
    fi
    stop_probes
    log_message "Auth manager stopped"
    rm -f "$LOCK_FILE" "$PID_FILE"
}

# ─── Token fetch (optional, configurable via auth.token-fetch-cmd) ───────
# Runs the user-supplied shell command, captures its stdout as the new
# access token, and rotates squid + the yaml. Token-fetch-cmd is opaque
# to us — it's just expected to print the token. Any auth (Cookie,
# Bearer, OAuth, etc.) is encoded in the user's command.
fetch_token() {
    if [ -z "$AUTH_TOKEN_FETCH_CMD" ]; then
        echo "ERROR: auth.token-fetch-cmd is not configured." >&2
        echo "       Add a curl command (or anything that prints the new token to stdout)" >&2
        echo "       to proxy.conf.yaml under auth.token-fetch-cmd. See" >&2
        echo "       proxy.conf.example.yaml for an example." >&2
        return 1
    fi
    log_message "Fetching new token via auth.token-fetch-cmd"

    # Make the YAML-configured session cookie available to the user's
    # fetch command as $PROXY_SESSION_COOKIE, so the daemon can run
    # without depending on an interactive shell's exported env var.
    local out rc
    out=$(PROXY_SESSION_COOKIE="$AUTH_SESSION_COOKIE" \
          bash -c "$AUTH_TOKEN_FETCH_CMD" 2>&1)
    rc=$?
    if (( rc != 0 )); then
        log_message "ERROR: token-fetch-cmd exited $rc"
        echo "Command output:" >&2
        echo "$out" >&2
        return 1
    fi
    if [ -z "$out" ]; then
        log_message "ERROR: token-fetch-cmd produced empty output"
        return 1
    fi
    # Sanity check: HTML in the output usually means the auth (cookie,
    # bearer, etc.) expired and we got a login page back.
    if [[ "$out" == *"<html"* ]] || [[ "$out" == *"<!DOCTYPE"* ]]; then
        log_message "ERROR: got HTML — auth likely expired (refresh your session cookie)"
        echo "First 200 chars of response:" >&2
        echo "${out:0:200}" >&2
        return 1
    fi
    # Trim whitespace.
    local new_token; new_token=$(printf '%s' "$out" | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    if [ -z "$new_token" ]; then
        log_message "ERROR: token-fetch-cmd output was all whitespace"
        return 1
    fi
    # Sanity guards before clobbering the live password:
    #   • yq prints "null" when a JSON field is missing or the input was
    #     empty (e.g. the API redirected to a login page with no body).
    #   • Tokens are typically long opaque strings; reject anything under
    #     8 chars as almost certainly not a real token.
    if [ "$new_token" = "null" ] || [ "$new_token" = "false" ] || [ "$new_token" = "true" ]; then
        log_message "ERROR: token-fetch-cmd returned '$new_token' (likely auth failed / empty response). Refusing to rotate."
        return 1
    fi
    if (( ${#new_token} < 8 )); then
        log_message "ERROR: token-fetch-cmd returned an implausibly short token (${#new_token} chars). Refusing to rotate."
        return 1
    fi
    if [ "$new_token" = "$AUTH_PASSWORD" ]; then
        log_message "Token unchanged — skipping rotation"
        return 0
    fi
    log_message "Got new token (${#new_token} chars), rotating"
    rotate_token "$new_token"
}

# ─── Token rotation ───────────────────────────────────────────────────────
# Updates the static-password in proxy.conf.yaml. Re-renders + restarts.
rotate_token() {
    local new="$1"
    if [ -z "$new" ]; then
        echo "Usage: proxy token NEW_PASSWORD"; return 1
    fi
    # Edit the YAML in place — only the static-password line.
    if grep -qE '^[[:space:]]*static-password:' "$_PROXY_CONF"; then
        # Quote the value to be safe on YAML special chars.
        local escaped="${new//\"/\\\"}"
        sed -i -E "s|^([[:space:]]*static-password:).*|\1 \"$escaped\"|" "$_PROXY_CONF"
    else
        echo "ERROR: static-password line not found in $_PROXY_CONF"
        return 1
    fi
    AUTH_PASSWORD="$new"
    log_message "Static password rotated"
    update_proxy_auth
    echo "Token rotated and proxy restarted."
}

# ─── Main dispatch ────────────────────────────────────────────────────────
case "${1:-status}" in
    up|start)
        # Belt-and-suspenders single-instance enforcement:
        #   1. The continuous case below uses flock as the atomic guarantee.
        #   2. Here we proactively kill any existing daemon procs (orphaned
        #      probes from crashes, duplicates) and *wait* until they're
        #      really gone before spawning the replacement. The probes
        #      share fd 200 via fork(); flock is released only after the
        #      LAST of them exits. If we don't wait, the new daemon's
        #      flock can fail because the old fd is still pending kernel
        #      cleanup → silent dead daemon, no probes harvested.
        manager_self="$(readlink -f "$0")"
        kill_existing_daemons() {
            local attempt=0 pids
            while true; do
                pids=$(pgrep -f "$manager_self continuous" 2>/dev/null || true)
                [ -z "$pids" ] && return 0
                if (( attempt == 0 )); then
                    log_message "Found existing daemon procs ($pids) — terminating"
                    echo "$pids" | xargs -r kill 2>/dev/null
                else
                    echo "$pids" | xargs -r kill -9 2>/dev/null
                fi
                sleep 0.5
                ((attempt++))
                (( attempt > 20 )) && {
                    log_message "ERROR: couldn't terminate existing daemons after 10s"
                    return 1
                }
            done
        }
        kill_existing_daemons || exit 1
        rm -f "$STOPPED_FILE" "$PID_FILE"
        start_container
        nohup bash -c "$manager_self continuous" > /dev/null 2>&1 &
        echo $! > "$PID_FILE"
        # Verify the daemon actually started (didn't immediately exit on
        # flock contention or other startup error).
        sleep 1
        if ! kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
            echo "ERROR: daemon failed to start (check $LOG_FILE)" >&2
            rm -f "$PID_FILE"
            exit 1
        fi
        echo "Proxy manager started (PID: $(cat "$PID_FILE"))"
        sleep 1
        "$0" status
        ;;

    down|stop)
        touch "$STOPPED_FILE"
        if [ -f "$PID_FILE" ]; then
            kill "$(cat "$PID_FILE")" 2>/dev/null
            rm -f "$PID_FILE"
        fi
        # Kill any orphans (probe children whose trap-driven cleanup didn't
        # quite finish, plus any stale daemon procs from a previous crash).
        manager_self="$(readlink -f "$0")"
        survivors=$(pgrep -f "$manager_self continuous" 2>/dev/null || true)
        if [ -n "$survivors" ]; then
            echo "$survivors" | xargs -r kill 2>/dev/null
            sleep 1
            echo "$survivors" | xargs -r kill -9 2>/dev/null
        fi
        rm -f "$LOCK_FILE"
        stop_container
        echo "Proxy manager stopped"
        ;;

    restart)
        "$0" down
        sleep 2
        "$0" up
        ;;

    update)
        update_proxy_auth
        ;;

    status)
        show_status
        ;;

    test)
        test_connectivity "$2"
        ;;

    continuous)
        # Internal: launched by `up` in the background. flock guarantees
        # there's only ever ONE continuous daemon — if a duplicate is
        # somehow launched (race, manual run, cron tick during startup,
        # etc.) it acquires nothing and exits cleanly. No orphan probes.
        exec 200>"$LOCK_FILE"
        if ! flock -n 200; then
            log_message "Another continuous daemon already holds the lock — exiting"
            exit 0
        fi
        log_message "Acquired single-instance lock (fd 200 on $LOCK_FILE)"
        # Note: don't rm $LOCK_FILE on exit — flock unlock happens
        # automatically when the FD closes (i.e. when this process dies).
        # The file itself sticks around as a marker that "the daemon ran"
        # and as the rendezvous point for the next flock.
        trap 'touch "$STOPPED_FILE"; rm -f "$PID_FILE"; exit' INT TERM HUP
        run_continuous
        ;;

    logs)
        tail -f "$LOG_FILE"
        ;;

    recent)
        count="${2:-10}"
        print_header "RECENT ACTIVITY"
        tail -n "$count" "$LOG_FILE" 2>/dev/null | while IFS= read -r line; do
            ts="${line:0:19}"
            msg="${line#*\[PROXY\] }"
            msg="${msg:0:32}"
            lower="${msg,,}"
            case "$lower" in
                *error*|*fail*)         print_row "$ts" "$msg" "$C_RED" ;;
                *refreshed*|*started*)  print_row "$ts" "$msg" "$C_GREEN" ;;
                *stop*)                 print_row "$ts" "$msg" "$C_YELLOW" ;;
                *)                      print_row "$ts" "$msg" "$C_DIM" ;;
            esac
        done
        print_footer
        ;;

    enable)
        log_message "Enabling auto-startup cron jobs..."
        script_path=$(readlink -f "$0")
        # MONITOR_INTERVAL is in seconds (yaml schema), but cron speaks
        # minutes; convert and clamp to a sane range.
        cron_min=$(( MONITOR_INTERVAL / 60 ))
        (( cron_min < 1 )) && cron_min=1
        (( cron_min > 59 )) && cron_min=5
        (crontab -l 2>/dev/null | grep -v "$CRON_TAG"; \
         echo "*/${cron_min} * * * * $script_path monitor >/dev/null 2>&1 # $CRON_TAG"; \
         echo "@reboot sleep 30 && $script_path up >/dev/null 2>&1 # $CRON_TAG") | crontab -
        echo "Auto-startup enabled (monitor every ${cron_min} min, restart on reboot)"
        ;;

    disable)
        crontab -l 2>/dev/null | grep -v "$CRON_TAG" | crontab -
        echo "Auto-startup disabled"
        ;;

    monitor)
        # Cron-driven: ensure container + auth manager are running.
        container_running || start_container
        if ! { [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; }; then
            "$0" up >/dev/null 2>&1
        fi
        ;;

    token)
        rotate_token "$2"
        ;;

    refresh-token|fetch-token)
        fetch_token
        ;;

    render)
        # Internal/debug: render squid.conf without restarting.
        render_squid_conf && echo "Rendered: $SQUID_CONFIG"
        ;;

    *)
        echo "Usage: $0 {up|down|restart|update|status|test|logs|recent|enable|disable|monitor|token|render}"
        exit 1
        ;;
esac
