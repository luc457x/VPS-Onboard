#!/usr/bin/env bash
# Phase 5 Runner: Automated Encrypted Cloudflare R2 Backups

PHASE5_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_restic_setup.sh
source "${PHASE5_DIR}/01_restic_setup.sh"
# shellcheck source=02_backup_timer.sh
source "${PHASE5_DIR}/02_backup_timer.sh"

phase5_has_selected_modules() {
  should_run_module "backup" "restic" "backup-setup" "backup-timer" "timer"
}

run_phase5() {
  phase5_has_selected_modules || return 0

  log_section "PHASE 5: Automated Encrypted Cloudflare R2 Backups"

  if should_run_module "backup" "restic" "backup-setup"; then
    run_block_restic_setup
  fi
  if should_run_module "backup" "backup-timer" "timer"; then
    run_block_backup_timer
  fi
}
