#!/bin/bash
# Proxy Manager — config loader.
# Sourced by every other script. Reads proxy.conf.yaml, env-interpolates,
# validates required fields, and exports module-level variables.

_PROXY_SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
_PROXY_INSTALL_DIR="$(dirname "$_PROXY_SCRIPT_DIR")"
_PROXY_CONF="$_PROXY_INSTALL_DIR/proxy.conf.yaml"

if [ ! -f "$_PROXY_CONF" ]; then
    echo "ERROR: Config not found: $_PROXY_CONF"
    echo "  cp proxy.conf.example.yaml proxy.conf.yaml"
    echo "  \$EDITOR proxy.conf.yaml"
    exit 1
fi

if ! command -v yq &>/dev/null; then
    echo "ERROR: yq is required but not installed."
    echo "  See https://github.com/mikefarah/yq#install"
    exit 1
elif ! yq --version 2>&1 | grep -q "github.com/mikefarah/yq"; then
    echo "ERROR: Wrong yq installed (need mikefarah/yq, not the jq wrapper)."
    echo "  Found: $(yq --version 2>&1 | head -1)"
    exit 1
fi

if ! command -v oathtool &>/dev/null; then
    echo "ERROR: oathtool is required for TOTP generation."
    echo "  Debian/Ubuntu: sudo apt install oathtool"
    exit 1
fi

# Read a YAML path, env-interpolate, treat null/empty as empty string.
_yaml() {
    local raw
    raw=$(yq -r "$1 // \"\"" "$_PROXY_CONF")
    [ "$raw" = "null" ] && raw=""
    echo "$raw" | envsubst
}

# Runtime state file (.state, managed by proxy commands).
_STATE_FILE="$_PROXY_INSTALL_DIR/.state"

_state() {
    [ -f "$_STATE_FILE" ] && grep -m1 "^$1=" "$_STATE_FILE" 2>/dev/null | cut -d= -f2-
}

_state_set() {
    if [ -f "$_STATE_FILE" ] && grep -q "^$1=" "$_STATE_FILE" 2>/dev/null; then
        sed -i "s|^$1=.*|$1=$2|" "$_STATE_FILE"
    else
        echo "$1=$2" >> "$_STATE_FILE"
    fi
}

# ─── Pull values from the YAML ────────────────────────────────────────────
PROFILE=$(_yaml '.profile')
PROFILE="${PROFILE:-default}"

AUTH_USER=$(_yaml '.auth.username')
AUTH_PASSWORD=$(_yaml '.auth.static-password')
AUTH_TOTP_SECRET=$(_yaml '.auth.totp-secret')
AUTH_TOKEN_FETCH_CMD=$(_yaml '.auth.token-fetch-cmd')
AUTH_SESSION_COOKIE=$(_yaml '.auth.session-cookie')
AUTH_TOKEN_REFRESH_INTERVAL=$(_yaml '.auth.token-refresh-interval')
AUTH_TOKEN_REFRESH_INTERVAL="${AUTH_TOKEN_REFRESH_INTERVAL:-300}"
AUTH_TOKEN_REFRESH_THRESHOLD=$(_yaml '.auth.token-refresh-threshold')
AUTH_TOKEN_REFRESH_THRESHOLD="${AUTH_TOKEN_REFRESH_THRESHOLD:-3600}"

UPSTREAM_HOST=$(_yaml '.upstream.host')
UPSTREAM_PORT=$(_yaml '.upstream.port')
UPSTREAM_PORT="${UPSTREAM_PORT:-3128}"

LOCAL_PORT=$(_yaml '.local.port')
LOCAL_PORT="${LOCAL_PORT:-3128}"

TEST_DIRECT_URL=$(_yaml '.test.direct-url')
TEST_DIRECT_URL="${TEST_DIRECT_URL:-https://www.google.com}"
TEST_UPSTREAM_URL=$(_yaml '.test.upstream-url')
TEST_PRODUCTION_URL=$(_yaml '.test.production-url')

TOTP_PERIOD=$(_yaml '.timing.totp-period')
TOTP_PERIOD="${TOTP_PERIOD:-30}"
REFRESH_MARGIN=$(_yaml '.timing.refresh-margin')
REFRESH_MARGIN="${REFRESH_MARGIN:-5}"
MONITOR_INTERVAL=$(_yaml '.timing.monitor-interval')
MONITOR_INTERVAL="${MONITOR_INTERVAL:-300}"

INSTALL_DIR=$(_yaml '.paths.install-dir')
INSTALL_DIR="${INSTALL_DIR:-$_PROXY_INSTALL_DIR}"
LOG_FILE=$(_yaml '.paths.log-file')
LOG_FILE="${LOG_FILE:-$INSTALL_DIR/logs/proxy.log}"

# ─── Derived paths ────────────────────────────────────────────────────────
PROFILE_DIR="$INSTALL_DIR/conf/$PROFILE"
SQUID_TEMPLATE="$INSTALL_DIR/conf/squid.conf.template"
SQUID_CONFIG="$PROFILE_DIR/squid.conf"
BYPASS_FILE="$PROFILE_DIR/bypass.txt"
DOMAINS_FILE="$PROFILE_DIR/domains.txt"
PORTS_FILE="$PROFILE_DIR/ports.txt"

PID_FILE="$INSTALL_DIR/.proxy-manager.pid"
LOCK_FILE="/tmp/proxy-manager-${PROFILE}.lock"
STOPPED_FILE="/tmp/proxy-manager-${PROFILE}.stopped"
CONTAINER_NAME="$PROFILE"
CRON_TAG="proxy-manager-${PROFILE}"
# Persistent probe state dir, shared between the manager daemon (writer)
# and `proxy top` (reader). Lives in /tmp so it's profile-scoped and
# resets on reboot — probe histories rebuild themselves from access.log
# on the first probe cycle after the daemon starts.
STATE_DIR="/tmp/proxy-manager-${PROFILE}.state"

mkdir -p "$(dirname "$LOG_FILE")"
mkdir -p "$PROFILE_DIR"
mkdir -p "$STATE_DIR"

# ─── Validate required fields ─────────────────────────────────────────────
_config_errors=0
_require() {
    local var="$1" label="$2"
    local val="${!var}"
    if [ -z "$val" ] || [[ "$val" == \${*} ]] || [[ "$val" == your-* ]]; then
        echo "ERROR: $label ($var) not configured in proxy.conf.yaml"
        _config_errors=$((_config_errors + 1))
    fi
}

_require AUTH_USER          "Upstream username"
_require AUTH_PASSWORD      "Static password / access token"
# TOTP is optional now: if auth.totp-secret is set, the upstream password
# is `static-pw,TOTP` and gets refreshed every TOTP_PERIOD seconds. If
# blank, the static-password value is used as-is — i.e. it's a long-lived
# access token rotated manually via `proxy token NEW`.
_require UPSTREAM_HOST      "Upstream host"

if [ "$_config_errors" -gt 0 ]; then
    echo ""
    echo "Set values in $_PROXY_CONF, or export the matching env vars"
    echo "(PROXY_USER, PROXY_PASSWORD, PROXY_TOTP_SECRET, etc.) and re-run."
    exit 1
fi

export _STATE_FILE PROFILE
export AUTH_USER AUTH_PASSWORD AUTH_TOTP_SECRET AUTH_TOKEN_FETCH_CMD
export AUTH_SESSION_COOKIE AUTH_TOKEN_REFRESH_INTERVAL AUTH_TOKEN_REFRESH_THRESHOLD
export UPSTREAM_HOST UPSTREAM_PORT LOCAL_PORT
export TEST_DIRECT_URL TEST_UPSTREAM_URL TEST_PRODUCTION_URL
export TOTP_PERIOD REFRESH_MARGIN MONITOR_INTERVAL
export INSTALL_DIR LOG_FILE PROFILE_DIR
export SQUID_TEMPLATE SQUID_CONFIG BYPASS_FILE DOMAINS_FILE PORTS_FILE
export PID_FILE LOCK_FILE STOPPED_FILE CONTAINER_NAME CRON_TAG STATE_DIR
