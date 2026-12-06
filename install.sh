#!/usr/bin/env bash
# Main VPS Installer Orchestrator for Debian 13 (8 GB RAM, 100 GB disk).
# Coordinates modular phases under phases/phase1/, phase1_5/, phase2/, phase3/, phase4/, phase5/, phase6/.
# Safe to re-run repeatedly on both clean and partially configured systems.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
FORCE_INTERACTIVE="${FORCE_INTERACTIVE:-0}"
SKIP_AGENTS_CLI="${SKIP_AGENTS_CLI:-0}"
ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
ONLY_PHASES=""
ONLY_MODULES=""
LIST_ONLY=0

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Idempotent, interactive Debian 13 VPS installer and reconfiguration tool.
In interactive mode, already-configured parts prompt [y/N] to reconfigure and
safely archive/clean older config files without touching persistent data.

Options:
  --phase <phases>      Comma-separated phases to run (1, 1.5, 2, 3, 4, 5, 6, phase1..phase6). Default: all.
  --only <modules>      Comma-separated modules to run:
                          Phase 1:   1|ssh, admin-user, 2|network, 3|swap, 4|disk
                          Phase 1.5: hostname, unattended-upgrades, timezone, fail2ban
                          Phase 2:   5|docker (docker-engine, log-driver, networks), 6|traefik, traefik-hardening, dns-records
                          Phase 3:   postgres, redis, pihole, prometheus
                          Phase 4:   windmill, jev, openbot
                          Phase 5:   backup (restic, backup-timer)
                          Phase 6:   agents-cli (cli, agents), gdrive (rclone, drive)
  --dry-run             Inspect current state and show what would be prompted, without modifying anything.
  --non-interactive     Do not prompt; automatically skip any unconfigured/optional changes (safe default; skips Phase 6).
  --force-interactive   Prompt even if stdin is not a TTY (useful for automated interactive testing).
  --skip-agents-cli     Unconditionally skip Phase 6 (Agents CLI) even if ENABLE_AGENTS_CLI=yes (pure automated installs).
  --env-file <path>     Path to shared .env file (default: /srv/infra/.env).
  --list                List available phases and modules and exit.
  -h, --help            Show this help message and exit.
EOF
}

print_phases_list() {
  cat <<'EOF'
Available Phases & Modules:
  phase1 (1) — Base VPS Setup
    - 1, ssh                  Admin user (sudo/docker) → SSH key import → key-only hardening → guarded root lock
    - admin-user (admin)      Standalone: admin user provisioning + guarded root SSH lockdown
    - 2, network              Tailscale install/up, Tailscale DNS & UFW allow-list
    - 3, swap                 Dynamic RAM-based swap (1x, 1/2, or 1/4 RAM), fstab & vm.swappiness
    - 4, disk                 OpenBot loop-image isolation (auto remainder after 45G Linux reserve), /srv layout & .env
  phase1.5 (1.5) — OS Hygiene & Host Hardening
    - hostname (host)         Optional RFC 1123 hostname (hostnamectl + /etc/hosts 127.0.1.1 sync)
    - unattended-upgrades     Debian 13 trixie-security unattended-upgrades
    - timezone (ntp, tz)      VPS_TIMEZONE resolution + systemd-timesyncd
    - fail2ban (f2b)          systemd-backend sshd jail ignoring Tailscale CGNAT
  phase2 (2) — Docker & Traefik
    - 5, docker               Docker Engine + Compose, daemon.json local log driver & shared networks
                              (granular: docker-engine, log-driver, networks)
    - 6, traefik              Traefik v3 detection ("do not touch") & optional /srv/traefik scaffold
    - traefik-hardening       Dynamic middlewares (tailscale-only@file, sec-headers@file) & Hostinger/Cloudflare/Tailscale TLS
    - dns-records (dns-sync)  Automatic Tailscale DNS A records via Hostinger or Cloudflare API
  phase3 (3) — Core Data & DNS Infrastructure
    - postgres (pgvector, pg) PostgreSQL 16 + pgvector on internal-net (8 GB tuned)
    - redis                   Redis 7 with password auth & maxmemory guard on internal-net
    - pihole (dns)            Pi-hole DNS bound strictly to ${TAILSCALE_IP}:53
    - prometheus (metrics)    Prometheus + exporters (3d/2GB local + Tailscale remote_write)
  phase4 (4) — Application & AI Stack
    - windmill                Windmill server + 1 worker + LSP (tailscale-only UI)
    - jev (embeddings)        JEV local embeddings (internal-net only)
    - openbot (bot)           OpenBot container (4 GB max RAM + 2 GB max swap)
  phase5 (5) — Automated Encrypted Cloudflare R2 Backups
    - backup (restic)         Install restic, deploy backup/restore scripts & init R2 repo
    - backup-timer (timer)    systemd daily/weekly/monthly timers + 4 GB->3 GB monthly cap guard
  phase6 (6) — Optional Interactive Agents CLI & Developer Tools
    - agents-cli (cli)        Per-tool interactive install/skip: Agy, Codex, Claude Code, herdr, tokless
    - gdrive (rclone, drive)  rclone Google Drive FUSE mount (.agents folder) + OpenBot /workspace/gdrive bind
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --phase)
      if [[ $# -lt 2 ]]; then
        printf 'Error: --phase requires an argument.\n' >&2
        exit 2
      fi
      ONLY_PHASES="$2"
      shift 2
      ;;
    --only)
      if [[ $# -lt 2 ]]; then
        printf 'Error: --only requires an argument.\n' >&2
        exit 2
      fi
      ONLY_MODULES="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --non-interactive)
      NON_INTERACTIVE=1
      shift
      ;;
    --force-interactive)
      FORCE_INTERACTIVE=1
      shift
      ;;
    --skip-agents-cli)
      SKIP_AGENTS_CLI=1
      shift
      ;;
    --env-file)
      if [[ $# -lt 2 ]]; then
        printf 'Error: --env-file requires a path.\n' >&2
        exit 2
      fi
      ENV_FILE="$2"
      shift 2
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Error: Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$LIST_ONLY" == "1" ]]; then
  print_phases_list
  exit 0
fi

export DRY_RUN NON_INTERACTIVE FORCE_INTERACTIVE SKIP_AGENTS_CLI ENV_FILE

should_run_phase() {
  if [[ -z "$ONLY_PHASES" ]]; then
    return 0
  fi
  local alias item
  local IFS=','
  for alias in "$@"; do
    for item in $ONLY_PHASES; do
      if [[ "$item" == "$alias" ]]; then
        return 0
      fi
    done
  done
  return 1
}

should_run_module() {
  if [[ -z "$ONLY_MODULES" ]]; then
    return 0
  fi
  local alias item
  local IFS=','
  for alias in "$@"; do
    for item in $ONLY_MODULES; do
      if [[ "$item" == "$alias" ]]; then
        return 0
      fi
    done
  done
  return 1
}

# Source shared helpers and phase runners
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/cleanup.sh
source "${SCRIPT_DIR}/lib/cleanup.sh"
# shellcheck source=lib/compose.sh
source "${SCRIPT_DIR}/lib/compose.sh"
# shellcheck source=phases/phase1/run.sh
source "${SCRIPT_DIR}/phases/phase1/run.sh"
# shellcheck source=phases/phase1_5/run.sh
source "${SCRIPT_DIR}/phases/phase1_5/run.sh"
# shellcheck source=phases/phase2/run.sh
source "${SCRIPT_DIR}/phases/phase2/run.sh"
# shellcheck source=phases/phase3/run.sh
source "${SCRIPT_DIR}/phases/phase3/run.sh"
# shellcheck source=phases/phase4/run.sh
source "${SCRIPT_DIR}/phases/phase4/run.sh"
# shellcheck source=phases/phase5/run.sh
source "${SCRIPT_DIR}/phases/phase5/run.sh"
# shellcheck source=phases/phase6/run.sh
source "${SCRIPT_DIR}/phases/phase6/run.sh"

# Enforce root unless --dry-run
if [[ "${EUID:-$(id -u)}" -ne 0 && "$DRY_RUN" != "1" ]]; then
  log_err "install.sh must be run as root (or pass --dry-run to inspect)."
  exit 1
fi

# OS check (warn only, never hard-fail on minor derivatives)
if [[ -f /etc/os-release ]]; then
  os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
  os_ver="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
  os_codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")"
  if [[ "$os_id" == "debian" && ( "$os_ver" == "13" || "$os_codename" == "trixie" ) ]]; then
    log_ok "Detected OS: Debian 13 (${os_codename:-trixie})."
  else
    log_warn "Detected OS '${os_id} ${os_ver} (${os_codename})' — target OS is Debian 13 (trixie)."
  fi
else
  log_warn "/etc/os-release not found; cannot verify Debian 13."
fi

# Load / provision master .env safely
if [[ "$DRY_RUN" != "1" ]]; then
  ensure_env_file "$ENV_FILE"
  load_env_file "$ENV_FILE"
else
  if [[ -f "$ENV_FILE" ]]; then
    load_env_file "$ENV_FILE"
  elif [[ -f "$ENV_EXAMPLE_FILE" ]]; then
    load_env_file "$ENV_EXAMPLE_FILE"
  fi
fi

if should_run_phase "1" "phase1"; then
  run_phase1
fi

if should_run_phase "1.5" "phase1.5" "phase1_5"; then
  run_phase1_5
fi

if should_run_phase "2" "phase2"; then
  run_phase2
fi

if should_run_phase "3" "phase3"; then
  run_phase3
fi

if should_run_phase "4" "phase4"; then
  run_phase4
fi

if should_run_phase "5" "phase5"; then
  run_phase5
fi

if should_run_phase "6" "phase6"; then
  run_phase6
fi

cleanup_post_reconfigure_summary

log_section "Installation Summary"
printf '  [OK]   %d\n' "$COUNT_OK"
printf '  [RUN]  %d\n' "$COUNT_RUN"
printf '  [SKIP] %d\n' "$COUNT_SKIP"
printf '  [WARN] %d\n' "$COUNT_WARN"
printf '  [ERR]  %d\n' "$COUNT_ERR"
if [[ "${COUNT_CLEANED:-0}" -gt 0 ]]; then
  printf '  [CLN]  %d\n' "$COUNT_CLEANED"
fi

if [[ "$COUNT_ERR" -gt 0 ]]; then
  exit 1
fi
exit 0
