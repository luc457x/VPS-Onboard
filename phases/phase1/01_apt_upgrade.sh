#!/usr/bin/env bash
# Phase 1 Block 1: System APT Update & Upgrade
# - Runs `apt-get update` and non-interactive `apt-get upgrade` with safe conffile defaults
# - Idempotent via stamp file + simulated upgrade check (`apt-get -s upgrade`)

APT_UPGRADE_STAMP="${APT_UPGRADE_STAMP:-/var/lib/apt/vps-onboard-upgraded}"

apt_upgrade_check() {
  cmd_exists apt-get || return 1
  [[ -f "$APT_UPGRADE_STAMP" ]] || return 1
  LC_ALL=C apt-get -s upgrade 2>/dev/null | grep -Eq '^0 upgraded, 0 newly installed'
}

apt_upgrade_status() {
  if ! cmd_exists apt-get; then
    log_info "apt-get is not available."
    return 0
  fi
  if [[ ! -f "$APT_UPGRADE_STAMP" ]]; then
    log_info "System APT update & upgrade has not been run yet."
    return 0
  fi
  local summary=""
  summary="$(LC_ALL=C apt-get -s upgrade 2>/dev/null | grep -E '^[0-9]+ upgraded,' | tail -n 1 || true)"
  if [[ -n "$summary" ]]; then
    log_info "Pending APT updates: ${summary}"
  else
    log_info "System APT packages may have pending updates."
  fi
}

apt_upgrade_apply() {
  if ! cmd_exists apt-get; then
    log_err "apt-get not found."
    return 1
  fi

  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -qq \
    -o Dpkg::Options::="--force-confdef" \
    -o Dpkg::Options::="--force-confold" || return 1

  mkdir -p "$(dirname "$APT_UPGRADE_STAMP")" 2>/dev/null || true
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$APT_UPGRADE_STAMP" 2>/dev/null || true
  return 0
}

run_block_apt_upgrade() {
  log_section "Phase 1 Block 1: System APT Update & Upgrade"

  run_check_or_prompt_env \
    "ENABLE_APT_UPGRADE" \
    "System APT update & upgrade" \
    apt_upgrade_check \
    apt_upgrade_status \
    "Run 'apt-get update && apt-get upgrade' now?" \
    "Skip if OS packages are already up to date or managed externally." \
    apt_upgrade_apply
}
