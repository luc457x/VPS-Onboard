#!/usr/bin/env bash
# Phase 6 Runner: Optional Interactive Agents CLI & Developer Tools

PHASE6_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_agents_cli.sh
source "${PHASE6_DIR}/01_agents_cli.sh"
# shellcheck source=02_gdrive_mount.sh
source "${PHASE6_DIR}/02_gdrive_mount.sh"

phase6_has_selected_modules() {
  should_run_module "agents-cli" "cli" "agents" \
    || should_run_module "gdrive" "rclone" "drive"
}

run_phase6() {
  phase6_has_selected_modules || return 0

  log_section "PHASE 6: Optional Interactive Agents CLI & Developer Tools"

  if should_run_module "agents-cli" "cli" "agents"; then
    run_block_agents_cli
  fi
  if should_run_module "gdrive" "rclone" "drive"; then
    run_block_gdrive_mount
  fi
}
