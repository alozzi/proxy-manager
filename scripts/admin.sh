#!/bin/bash
# Proxy Manager — config admin commands (domain/route/port lists).
# All commands modify a profile-scoped file under conf/<profile>/ and
# trigger a squid re-render so changes take effect immediately.

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
source "$SCRIPT_DIR/config.sh"

C_GREEN=$'\033[32m'
C_RED=$'\033[31m'
C_DIM=$'\033[2m'
C_BOLD=$'\033[1m'
C_RESET=$'\033[0m'

# Apply changes by re-rendering squid + restarting the container. Silent
# unless the manager.sh subprocess prints something.
apply_changes() {
    "$SCRIPT_DIR/manager.sh" update >/dev/null 2>&1
}

ensure_file() {
    [ -f "$1" ] || { mkdir -p "$(dirname "$1")"; touch "$1"; }
}

# ─── Domain helpers ───────────────────────────────────────────────────────
add_to_list() {
    local file="$1" entry="$2" label="$3"
    ensure_file "$file"
    if grep -qxF -- "$entry" "$file" 2>/dev/null; then
        echo "${C_DIM}Already in $label list:${C_RESET} $entry"
        return 1
    fi
    echo "$entry" >> "$file"
    echo "${C_GREEN}+ added to $label:${C_RESET} $entry"
    apply_changes
}

remove_from_list() {
    local file="$1" entry="$2" label="$3"
    ensure_file "$file"
    if ! grep -qxF -- "$entry" "$file" 2>/dev/null; then
        echo "${C_DIM}Not in $label list:${C_RESET} $entry"
        return 1
    fi
    grep -vxF -- "$entry" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
    echo "${C_RED}- removed from $label:${C_RESET} $entry"
    apply_changes
}

list_file() {
    local file="$1" title="$2"
    echo ""
    printf '%s%s%s\n' "$C_BOLD" "$title" "$C_RESET"
    printf '%s%s%s\n' "$C_DIM" "$(printf '%*s' ${#title} '' | tr ' ' -)" "$C_RESET"
    if [ -f "$file" ]; then
        local count=0
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "$line" ]] && continue
            echo "  $line"
            ((count++))
        done < "$file"
        (( count == 0 )) && echo "  ${C_DIM}(empty)${C_RESET}"
    else
        echo "  ${C_DIM}(no file)${C_RESET}"
    fi
}

# ─── Service (host:port) helpers ──────────────────────────────────────────
validate_service() {
    local s="$1"
    [[ "$s" =~ ^[^:]+:[0-9]+$ ]] || {
        echo "ERROR: expected HOST:PORT (e.g. minio.example.com:9000), got: $s"
        return 1
    }
    local p="${s##*:}"
    if (( p < 1 || p > 65535 )); then
        echo "ERROR: port out of range: $p"; return 1
    fi
}

# ─── Dispatch ─────────────────────────────────────────────────────────────
case "${1:-help}" in
    add-bypass)
        [ -z "$2" ] && { echo "Usage: proxy add-bypass DOMAIN"; exit 1; }
        add_to_list "$BYPASS_FILE" "$2" "bypass" ;;
    rm-bypass|remove-bypass)
        [ -z "$2" ] && { echo "Usage: proxy rm-bypass DOMAIN"; exit 1; }
        remove_from_list "$BYPASS_FILE" "$2" "bypass" ;;
    bypass|list-bypass)
        list_file "$BYPASS_FILE" "Bypass domains (direct connect)" ;;

    add-route|add-proxy)
        [ -z "$2" ] && { echo "Usage: proxy add-route DOMAIN"; exit 1; }
        add_to_list "$DOMAINS_FILE" "$2" "upstream-route" ;;
    rm-route|rm-proxy|remove-route|remove-proxy)
        [ -z "$2" ] && { echo "Usage: proxy rm-route DOMAIN"; exit 1; }
        remove_from_list "$DOMAINS_FILE" "$2" "upstream-route" ;;
    routes|list-routes)
        list_file "$DOMAINS_FILE" "Upstream-routed domains (via parent proxy)" ;;

    domains|list-domains)
        list_file "$BYPASS_FILE"  "Bypass domains (direct connect)"
        list_file "$DOMAINS_FILE" "Upstream-routed domains (via parent proxy)" ;;

    add-service)
        [ -z "$2" ] && { echo "Usage: proxy add-service HOST:PORT"; exit 1; }
        validate_service "$2" || exit 1
        add_to_list "$PORTS_FILE" "$2" "service" ;;
    rm-service|remove-service)
        [ -z "$2" ] && { echo "Usage: proxy rm-service HOST:PORT"; exit 1; }
        remove_from_list "$PORTS_FILE" "$2" "service" ;;
    services|list-services|ports|list-ports)
        list_file "$PORTS_FILE" "Custom services (host:port)" ;;

    *)
        echo "Usage: $0 {add-bypass|rm-bypass|bypass|add-route|rm-route|routes|domains|add-service|rm-service|services} [args...]"
        exit 1
        ;;
esac
