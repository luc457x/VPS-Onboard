#!/usr/bin/env bash
# Main VPS Installer Orchestrator for Debian 13 (8 GB RAM, 100 GB disk).
# Coordinates modular phases under phases/phase1/ and phases/phase2/.
# Safe to re-run repeatedly on both clean and partially configured systems.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
FORCE_INTERACTIVE="${FORCE_INTERACTIVE:-0}"
ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
ONLY_PHASES=""
ONLY_MODULES=""
LIST_ONLY=0

usage() {
  cat <<'EOF'
Usage: install.sh [OPTIONS]

Idempotent, interactive Debian 13 VPS installer.

Options:
  --phase <phases>      Comma-separated phases to run (1, 2, phase1, phase2). Default: all.
  --only <modules>      Comma-separated modules to run:
                          Phase 1: 1|ssh, 2|network, 3|swap, 4|disk
                          Phase 2: 5|docker (or docker-engine, log-driver, networks), 6|traefik
  --dry-run             Inspect current state and show what would be prompted, without modifying anything.
  --non-interactive     Do not prompt; automatically skip any unconfigured/optional changes (safe default).
  --force-interactive   Prompt even if stdin is not a TTY (useful for automated interactive testing).
  --env-file <path>     Path to shared .env file (default: /srv/infra/.env).
  --list                List available phases and modules and exit.
  -h, --help            Show this help message and exit.
EOF
}

print_phases_list() {
  cat <<'EOF'
Available Phases & Modules:
  phase1 (1) — Base VPS Setup
    - 1, ssh          SSH GitHub public-key import, anti-lockout guard & hardening
    - 2, network      Tailscale install/up, Tailscale DNS & UFW allow-list
    - 3, swap         Dynamic RAM-based swap (1/2 or 1/4 RAM), fstab & vm.swappiness
    - 4, disk         Hermes loop-image isolation (3x10G), /srv layout & .env
  phase2 (2) — Docker & Traefik
    - 5, docker       Docker Engine + Compose, daemon.json local log driver & shared networks
                      (granular: docker-engine, log-driver, networks)
    - 6, traefik      Traefik v3 detection ("do not touch") & optional /srv/traefik scaffold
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

export DRY_RUN NON_INTERACTIVE FORCE_INTERACTIVE ENV_FILE

should_run_phase() {
  local num="$1"
  local name="$2"
  if [[ -z "$ONLY_PHASES" ]]; then
    return 0
  fi
  local item
  local IFS=','
  for item in $ONLY_PHASES; do
    if [[ "$item" == "$num" || "$item" == "$name" ]]; then
      return 0
    fi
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
# shellcheck source=phases/phase1/run.sh
source "${SCRIPT_DIR}/phases/phase1/run.sh"
# shellcheck source=phases/phase2/run.sh
source "${SCRIPT_DIR}/phases/phase2/run.sh"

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

if should_run_phase "1" "phase1"; then
  run_phase1
fi

if should_run_phase "2" "phase2"; then
  run_phase2
fi

log_section "Installation Summary"
printf '  [OK]   %d\n' "$COUNT_OK"
printf '  [RUN]  %d\n' "$COUNT_RUN"
printf '  [SKIP] %d\n' "$COUNT_SKIP"
printf '  [WARN] %d\n' "$COUNT_WARN"
printf '  [ERR]  %d\n' "$COUNT_ERR"

if [[ "$COUNT_ERR" -gt 0 ]]; then
  exit 1
fi
exit 0
