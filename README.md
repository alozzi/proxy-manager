# proxy-manager

A Squid forward-proxy with auto-rotating TOTP authentication, packaged for environments that require a fresh password every TOTP step against an upstream parent proxy.

Comes with:
- A boxed `proxy status` view (htop-style sectioning)
- `proxy top` — live monitor with sparklines, TOTP progress bar, disconnect alarm, and OSC desktop notifications (cmux/iTerm2/urxvt)
- A clean `proxy <verb>` CLI for service control + domain/route/port management
- Public-repo-safe by design: every credential and internal hostname loads from a gitignored YAML

## Install

Requires bash 5+, Docker (with the `compose` plugin), and these binaries on `PATH`:

| binary    | provides                          | typical install                              |
|-----------|-----------------------------------|----------------------------------------------|
| `yq`      | YAML parsing (mikefarah/yq, **not** the Python jq-wrapper) | https://github.com/mikefarah/yq#install |
| `oathtool`| TOTP code generation              | `sudo apt install oathtool`                  |
| `curl`    | connectivity probes               | usually preinstalled                         |
| `nc`      | TCP reachability checks           | `sudo apt install netcat-openbsd`            |

```bash
git clone <this-repo> proxy-manager
cd proxy-manager
cp proxy.conf.example.yaml proxy.conf.yaml
$EDITOR proxy.conf.yaml          # fill in auth + upstream
./scripts/setup.sh                # installs the global `proxy` CLI symlink
```

## Usage

```bash
proxy status        # one-shot boxed status
proxy top           # live monitor (q to quit)
proxy up | down | restart
proxy test [URL]    # connectivity check via the local proxy
proxy logs          # follow live log
proxy recent N      # last N log entries
proxy enable        # cron auto-start + monitoring
proxy token NEW     # rotate the upstream static password

# domain + port management (profile-scoped)
proxy domains       # list everything
proxy bypass | routes | services        # focused listings
proxy add-bypass .example.com           # connect direct
proxy add-route  .corp.example.com      # via upstream proxy
proxy add-service minio.example.com:9000
proxy rm-bypass / rm-route / rm-service
```

## How it works

1. `proxy.conf.yaml` holds your upstream username + static password + base32 TOTP secret.
2. `manager.sh` runs in the background and, just before each TOTP rollover, generates a fresh code, renders `conf/<profile>/squid.conf` from `conf/squid.conf.template`, and restarts the Squid container so the new credentials take effect on the next request.
3. Domain & port lists are profile-scoped under `conf/<profile>/` and bind-mounted into Squid.
4. The CLI is a thin dispatcher to four scripts: `manager.sh` (service), `admin.sh` (config), `top.sh` (monitor), `setup.sh` (install).

See [CLAUDE.md](CLAUDE.md) for the full architecture map and the public-repo safety checklist.

## License

MIT (see LICENSE).
