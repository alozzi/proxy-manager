#!/bin/bash
# Proxy Manager — first-run setup.
# Idempotent: safe to re-run. Verifies deps, seeds config + profile data
# from examples, installs the global `proxy` CLI symlink, and starts the
# container + auth manager.

set -e

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PROXY_DIR="$(dirname "$SCRIPT_DIR")"

C_GREEN='\033[32m'; C_YEL='\033[33m'; C_RED='\033[31m'; C_DIM='\033[2m'; C_BOLD='\033[1m'; C_RESET='\033[0m'
ok()    { echo -e "${C_GREEN}✓${C_RESET} $1"; }
warn()  { echo -e "${C_YEL}!${C_RESET} $1"; }
err()   { echo -e "${C_RED}✗${C_RESET} $1"; }
section() { echo ""; echo -e "${C_BOLD}── $1${C_RESET}"; }

# ─── Dependencies ─────────────────────────────────────────────────────────
section "Dependency check"
missing=()
for c in docker yq oathtool curl nc; do
    if command -v "$c" >/dev/null 2>&1; then
        ok "$c"
    else
        err "$c not found"
        missing+=("$c")
    fi
done
if command -v yq >/dev/null && ! yq --version 2>&1 | grep -q "github.com/mikefarah/yq"; then
    err "wrong yq installed (need mikefarah/yq, got the jq-wrapper variant)"
    missing+=("yq")
fi
if (( ${#missing[@]} > 0 )); then
    echo ""
    err "Missing/wrong dependencies — install before continuing:"
    for m in "${missing[@]}"; do
        case "$m" in
            yq)       echo "  yq:       https://github.com/mikefarah/yq#install" ;;
            oathtool) echo "  oathtool: sudo apt install oathtool" ;;
            docker)   echo "  docker:   https://docs.docker.com/engine/install/" ;;
            *)        echo "  $m" ;;
        esac
    done
    exit 1
fi

# Docker compose plugin (v2) is required.
if ! docker compose version >/dev/null 2>&1; then
    err "docker compose plugin not available (need v2 — 'docker compose', not 'docker-compose')"
    exit 1
fi
ok "docker compose plugin"

# ─── Config seeding ───────────────────────────────────────────────────────
section "Configuration"
CONF="$PROXY_DIR/proxy.conf.yaml"
EXAMPLE="$PROXY_DIR/proxy.conf.example.yaml"
if [ ! -f "$CONF" ]; then
    if [ -f "$EXAMPLE" ]; then
        cp "$EXAMPLE" "$CONF"
        ok "Created proxy.conf.yaml from example — edit it now:"
        echo -e "  ${C_DIM}\$EDITOR $CONF${C_RESET}"
        echo ""
        warn "Set auth.username, auth.static-password, auth.totp-secret, upstream.host"
        warn "Then re-run this script."
        exit 0
    else
        err "Neither $CONF nor $EXAMPLE exists"
        exit 1
    fi
else
    ok "proxy.conf.yaml present"
fi

# Source the loader; it validates required fields and exports vars.
source "$SCRIPT_DIR/config.sh"
ok "Config loaded (profile=$PROFILE, upstream=${UPSTREAM_HOST}:${UPSTREAM_PORT})"

# ─── Profile data seeding ─────────────────────────────────────────────────
section "Profile data"
mkdir -p "$PROFILE_DIR"
EXAMPLE_DIR="$PROXY_DIR/conf/example"
for f in bypass.txt domains.txt ports.txt; do
    if [ ! -f "$PROFILE_DIR/$f" ]; then
        if [ -f "$EXAMPLE_DIR/$f" ]; then
            cp "$EXAMPLE_DIR/$f" "$PROFILE_DIR/$f"
            ok "Seeded $PROFILE_DIR/$f from example"
        else
            touch "$PROFILE_DIR/$f"
            ok "Created empty $PROFILE_DIR/$f"
        fi
    else
        ok "$PROFILE_DIR/$f exists"
    fi
done

# ─── Squid config render ──────────────────────────────────────────────────
section "Squid config"
"$SCRIPT_DIR/manager.sh" render >/dev/null
ok "Rendered $SQUID_CONFIG"

# ─── Global CLI symlink ───────────────────────────────────────────────────
section "Global CLI"
TARGET=/usr/local/bin/proxy
if [ -L "$TARGET" ] && [ "$(readlink -f "$TARGET")" = "$SCRIPT_DIR/cli.sh" ]; then
    ok "'proxy' command already installed"
else
    if sudo ln -sf "$SCRIPT_DIR/cli.sh" "$TARGET" 2>/dev/null; then
        ok "Installed: $TARGET → $SCRIPT_DIR/cli.sh"
    else
        warn "Could not create $TARGET (need sudo). Run manually:"
        echo -e "  ${C_DIM}sudo ln -sf $SCRIPT_DIR/cli.sh $TARGET${C_RESET}"
    fi
fi

# ─── Start ────────────────────────────────────────────────────────────────
section "Starting service"
"$SCRIPT_DIR/manager.sh" up

echo ""
echo -e "${C_GREEN}${C_BOLD}Setup complete.${C_RESET}"
echo ""
echo -e "${C_DIM}Try it:${C_RESET}"
echo "  proxy status        # boxed status"
echo "  proxy top           # live monitor"
echo "  proxy test          # quick connectivity check"
echo ""
echo -e "${C_DIM}Auto-startup (cron):${C_RESET}  proxy enable"
