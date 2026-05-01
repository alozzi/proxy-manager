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
    local f="$STATE_DIR/$1.hist" v="$2"
    { [ -f "$f" ] && cat "$f"; echo "$v"; } | tail -n 256 > "$f.tmp" && mv "$f.tmp" "$f"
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

# Single coordinator: fires direct + upstream URL probes in parallel and
# only appends to either history once both complete. Uses HEAD via the local
# proxy and parses the curl `time_total` so the latency reflects what
# applications experience.
probe_urls() {
    local direct_raw="$STATE_DIR/.url_direct.raw"
    local up_raw="$STATE_DIR/.url_up.raw"
    rm -f "$direct_raw" "$up_raw"

    if [ -n "$TEST_DIRECT_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -I "$TEST_DIRECT_URL" \
            --connect-timeout 4 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$direct_raw" 2>/dev/null ) &
    fi
    if [ -n "$TEST_UPSTREAM_URL" ]; then
        ( curl -x "http://localhost:${LOCAL_PORT}" -I "$TEST_UPSTREAM_URL" \
            --connect-timeout 4 -s -o /dev/null \
            -w '%{http_code} %{time_total}\n' > "$up_raw" 2>/dev/null ) &
    fi
    wait

    parse_url_result direct "$direct_raw" "$TEST_DIRECT_URL"
    parse_url_result upstream "$up_raw" "$TEST_UPSTREAM_URL"
    rm -f "$direct_raw" "$up_raw"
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
    if [[ "$code" =~ ^(200|301|302|307|308)$ ]]; then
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
    probe_loop probe_upstream_tcp   5   & PROBE_PIDS+=($!)
    probe_loop probe_vpn            5   & PROBE_PIDS+=($!)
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
sparkline() {
    local f="$STATE_DIR/$1.hist"
    [ -f "$f" ] || { printf ''; return; }
    local vals; mapfile -t vals < "$f"
    [ ${#vals[@]} -eq 0 ] && return
    local min max v out=""
    min=999999; max=0
    for v in "${vals[@]}"; do
        local i; i=${v%.*}; i=${i:-0}
        (( i < min )) && min=$i
        (( i > max )) && max=$i
    done
    local range=$((max - min))
    if (( range == 0 )); then
        for v in "${vals[@]}"; do out+="${SPARK_CHARS[3]}"; done
    else
        for v in "${vals[@]}"; do
            local i; i=${v%.*}; i=${i:-0}
            local idx=$(( (i - min) * 6 / range ))
            (( idx < 0 )) && idx=0; (( idx > 6 )) && idx=6
            out+="${SPARK_CHARS[$idx]}"
        done
    fi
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

build_service_rows() {
    local lw=14
    local container auth_mgr cron container_since
    container=$(s_get container 'unknown')
    auth_mgr=$(s_get auth_mgr 'unknown')
    cron=$(s_get cron 'unknown')
    container_since=$(s_get container_since '')

    SERVICE_ROWS=()
    case "$container" in
        up)   SERVICE_ROWS+=("$(cell_kv $lw 'Container' "$(sw ok Running)")") ;;
        down) SERVICE_ROWS+=("$(cell_kv $lw 'Container' "$(sw fail Stopped)")") ;;
        *)    SERVICE_ROWS+=("$(cell_kv $lw 'Container' "$D— probing —$R")") ;;
    esac
    if [[ "$container" == "up" ]] && [ -n "$container_since" ]; then
        local age=$(( $(date +%s) - container_since ))
        SERVICE_ROWS+=("$(cell_kv $lw 'Uptime' "$D$(fmt_uptime $age)$R")")
    fi
    SERVICE_ROWS+=("$(cell_kv $lw 'Profile' "$FG_CYA$PROFILE$R")")
    SERVICE_ROWS+=("$(cell_kv $lw 'Listen' "$FG_CYA:${LOCAL_PORT}$R")")
    case "$auth_mgr" in
        running:*) SERVICE_ROWS+=("$(cell_kv $lw 'Auth manager' "$(sw ok Running)   ${D}PID ${auth_mgr#running:}$R")") ;;
        stopped)   SERVICE_ROWS+=("$(cell_kv $lw 'Auth manager' "$(sw fail Stopped)")") ;;
        *)         SERVICE_ROWS+=("$(cell_kv $lw 'Auth manager' "$D—$R")") ;;
    esac
    case "$cron" in
        enabled)  SERVICE_ROWS+=("$(cell_kv $lw 'Auto-startup' "$(sw ok Enabled)")") ;;
        disabled) SERVICE_ROWS+=("$(cell_kv $lw 'Auto-startup' "${D}Disabled$R")") ;;
        *)        SERVICE_ROWS+=("$(cell_kv $lw 'Auto-startup' "$D—$R")") ;;
    esac
}

build_auth_rows() {
    local lw=15
    local last_refresh_epoch
    last_refresh_epoch=$(s_get last_refresh_epoch '')

    AUTH_ROWS=()
    AUTH_ROWS+=("$(cell_kv $lw 'User' "$FG_CYA$AUTH_USER$R")")
    AUTH_ROWS+=("$(cell_kv $lw 'TOTP refresh' "$(build_totp_bar)")")
    if [ -n "$last_refresh_epoch" ]; then
        local age=$(( $(date +%s) - last_refresh_epoch ))
        local age_color="$D"
        # If older than two TOTP periods, something's stalled.
        (( age > TOTP_PERIOD * 2 )) && age_color="$FG_YEL"
        AUTH_ROWS+=("$(cell_kv $lw 'Last refresh' "${age_color}$(fmt_uptime $age) ago$R")")
    else
        AUTH_ROWS+=("$(cell_kv $lw 'Last refresh' "$D—$R")")
    fi
    AUTH_ROWS+=("$(cell_kv $lw 'TOTP secret' "${D}configured (${#AUTH_TOTP_SECRET} chars)$R")")
    AUTH_ROWS+=("$(cell_kv $lw 'Static pwd' "${D}configured (${#AUTH_PASSWORD} chars)$R")")
    AUTH_ROWS+=("$(cell_kv $lw 'Refresh margin' "${D}${REFRESH_MARGIN}s before rollover$R")")
}

build_network_rows() {
    local lw=18
    local upstream_tcp vpn
    upstream_tcp=$(s_get upstream_tcp 'unknown')
    vpn=$(s_get vpn 'unknown')

    NET_ROWS=()
    case "$upstream_tcp" in
        ok)   NET_ROWS+=("$(cell_kv $lw 'Upstream' "$(sw ok Reachable)   ${D}${UPSTREAM_HOST}:${UPSTREAM_PORT}$R")") ;;
        fail) NET_ROWS+=("$(cell_kv $lw 'Upstream' "$(sw fail Unreachable) ${D}${UPSTREAM_HOST}:${UPSTREAM_PORT}$R")") ;;
        *)    NET_ROWS+=("$(cell_kv $lw 'Upstream' "$D—$R")") ;;
    esac
    case "$vpn" in
        up)   NET_ROWS+=("$(cell_kv $lw 'VPN' "$(sw ok Connected)   ${D}(advisory)$R")") ;;
        down) NET_ROWS+=("$(cell_kv $lw 'VPN' "${FG_YEL}● Not connected$R   ${D}(advisory)$R")") ;;
        *)    NET_ROWS+=("$(cell_kv $lw 'VPN' "$D—$R")") ;;
    esac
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

    local serv_n=${#SERVICE_ROWS[@]} auth_n=${#AUTH_ROWS[@]}
    local top_n
    if (( two_col == 1 )); then
        top_n=$(( serv_n > auth_n ? serv_n : auth_n ))
    else
        top_n=$(( serv_n + auth_n + 1 ))
    fi
    local hdr_h=2 top_h=$((top_n + 2)) net_h=$((${#NET_ROWS[@]} + 2)) probes_h=4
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

    # 2. Service | Auth (two-col when wide; stacked when narrow)
    local row_y=3
    if (( two_col == 1 )); then
        move $row_y 1; printf '%s%s%s' "$(box_top 'Service' "$left_w")" "$(box_top 'Authentication' "$right_w")" "$CLR_EOL"
        ((row_y++))
        local i
        for ((i=0; i<top_n; i++)); do
            move $row_y 1
            printf '%s%s%s' \
                "$(box_row "$left_w"  "${SERVICE_ROWS[i]:-}")" \
                "$(box_row "$right_w" "${AUTH_ROWS[i]:-}")" \
                "$CLR_EOL"
            ((row_y++))
        done
        move $row_y 1; printf '%s%s%s' "$(box_bot "$left_w")" "$(box_bot "$right_w")" "$CLR_EOL"
        ((row_y++))
    else
        move $row_y 1; printf '%s%s' "$(box_top 'Service' "$COLS")" "$CLR_EOL"; ((row_y++))
        for r in "${SERVICE_ROWS[@]}"; do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        move $row_y 1; printf '%s%s%s' "$D├$(hr $((COLS - 2)))┤$R" "" "$CLR_EOL"; ((row_y++))
        for r in "${AUTH_ROWS[@]}"; do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
        move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))
    fi

    # 3. Network (full width)
    move $row_y 1; printf '%s%s' "$(box_top 'Network' "$COLS")" "$CLR_EOL"; ((row_y++))
    for r in "${NET_ROWS[@]}"; do move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$r")" "$CLR_EOL"; ((row_y++)); done
    move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))

    # 4. Probes (full width, sparklines aligned with right column above)
    local du uu
    du=$(s_get direct_url '—'); uu=$(s_get upstream_url '—')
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
    move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_probe_row 'direct'   "$du" url_direct   "$TEST_DIRECT_URL"   "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_row "$COLS" "$(build_probe_row 'upstream' "$uu" url_upstream "${TEST_UPSTREAM_URL:-(not set)}" "$probe_left_w" "$probe_spark_w")")" "$CLR_EOL"; ((row_y++))
    move $row_y 1; printf '%s%s' "$(box_bot "$COLS")" "$CLR_EOL"; ((row_y++))

    # 5. Log (bottom-anchored)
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
