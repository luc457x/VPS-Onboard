# Debian 13 VPS Idempotent Installer

An idempotent, check-first, interactive Bash installer for **Debian 13 (`trixie`)**, organized into modular phases with a single entrypoint (`install.sh`).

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

## 3. Usage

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

## 4. Secrets & `.env`

No secrets are embedded in any script:
- Phase 1 (`04_disk_layout.sh`) creates `/srv/infra/.env` with `chmod 600` only if missing (`TRAEFIK_ACME_EMAIL`, `TRAEFIK_DOMAIN`, `TAILSCALE_AUTHKEY`, `POSTGRES_PASSWORD`, `WINDMILL_SECRET`).
- Phase 2 (`02_traefik.sh`) creates `/srv/traefik/.env` with `chmod 600` only if missing (`ACME_EMAIL=`).

## 5. Post-Run Verification Checklist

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

## 6. Automated Container Test Suite

```bash
./tests/test_in_docker.sh
```
