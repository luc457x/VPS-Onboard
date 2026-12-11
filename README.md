# Debian 13 VPS Idempotent Installer (`VPS-Onboard`)

An idempotent, check-first, interactive Bash installer for **Debian 13 (`trixie`)** (8 GB RAM / 100 GB disk target), organized into modular phases (Phases 1–6) with a single entrypoint (`install.sh`). See [SPEC.md](SPEC.md) for the full technical specification.

## 1. How to Use (Quick Start on a Fresh VPS)

Choose the method that best fits your setup (in order of recommendation):

### Method 1 (Recommended — No Token Needed): SSH Agent Forwarding
If your local machine already has SSH key access to GitHub, forward your SSH agent when connecting to the VPS so `git clone` works with no token:

```bash
ssh -A root@<vps-ip>
git clone git@github.com:luc457x/VPS-Onboard.git /tmp/vps-onboard && sudo /tmp/vps-onboard/install.sh
```

### Method 2 (`curl` One-Liner with a Read-Only GitHub Token)
If `git` isn't installed on the VPS (or you don't want to use SSH agent forwarding), create a **Fine-Grained Personal Access Token** on GitHub (**Settings → Developer settings → Personal access tokens → Fine-grained tokens**):
- **Repository access:** Only select repositories → **`VPS-Onboard`**
- **Repository permissions:** **Contents → Read-only** (leave all other permissions as *No access*)

Then run this on your VPS — it pauses at `GitHub Token: `, hides what you paste, wipes the token from memory, and launches `install.sh` interactively:

```bash
read -rsp "GitHub Token: " GH_TOKEN && echo && \
rm -rf /tmp/vps-onboard && mkdir -p /tmp/vps-onboard && \
curl -fsSL -H "Authorization: Bearer $GH_TOKEN" \
  https://api.github.com/repos/luc457x/VPS-Onboard/tarball/master \
  | tar -xz --strip-components=1 -C /tmp/vps-onboard && \
unset GH_TOKEN && \
sudo /tmp/vps-onboard/install.sh
```

*(Optional cleanup after installation: `rm -rf /tmp/vps-onboard`.)*

### Method 3 (Optional Short `curl` URL via Public Loader)
If you prefer a short `curl -fsSL https://<your-short-url> | bash` command, host a small public loader script (containing no secrets) in a public Gist or repository that:
1. Prompts for `GH_TOKEN` from `/dev/tty`,
2. Downloads the private `VPS-Onboard` tarball into `/tmp/vps-onboard`,
3. Runs `sudo /tmp/vps-onboard/install.sh </dev/tty` and removes `/tmp/vps-onboard` on exit.

---

## 2. Architecture & Directory Layout

```text
/home/luc45/vps/
├── .env.example                            # Master config & prompt-override schema
├── install.sh                              # Single main orchestrator entrypoint
├── lib/
│   ├── common.sh                           # Safe .env parser, prompts, tz resolver, swap & CGNAT helpers
│   └── compose.sh                          # Compose rendering, validation & health-wait helpers
├── phases/
│   ├── phase1/                             # Phase 1: Base VPS Setup & Host Hardening
│   │   ├── run.sh
│   │   ├── 01_apt_upgrade.sh               # System apt-get update && apt-get upgrade
│   │   ├── 02_unattended_upgrades.sh       # Debian 13 trixie-security unattended-upgrades
│   │   ├── 03_hostname.sh                  # Optional RFC 1123 hostname + /etc/hosts 127.0.1.1 sync
│   │   ├── 04_timezone_ntp.sh              # VPS_TIMEZONE resolution + systemd-timesyncd
│   │   ├── 05_swap.sh                      # Dynamic RAM-based swap (1x, 1/2, or 1/4 RAM) & swappiness
│   │   ├── 06_disk_layout.sh               # OpenBot loop image (45G Linux reserve + auto remainder), /srv layout & .env
│   │   ├── 07_ssh.sh                       # Admin user (sudo, password required by default) -> SSH keys -> hardening -> root lock
│   │   ├── 08_network_firewall.sh          # Tailscale (signed APT repo), Tailscale DNS & UFW allow-list
│   │   └── 09_fail2ban.sh                  # systemd-backend sshd jail ignoring 100.64.0.0/10
│   ├── phase2/                             # Phase 2: Docker & Traefik
│   │   ├── run.sh
│   │   ├── 01_docker.sh                    # Docker CE + Compose, daemon.json local log driver, networks
│   │   ├── 02_traefik.sh                   # Traefik v3 detection ("Do Not Touch") & /srv/traefik scaffold (+ read-only docker-socket-proxy)
│   │   └── 03_traefik_hardening.sh         # Dynamic middlewares (tailscale-only@file, sec-headers@file) & DNS-01
│   ├── phase3/                             # Phase 3: Core Data, DNS & Observability
│   │   ├── run.sh
│   │   ├── 01_postgres_pgvector.sh         # PostgreSQL 16 + pgvector + pg_monitor role (internal-net)
│   │   ├── 02_redis.sh                     # Redis 7 with password auth & maxmemory guard (internal-net)
│   │   ├── 03_pihole.sh                    # Pi-hole DNS bound strictly to ${TAILSCALE_IP}:53
│   │   └── 04_prometheus_observability.sh  # Lean Prometheus (3d/2GB, 60s) + exporters + Tailscale remote_write
│   ├── phase4/                             # Phase 4: Application & AI Stack
│   │   ├── run.sh
│   │   ├── 01_windmill.sh                  # Windmill server + 1 worker + LSP (tailscale-only UI)
│   │   └── 02_openbot.sh                   # OpenBot container (4 GB max RAM + 2 GB max swap)
│   ├── phase5/                             # Phase 5: Automated Encrypted Cloudflare R2 Backups
│   │   ├── run.sh
│   │   ├── 01_restic_setup.sh              # Restic install, R2 repo init, backup & restore scripts
│   │   └── 02_backup_timer.sh              # systemd daily/weekly/monthly GFS timers + 4 GB->3 GB monthly cap guard
│   └── phase6/                             # Phase 6: Optional Interactive Agents CLI & Developer Tools
│       ├── run.sh
│       ├── 01_agents_cli.sh                # Per-tool interactive install/skip: Agy, Codex, ClaudeCode, herdr, tokless
│       └── 02_gdrive_mount.sh              # Optional rclone Google Drive FUSE mount (.agents) + OpenBot bind
├── examples/
│   └── local-observability-receiver/       # Local PC Prometheus remote_write receiver + Grafana stack
└── tests/
    └── test_in_docker.sh                   # Automated Debian 13 container test suite (Phases 1-5)
```

## 3. Usage

```bash
# List all phases and modules
./install.sh --list

# Dry-run inspection (safe, makes no changes)
sudo ./install.sh --dry-run

# Interactive run (all phases)
sudo ./install.sh

# Run a single phase (1, 2, 3, 4, 5, 6)
sudo ./install.sh --phase 1
sudo ./install.sh --phase 2
sudo ./install.sh --phase 3
sudo ./install.sh --phase 4
sudo ./install.sh --phase 5
sudo ./install.sh --phase 6

# Run specific modules (across any phase)
sudo ./install.sh --only ssh,swap
sudo ./install.sh --only docker,traefik,traefik-hardening
sudo ./install.sh --only postgres,redis,pihole,prometheus
sudo ./install.sh --only windmill,openbot
sudo ./install.sh --only backup,backup-timer
sudo ./install.sh --only agents-cli,gdrive

# Pure automated / unattended run (honors /srv/infra/.env; auto-skips Phase 6 Agents CLI)
sudo ./install.sh --non-interactive --skip-agents-cli
```

### Reconfiguring an Existing Server & Safe Cleanup
`install.sh` doubles as an interactive server reconfiguration tool:
- In interactive mode, already-configured phases and parts are **never silently skipped** — each reports `[OK]` and prompts `[y/N]` to reconfigure (defaulting to `N` to keep existing config untouched).
- In `--non-interactive` and `--dry-run` modes, already-configured parts remain untouched (safe for automation and inspection).
- Before modifying any config file during reconfiguration, the previous version is archived safely under `/srv/infra/.reconfig-archives/` (`chmod 700`, keeping the latest `VPS_RECONFIG_KEEP_ARCHIVES=3` per component) or inline `.bak.*` (keeping `VPS_KEEP_INLINE_BACKUPS=1`), never leaving backup clutter in live drop-in directories (`/etc/apt/apt.conf.d`, `/etc/systemd/system`, `/srv/traefik/dynamic`, etc.).
- After validation succeeds, obsolete config/secret files (such as unused DNS provider tokens, stale `.dns-records-synced` stamps, or disabled `remote_write_password` files) and older archives are safely pruned, while persistent data (`pgdata`, Redis AOF, Pi-hole config, Prometheus TSDB, OpenBot workspace, `acme.json`, and `/srv/infra/.env`) is strictly protected.

## 4. Secrets & `.env`

No secrets are embedded in any script:
- On first run, `install.sh` copies `.env.example` to `/srv/infra/.env` (`chmod 600`) and replaces every `CHANGE_ME_*` placeholder with a cryptographic random hex secret (`openssl rand -hex 24`). Subsequent runs append newly added keys from `.env.example` without overwriting existing values.
- The non-root admin user (`ADMIN_USER`, default `deploy`) requires a sudo password by default (`ADMIN_SUDO_NOPASSWD=false`) and is **not** added to the `docker` group by default (`ADMIN_DOCKER_GROUP=false`; use `sudo docker`). Adding a user to the `docker` group is equivalent to passwordless root on the host and is strictly opt-in.
- Service modules generate scoped `.env` files (`chmod 600`) under `/srv/traefik/.env`, `/srv/data/postgres/.env`, `/srv/data/redis/.env`, `/srv/infra/pihole/.env`, `/srv/infra/prometheus/.env`, `/srv/windmill/.env`, and `/srv/openbot/.env`.
- Observability uses split retention: lean Prometheus (`3d` / `2GB` local TSDB, `60s` scrape, no Grafana on VPS) pushes via `remote_write` over Tailscale to a local PC receiver (see `examples/local-observability-receiver/`).

## 5. Post-Run Verification Checklist

```bash
# Phase 1: APT, Hostname, Timezone, Swap, Disk, SSH, Tailscale, UFW, Fail2ban
sudo sshd -t && sudo sshd -T | grep -E '^(passwordauthentication|pubkeyauthentication|permitrootlogin) '
tailscale status
sudo ufw status verbose
swapon --show && free -h
df -h && ls -la /srv
sudo fail2ban-client status sshd

# Phase 2, 3, 4 & 5: Docker, Traefik, Data, Observability, Apps & Backups
systemctl is-active docker
docker info --format '{{.LoggingDriver}}'
docker network ls | grep -E 'traefik-net|internal-net'
docker ps --format 'table {{.Names}}\t{{.Status}}'
ss -tulpn | grep -E ':(53|80|443|9090)\b'
systemctl list-timers 'vps-backup-*.timer'
```

## 6. Automated Container Test Suite

```bash
./tests/test_in_docker.sh
```
