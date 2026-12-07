#!/usr/bin/env bash
# Phase 1 Runner: Base VPS Setup & Host Hardening
# Order: apt-upgrade -> unattended-upgrades -> hostname -> timezone -> swap -> disk -> ssh -> network -> fail2ban

PHASE1_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_apt_upgrade.sh
source "${PHASE1_DIR}/01_apt_upgrade.sh"
# shellcheck source=02_unattended_upgrades.sh
source "${PHASE1_DIR}/02_unattended_upgrades.sh"
# shellcheck source=03_hostname.sh
source "${PHASE1_DIR}/03_hostname.sh"
# shellcheck source=04_timezone_ntp.sh
source "${PHASE1_DIR}/04_timezone_ntp.sh"
# shellcheck source=05_swap.sh
source "${PHASE1_DIR}/05_swap.sh"
# shellcheck source=06_disk_layout.sh
source "${PHASE1_DIR}/06_disk_layout.sh"
# shellcheck source=07_ssh.sh
source "${PHASE1_DIR}/07_ssh.sh"
# shellcheck source=08_network_firewall.sh
source "${PHASE1_DIR}/08_network_firewall.sh"
# shellcheck source=09_fail2ban.sh
source "${PHASE1_DIR}/09_fail2ban.sh"

phase1_has_selected_modules() {
  should_run_module "apt-upgrade" "apt" "upgrade" \
    || should_run_module "unattended-upgrades" "upgrades" \
    || should_run_module "hostname" "host" \
    || should_run_module "timezone" "ntp" "tz" \
    || should_run_module "3" "swap" \
    || should_run_module "4" "disk" \
    || should_run_module "1" "ssh" \
    || should_run_module "admin-user" "admin" \
    || should_run_module "2" "network" \
    || should_run_module "fail2ban" "f2b"
}

run_phase1() {
  phase1_has_selected_modules || return 0

  log_section "PHASE 1: Base VPS Setup & Host Hardening"

  if should_run_module "apt-upgrade" "apt" "upgrade"; then
    run_block_apt_upgrade
  fi
  if should_run_module "unattended-upgrades" "upgrades"; then
    run_block_unattended_upgrades
  fi
  if should_run_module "hostname" "host"; then
    run_block_hostname
  fi
  if should_run_module "timezone" "ntp" "tz"; then
    run_block_timezone_ntp
  fi
  if should_run_module "3" "swap"; then
    run_block_swap
  fi
  if should_run_module "4" "disk"; then
    run_block_disk_layout
  fi
  if should_run_module "1" "ssh"; then
    run_block_ssh
  elif should_run_module "admin-user" "admin"; then
    run_block_admin_user
  fi
  if should_run_module "2" "network"; then
    run_block_network_firewall
  fi
  if should_run_module "fail2ban" "f2b"; then
    run_block_fail2ban
  fi
}
