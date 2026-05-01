# CLAUDE.md - Proxy Manager

This file provides guidance to Claude Code (claude.ai/code) when working with this repository.

## Critical Safety Rules

> **DO NOT** commit `proxy.conf.yaml`, `conf/<profile>/squid.conf`, or any file under `conf/<profile>/` (other than `conf/example/`). They contain credentials and internal hostnames. The `.gitignore` is the source of truth — verify with `git check-ignore` before any push.

- The TOTP secret + static password live **only** in `proxy.conf.yaml` (gitignored).
- The rendered `conf/<profile>/squid.conf` contains the auth string `user:pw,totp` on the `cache_peer` line — also gitignored.
- Profile-scoped data (bypass.txt, domains.txt, ports.txt) often contains internal hostnames; gitignored under `conf/<profile>/`. The committed `conf/example/` has sanitized placeholders only.

## Overview

A Squid forward-proxy with TOTP-rotating authentication, designed for environments where the upstream parent proxy demands a fresh password every TOTP step (RFC 6238, 30 s default). Renders Squid config from a template on every refresh, restarts the local container so credentials take effect.

Designed to be public-repo-safe: every site-specific value (creds, hostnames, domain lists) is loaded from a gitignored YAML config or profile dir.

## Quick Start

```bash
# 1. Install deps (debian/ubuntu): docker, oathtool, yq (mikefarah), curl, nc
sudo apt install -y oathtool curl netcat-openbsd
# yq: https://github.com/mikefarah/yq/releases (the *Go* yq, not the Python jq-wrapper)

# 2. Configure
cp proxy.conf.example.yaml proxy.conf.yaml
$EDITOR proxy.conf.yaml          # set username, static-password, totp-secret, upstream host

# 3. Run setup
./scripts/setup.sh

# 4. Use
proxy status        proxy top           proxy test
proxy up            proxy down          proxy restart
proxy update        proxy logs          proxy recent [N]
proxy enable        proxy disable
proxy domains       proxy bypass        proxy routes       proxy services
proxy add-bypass DOMAIN    proxy rm-bypass DOMAIN
proxy add-route  DOMAIN    proxy rm-route  DOMAIN
proxy add-service H:P      proxy rm-service H:P
proxy token NEW            # rotate static password
proxy package [v]          # build distributable zip (dev only)
```

## Configuration

All site-specific values are in `proxy.conf.yaml` (gitignored). See `proxy.conf.example.yaml` for the schema and supported `${VAR}` env interpolation.

**Required:**
- `auth.username` — your upstream-proxy username
- `auth.static-password` — the long static password issued to you
- `auth.totp-secret` — base32 TOTP seed (RFC 4648)
- `upstream.host` — the parent proxy's hostname

**Optional with defaults:**
- `profile` (default: `default`) — drives container name + conf dir
- `upstream.port` (3128), `local.port` (3128)
- `test.direct-url` (`https://www.google.com`), `test.upstream-url` (blank)
- `timing.totp-period` (30), `timing.refresh-margin` (5), `timing.monitor-interval` (300)

## Architecture

```
├── proxy.conf.example.yaml      # schema template (committed)
├── proxy.conf.yaml              # local config (gitignored)
├── docker-compose.yml           # uses ${PROFILE} / ${LOCAL_PORT}
├── conf/
│   ├── squid.conf.template      # committed; rendered on each refresh
│   └── example/                 # sanitized example domain/port lists (committed)
│       ├── bypass.txt
│       ├── domains.txt
│       └── ports.txt
├── conf/<profile>/              # runtime, gitignored
│   ├── squid.conf               # rendered from template each TOTP step
│   ├── bypass.txt               # user-managed via `proxy add-bypass`
│   ├── domains.txt              # user-managed via `proxy add-route`
│   ├── ports.txt                # user-managed via `proxy add-service`
│   └── cache/                   # squid disk cache
├── scripts/
│   ├── config.sh                # YAML loader, sourced by everything
│   ├── manager.sh               # service control, status, refresh loop, token rotation
│   ├── admin.sh                 # domain/route/service config commands
│   ├── cli.sh                   # global dispatcher (symlinked to /usr/local/bin/proxy)
│   ├── top.sh                   # htop-style live monitor
│   ├── setup.sh                 # first-run setup
│   └── package.sh               # build distributable zip (dev only)
└── logs/                        # gitignored
```

All paths resolved relative to the script location — no hardcoded install paths.

## Auth refresh flow

```
proxy up
  ├─ docker compose up -d                       (PROFILE / LOCAL_PORT injected)
  └─ nohup manager.sh continuous &              (writes PID file)
        loop:
          sleep until (TOTP_PERIOD - REFRESH_MARGIN) s before next rollover
          generate fresh TOTP via oathtool
          render squid.conf from template
          docker restart <profile>
        until /tmp/proxy-manager-<profile>.stopped exists
```

The renderer rebuilds the whole `squid.conf` each cycle so any edits to `bypass.txt`, `domains.txt`, or `ports.txt` are picked up automatically — `proxy add-bypass …` triggers `proxy update` immediately.

## Public-repo safety checklist

Before pushing, verify (commands run from repo root):

```bash
# No secret values in any tracked file.
git ls-files | xargs grep -lE '(token|secret|password|TOTP|TOTPSEC|[A-Z2-7]{32})' 2>/dev/null

# No internal hostnames.
git ls-files | xargs grep -lE 'pelico|internal-api|prod-proxy' 2>/dev/null

# Required gitignores in effect.
for f in proxy.conf.yaml conf/<profile>/squid.conf conf/<profile>/bypass.txt logs/proxy.log; do
    git check-ignore "$f" >/dev/null && echo "ignored: $f" || echo "NOT IGNORED: $f"
done
```

## Versioning & Packaging

Git tags with `vX.Y.Z` convention. The `proxy package` command (dev only):
```bash
proxy package patch       # bump patch
proxy package minor       # bump minor
proxy package v1.0.0      # explicit version
```
Produces `dist/proxy-manager-X.Y.Z.zip` with `install.sh` that runs setup and self-deletes. The `package`/`build` commands are stripped from packaged builds.
