#!/usr/bin/env bash
# Phase 1.5 Runner: OS Hygiene & Host Hardening
# (Admin user creation + guarded root SSH lockdown now live in Phase 1 / 01_ssh.sh.)

PHASE1_5_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_hostname.sh
source "${PHASE1_5_DIR}/01_hostname.sh"
# shellcheck source=02_unattended_upgrades.sh
source "${PHASE1_5_DIR}/02_unattended_upgrades.sh"
# shellcheck source=03_timezone_ntp.sh
source "${PHASE1_5_DIR}/03_timezone_ntp.sh"
# shellcheck source=04_fail2ban.sh
source "${PHASE1_5_DIR}/04_fail2ban.sh"

# Backwards-compatible shim: `--phase 1.5 --only admin-user` still runs the admin user block
# (defined in phases/phase1/01_ssh.sh) when Phase 1 itself is not part of this run.
_phase1_5_admin_shim() {
  [[ -n "${ONLY_MODULES:-}" ]] || return 1
  should_run_module "admin-user" "admin" || return 1
  ! should_run_phase "1" "phase1"
}

phase1_5_has_selected_modules() {
  _phase1_5_admin_shim \
    || should_run_module "hostname" "host" \
    || should_run_module "unattended-upgrades" "upgrades" \
    || should_run_module "timezone" "ntp" "tz" \
    || should_run_module "fail2ban" "f2b"
}

run_phase1_5() {
  phase1_5_has_selected_modules || return 0

  log_section "PHASE 1.5: OS Hygiene & Host Hardening"

  if _phase1_5_admin_shim; then
    run_block_admin_user
  fi
  if should_run_module "hostname" "host"; then
    run_block_hostname
  fi
  if should_run_module "unattended-upgrades" "upgrades"; then
    run_block_unattended_upgrades
  fi
  if should_run_module "timezone" "ntp" "tz"; then
    run_block_timezone_ntp
  fi
  if should_run_module "fail2ban" "f2b"; then
    run_block_fail2ban
  fi
}
