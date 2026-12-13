# VPS-Onboard (Debian 13)

Idempotent, check-first Bash installer and reconfiguration tool for **Debian 13 (`trixie`)**. See [SPEC.md](SPEC.md) for architecture, Compose blueprints, resource math, and verification details; see [SECURITY_REPORT.md](SECURITY_REPORT.md), [BACKLOG.md](BACKLOG.md), and [examples/](examples/README.md) for security status, roadmap, and the local observability receiver.

## Quick Start

**Via `curl` (no `git` or token required):**

```bash
rm -rf /tmp/vps-onboard && mkdir -p /tmp/vps-onboard && \
curl -fsSL https://github.com/luc457x/VPS-Onboard/archive/refs/heads/master.tar.gz \
  | tar -xz --strip-components=1 -C /tmp/vps-onboard && \
sudo /tmp/vps-onboard/install.sh
```

**Via `git clone`:**

```bash
git clone https://github.com/luc457x/VPS-Onboard.git /tmp/vps-onboard && sudo /tmp/vps-onboard/install.sh
```

## Usage

```bash
./install.sh --list                                # List phases and module aliases
sudo ./install.sh --dry-run                        # Inspect current host state without changes
sudo ./install.sh                                  # Interactive run (all phases; [y/N] on existing configs)
sudo ./install.sh --phase 1                        # Run a specific phase (1–6)
sudo ./install.sh --only ssh,swap                  # Run specific modules across any phase
sudo ./install.sh --only docker,traefik,traefik-hardening
sudo ./install.sh --non-interactive --skip-agents-cli  # Unattended run using /srv/infra/.env
```

## Phases

| Phase | Scope |
| :--- | :--- |
| **1** | APT upgrade, unattended-upgrades, hostname, timezone/NTP, swap, disk layout, SSH/sudo hardening, Tailscale, UFW, Fail2ban |
| **2** | Docker Engine + `local` log driver + networks, Traefik v3 (non-root) + read-only socket proxy, middlewares/TLS, Hostinger/Cloudflare DNS records |
| **3** | PostgreSQL 16 + `pgvector`, Redis 7, Pi-hole DNS (`${TAILSCALE_IP}:53`), Prometheus + exporters (`remote_write` over Tailscale) |
| **4** | Windmill (server + 2 workers), OpenBot (+ operational DinD sidecar) |
| **5** | Encrypted Cloudflare R2 backups via `restic` + systemd daily/weekly/monthly GFS timers |
| **6** | Optional interactive Agent CLIs (`agy`, `codex`, `claude`, `herdr`, `tokless`) and `rclone` Google Drive mount |

## Configuration & Re-running

- **Config & Secrets:** First run copies [.env.example](.env.example) to `/srv/infra/.env` (`chmod 600`) and replaces `CHANGE_ME_*` placeholders with random secrets; subsequent runs append new keys without overwriting existing values. Precedence: caller env > `/srv/infra/.env` > defaults.
- **Safe Reconfiguration:** Re-running `install.sh` interactively prompts `[y/N]` on already-configured modules (default `N`), archiving previous configs under `/srv/infra/.reconfig-archives/` (`chmod 700`) while preserving persistent data.
- **Deep Dive:** Full module specs, `.env` schema, resource budgets, and post-run checks live in [SPEC.md](SPEC.md).

## Tests

```bash
./tests/test_in_docker.sh
```
