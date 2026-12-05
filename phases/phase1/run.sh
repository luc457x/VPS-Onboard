#!/usr/bin/env bash
# Phase 1 Runner: Base VPS Setup (SSH, Tailscale/UFW, Swap, Disk Isolation & /srv Layout)

PHASE1_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_ssh.sh
source "${PHASE1_DIR}/01_ssh.sh"
# shellcheck source=02_network_firewall.sh
source "${PHASE1_DIR}/02_network_firewall.sh"
# shellcheck source=03_swap.sh
source "${PHASE1_DIR}/03_swap.sh"
# shellcheck source=04_disk_layout.sh
source "${PHASE1_DIR}/04_disk_layout.sh"

phase1_has_selected_modules() {
  should_run_module "1" "ssh" \
    || should_run_module "admin-user" "admin" \
    || should_run_module "2" "network" \
    || should_run_module "3" "swap" \
    || should_run_module "4" "disk"
}

run_phase1() {
  phase1_has_selected_modules || return 0

  log_section "PHASE 1: Base VPS Setup"

  if should_run_module "1" "ssh"; then
    run_block_ssh
  elif should_run_module "admin-user" "admin"; then
    run_block_admin_user
  fi
  if should_run_module "2" "network"; then
    run_block_network_firewall
  fi
  if should_run_module "3" "swap"; then
    run_block_swap
  fi
  if should_run_module "4" "disk"; then
    run_block_disk_layout
  fi
}
