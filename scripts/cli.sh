#!/bin/bash
# Proxy CLI — global command dispatcher.

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PROXY_DIR="$(dirname "$SCRIPT_DIR")"
MANAGER_SCRIPT="$PROXY_DIR/scripts/manager.sh"
ADMIN_SCRIPT="$PROXY_DIR/scripts/admin.sh"
SETUP_SCRIPT="$PROXY_DIR/scripts/setup.sh"
TOP_SCRIPT="$PROXY_DIR/scripts/top.sh"

RED='\033[0;31m'
NC='\033[0m'

show_help() {
    cat <<'EOF'
Proxy Manager CLI
=================

Usage: proxy <command> [args]

Service:
  status              Show proxy + auth status (boxed)
  top                 Live monitor (htop-style, q to quit)
  up                  Start container + auth manager
  down                Stop both
  restart             Restart both
  update              Force one auth refresh now
  test [URL]          Test connectivity through the local proxy
  logs                Follow live logs
  recent [N]          Show last N log entries (default: 10)
  enable              Enable auto-startup (cron)
  disable             Disable auto-startup
  monitor             Cron health-check (called automatically when enabled)
  setup               Run initial setup
  render              Re-render squid.conf without restart (debug)

Authentication:
  token NEW           Rotate the static password / access token manually
  refresh-token       Fetch a fresh token via auth.token-fetch-cmd and
                      rotate (configure in proxy.conf.yaml first)

Configuration (profile-scoped):
  domains             List bypass + upstream-route domains
  bypass              List bypass domains (direct connect)
  add-bypass DOM      Add a domain that should bypass the upstream proxy
  rm-bypass DOM       Remove a bypass domain

  routes              List upstream-routed domains
  add-route DOM       Add a domain that routes through the upstream proxy
  rm-route DOM        Remove a routed domain

  services            List custom services (HOST:PORT)
  add-service H:P     Add HOST:PORT (port becomes a permitted SSL_port)
  rm-service H:P      Remove HOST:PORT

Examples:
  proxy add-bypass .example.com
  proxy add-route .corp.example.io
  proxy add-service minio.example.com:9000
  proxy test https://intranet.example.com
EOF
}

if [ ! -f "$MANAGER_SCRIPT" ] || [ ! -f "$ADMIN_SCRIPT" ]; then
    echo -e "${RED}ERROR: scripts not found at $PROXY_DIR${NC}"
    echo "Run: $SETUP_SCRIPT"
    exit 1
fi

case "${1:-help}" in
    # Service control (manager.sh)
    status)                "$MANAGER_SCRIPT" status ;;
    up|start)              "$MANAGER_SCRIPT" up ;;
    down|stop)             "$MANAGER_SCRIPT" down ;;
    restart)               "$MANAGER_SCRIPT" restart ;;
    update)                "$MANAGER_SCRIPT" update ;;
    test)                  shift; "$MANAGER_SCRIPT" test "$@" ;;
    logs)                  "$MANAGER_SCRIPT" logs ;;
    recent)                shift; "$MANAGER_SCRIPT" recent "$@" ;;
    enable)                "$MANAGER_SCRIPT" enable ;;
    disable)               "$MANAGER_SCRIPT" disable ;;
    monitor)               "$MANAGER_SCRIPT" monitor ;;
    render)                "$MANAGER_SCRIPT" render ;;
    token)                 shift; "$MANAGER_SCRIPT" token "$@" ;;
    refresh-token|fetch-token) "$MANAGER_SCRIPT" refresh-token ;;
    setup)                 "$SETUP_SCRIPT" ;;

    top|monitor-live)      exec "$TOP_SCRIPT" ;;

    # Config admin (admin.sh)
    add-bypass|rm-bypass|remove-bypass|bypass|list-bypass| \
    add-route|rm-route|remove-route|routes|list-routes| \
    add-proxy|rm-proxy|remove-proxy| \
    domains|list-domains| \
    add-service|rm-service|remove-service|services|list-services| \
    ports|list-ports)
        "$ADMIN_SCRIPT" "$@" ;;

    help|-h|--help) show_help ;;

# --- PACKAGE-ONLY-START ---
    package|build)
        shift
        "$PROXY_DIR/scripts/package.sh" "$@" ;;
# --- PACKAGE-ONLY-END ---

    *)
        echo -e "${RED}Unknown command: $1${NC}"
        echo ""
        show_help
        exit 1
        ;;
esac
