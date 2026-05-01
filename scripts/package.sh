#!/bin/bash
# Build a distributable zip of the proxy manager. Strips dev-only files,
# any populated profile data, and the inline package/build commands from
# cli.sh so end-users can't accidentally re-package.

set -e

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
PROXY_DIR="$(dirname "$SCRIPT_DIR")"
BUILD_DIR="$PROXY_DIR/dist"

C_GREEN='\033[32m'; C_RED='\033[31m'; C_RESET='\033[0m'
ok()  { echo -e "${C_GREEN}✓${C_RESET} $1"; }
die() { echo -e "${C_RED}✗${C_RESET} $1"; exit 1; }

bump_version() {
    local mode="$1" cur="$2"
    local major minor patch
    IFS='.' read -r major minor patch <<<"${cur#v}"
    case "$mode" in
        patch) patch=$((patch + 1)) ;;
        minor) minor=$((minor + 1)); patch=0 ;;
        major) major=$((major + 1)); minor=0; patch=0 ;;
        *)     die "Unknown bump mode: $mode" ;;
    esac
    echo "v${major}.${minor}.${patch}"
}

build_package() {
    local arg="${1:-patch}"
    local version

    if [[ "$arg" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        version="${arg#v}"; version="v$version"
    else
        local cur
        cur=$(git -C "$PROXY_DIR" tag --list 'v*' 2>/dev/null | sort -V | tail -1)
        cur="${cur:-v0.0.0}"
        version=$(bump_version "$arg" "$cur")
    fi
    local stage="$BUILD_DIR/proxy-manager-${version#v}"

    if ! git -C "$PROXY_DIR" diff-index --quiet HEAD -- 2>/dev/null; then
        die "Working tree is dirty — commit or stash first"
    fi

    rm -rf "$BUILD_DIR"
    mkdir -p "$stage/scripts" "$stage/conf/example"

    cp "$PROXY_DIR/scripts/config.sh"   "$stage/scripts/"
    cp "$PROXY_DIR/scripts/manager.sh"  "$stage/scripts/"
    cp "$PROXY_DIR/scripts/admin.sh"    "$stage/scripts/"
    cp "$PROXY_DIR/scripts/cli.sh"      "$stage/scripts/"
    cp "$PROXY_DIR/scripts/top.sh"      "$stage/scripts/"
    cp "$PROXY_DIR/scripts/setup.sh"    "$stage/scripts/"
    cp "$PROXY_DIR/proxy.conf.example.yaml" "$stage/"
    cp "$PROXY_DIR/docker-compose.yml"  "$stage/"
    cp "$PROXY_DIR/conf/squid.conf.template" "$stage/conf/"
    cp "$PROXY_DIR/conf/example/"*.txt  "$stage/conf/example/"
    [ -f "$PROXY_DIR/README.md" ]  && cp "$PROXY_DIR/README.md"  "$stage/"
    [ -f "$PROXY_DIR/CLAUDE.md" ]  && cp "$PROXY_DIR/CLAUDE.md"  "$stage/"
    [ -f "$PROXY_DIR/LICENSE" ]    && cp "$PROXY_DIR/LICENSE"    "$stage/"

    echo "$version" > "$stage/VERSION"
    sed -i '/# --- PACKAGE-ONLY-START ---/,/# --- PACKAGE-ONLY-END ---/d' "$stage/scripts/cli.sh"

    # Self-installing wrapper.
    cat > "$stage/install.sh" <<'EOF'
#!/bin/bash
set -e
DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
echo "Installing proxy-manager to $DIR …"
chmod +x "$DIR/scripts/"*.sh
"$DIR/scripts/setup.sh"
# self-delete the installer once setup finishes
rm -f -- "$0"
EOF
    chmod +x "$stage/install.sh" "$stage"/scripts/*.sh

    local zipfile="$BUILD_DIR/proxy-manager-${version#v}.zip"
    (cd "$BUILD_DIR" && zip -qr "$zipfile" "proxy-manager-${version#v}")
    ok "Built: $zipfile"
    ok "Version: $version"

    if [[ "${arg}" =~ ^(patch|minor|major)$ ]] || [[ "$arg" =~ ^v?[0-9] ]]; then
        if ! git -C "$PROXY_DIR" rev-parse "$version" >/dev/null 2>&1; then
            git -C "$PROXY_DIR" tag -a "$version" -m "Release $version"
            ok "Tagged: $version"
        fi
    fi
}

build_package "$@"
