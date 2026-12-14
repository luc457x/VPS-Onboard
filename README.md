# VPS-Onboard (Debian 13)

Idempotent, check-first Bash installer and reconfiguration CLI (`config` / `vps-onboard`) for **Debian 13 (`trixie`)**. See [SPEC.md](SPEC.md) for architecture, Compose blueprints, resource math, and verification details; see [SECURITY_REPORT.md](SECURITY_REPORT.md), [BACKLOG.md](BACKLOG.md), and [examples/](examples/README.md) for security status, roadmap, and the local observability receiver.

## Quick Start

**Install persistent `config` CLI (zero `/tmp` clutter, no `git` or token required):**

```bash
curl -fsSL https://raw.githubusercontent.com/luc457x/VPS-Onboard/master/bootstrap.sh | sudo bash
```

**Via `git clone`:**

```bash
git clone https://github.com/luc457x/VPS-Onboard.git && cd VPS-Onboard && sudo ./install.sh
```

Once installed, run `config` (or `vps-onboard`) from anywhere on the server.

## Usage

```bash
config                                              # Open interactive TUI menu (Full Installation pre-selected)
config --no-menu                                    # Run linear full installation directly (Phases 1–6)
config --list                                       # List phases and module aliases
config --dry-run                                    # Inspect current state without changes
config --phase 1                                    # Run a specific phase (1–6)
config --only ssh,swap                              # Run specific modules across any phase
config --only docker,traefik,traefik-hardening
config --update                                     # Self-update `config` CLI from GitHub
config --non-interactive --skip-agents-cli          # Unattended run using /srv/infra/.env
```

*(Running `./install.sh` directly supports all the same flags and automatically installs/syncs `/usr/local/bin/config` on interactive root runs.)*

## Phases

| Phase | Scope |
| :--- | :--- |
| **1** | APT upgrade, unattended-upgrades, hostname, timezone/NTP, swap, disk layout, SSH/sudo hardening, Tailscale, UFW, Fail2ban |
| **2** | Docker Engine + `local` log driver + networks, Traefik v3 (non-root) + read-only socket proxy, middlewares/TLS, Hostinger/Cloudflare DNS records |
| **3** | PostgreSQL 16 + `pgvector`, Redis 7, Pi-hole DNS (`${TAILSCALE_IP}:53`), Prometheus + exporters (`remote_write` over Tailscale) |
| **4** | Windmill (server + 2 workers), OpenBot (+ optional DinD sidecar) |
| **5** | Encrypted Cloudflare R2 backups via `restic` (with interactive cleanup when existing snapshots are detected) + systemd daily/weekly/monthly GFS timers |
| **6** | Optional interactive Agent CLIs (`agy`, `codex`, `claude`, `herdr`, `tokless`) and `rclone` Google Drive mount |

## Configuration & Re-running

- **Config & Secrets:** First run copies [.env.example](.env.example) to `/srv/infra/.env` (`chmod 600`) and replaces `CHANGE_ME_*` placeholders with random secrets; subsequent runs append new keys without overwriting existing values. Precedence: caller env > `/srv/infra/.env` > defaults.
- **Safe Reconfiguration:** Re-running `config` interactively prompts `[y/N]` on already-configured modules (default `N`), archiving previous configs under `/srv/infra/.reconfig-archives/` (`chmod 700`) while preserving persistent data.
- **Deep Dive:** Full module specs, `.env` schema, resource budgets, and post-run checks live in [SPEC.md](SPEC.md).

## Tests & Lint

```bash
shellcheck -S warning install.sh bootstrap.sh install-keys.sh lib/*.sh phases/*/*.sh
./tests/test_in_docker.sh
```
