# Debian 13 VPS Idempotent Installer

An idempotent, check-first, interactive Bash installer for a **Debian 13 (`trixie`)** VPS (**8 GB RAM**, **100 GB disk**), organized into modular phases with a single entrypoint (`install.sh`).

## 1. Architecture & Directory Layout

```text
/home/luc45/vps/
├── install.sh                       # Single main orchestrator entrypoint
├── lib/
│   └── common.sh                    # Shared logging, prompting, fstab & .env helpers
├── phases/
│   ├── phase1/                      # Phase 1: Base VPS Setup
│   │   ├── run.sh
│   │   ├── 01_ssh.sh                # GitHub SSH key import, anti-lockout guard & hardening
│   │   ├── 02_network_firewall.sh   # Tailscale, Tailscale DNS & UFW allow-list
│   │   ├── 03_swap.sh               # Dynamic RAM-based swap (1/2 or 1/4 RAM) & swappiness
│   │   └── 04_disk_layout.sh        # Hermes loop images (3x10G), /srv layout & .env
│   └── phase2/                      # Phase 2: Docker & Traefik
│       ├── run.sh
│       ├── 01_docker.sh             # Docker CE + Compose, daemon.json local log driver, networks
│       └── 02_traefik.sh            # Traefik v3 multi-signal detection & /srv/traefik scaffold
└── tests/
    └── test_in_docker.sh            # Automated Debian 13 container test suite
```

## 2. Usage

```bash
# List all phases and modules
./install.sh --list

# Dry-run inspection (safe, makes no changes)
sudo ./install.sh --dry-run

# Interactive run (all phases)
sudo ./install.sh

# Run a single phase
sudo ./install.sh --phase 1
sudo ./install.sh --phase 2

# Run specific modules (across any phase)
sudo ./install.sh --only ssh,swap
sudo ./install.sh --only docker,traefik
sudo ./install.sh --only log-driver,networks

# Non-interactive check-only run (declines all unconfigured prompts safely)
sudo ./install.sh --non-interactive
```

## 3. Secrets & `.env`

No secrets are embedded in any script:
- Phase 1 (`04_disk_layout.sh`) creates `/srv/infra/.env` with `chmod 600` only if missing (`TRAEFIK_ACME_EMAIL`, `TRAEFIK_DOMAIN`, `TAILSCALE_AUTHKEY`, `POSTGRES_PASSWORD`, `WINDMILL_SECRET`).
- Phase 2 (`02_traefik.sh`) creates `/srv/traefik/.env` with `chmod 600` only if missing (`ACME_EMAIL=`).

## 4. Post-Run Verification Checklist

```bash
# Phase 1: SSH, Tailscale, UFW, Swap, Disk
sudo sshd -t && sudo sshd -T | grep -E '^(passwordauthentication|pubkeyauthentication) '
tailscale status
sudo ufw status verbose
swapon --show && free -h
df -h && ls -la /srv

# Phase 2: Docker service, log-driver, networks, Traefik & ports 80/443
systemctl is-active docker
docker info --format '{{.LoggingDriver}}'
cat /etc/docker/daemon.json
docker network ls | grep -E 'traefik-net|internal-net'
docker ps -a --filter name=traefik
ls -la /srv/traefik /srv/traefik/conf /srv/traefik/acme
ss -tulpn | grep -E ':(80|443)\b'
```

## 5. Automated Container Test Suite

```bash
./tests/test_in_docker.sh
```
