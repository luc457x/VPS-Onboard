#!/usr/bin/env bash
# Phase 1.5 Block 2: Unattended Security Upgrades (Debian 13 Trixie)
# - Installs unattended-upgrades, apt-listchanges, bsd-mailx
# - Configures /etc/apt/apt.conf.d/52vps-onboard-security for Debian-Security
# - Enables unattended-upgrades.service when systemd is active

UNATTENDED_CONF_FILE="${UNATTENDED_CONF_FILE:-/etc/apt/apt.conf.d/52vps-onboard-security}"
APT_AUTO_UPGRADES_FILE="${APT_AUTO_UPGRADES_FILE:-/etc/apt/apt.conf.d/20auto-upgrades}"

unattended_upgrades_check() {
  dpkg -s unattended-upgrades >/dev/null 2>&1 || return 1
  [[ -f "$UNATTENDED_CONF_FILE" ]] || return 1
  grep -Fq 'codename=${distro_codename}-security' "$UNATTENDED_CONF_FILE"
}

unattended_upgrades_status() {
  if ! dpkg -s unattended-upgrades >/dev/null 2>&1; then
    log_info "Package 'unattended-upgrades' is not installed."
  else
    log_info "Config ${UNATTENDED_CONF_FILE} is missing or incomplete."
  fi
}

unattended_upgrades_apply() {
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades apt-listchanges bsd-mailx; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq unattended-upgrades apt-listchanges || return 1
  fi

  local auto_reboot="${UNATTENDED_AUTO_REBOOT:-false}"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local ar_in=""
    printf 'Allow automatic reboot after security upgrades? (true/false) [%s]: ' "$auto_reboot"
    if IFS= read -r ar_in; then
      ar_in="${ar_in#"${ar_in%%[![:space:]]*}"}"
      ar_in="${ar_in%"${ar_in##*[![:space:]]}"}"
      ar_in="${ar_in,,}"
      if [[ "$ar_in" == "true" || "$ar_in" == "false" ]]; then
        auto_reboot="$ar_in"
        export UNATTENDED_AUTO_REBOOT="$auto_reboot"
        if [[ -f "${ENV_FILE:-}" ]]; then
          set_env_var "UNATTENDED_AUTO_REBOOT" "$auto_reboot" "$ENV_FILE" || true
        fi
      fi
    fi
  fi

  local conf_dir
  conf_dir="$(dirname "$UNATTENDED_CONF_FILE")"
  mkdir -p "$conf_dir" || return 1

  # Archive outside /etc/apt/apt.conf.d/ so APT never reads backup files
  archive_config_file "$UNATTENDED_CONF_FILE" "apt" || true
  local backup_file="$_LAST_ARCHIVE_PATH"

  cat > "$UNATTENDED_CONF_FILE" <<EOF
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=\${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Package-Blacklist {};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::InstallOnShutdown "false";
Unattended-Upgrade::Automatic-Reboot "${auto_reboot}";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
  chmod 644 "$UNATTENDED_CONF_FILE"

  if [[ ! -f "$APT_AUTO_UPGRADES_FILE" ]]; then
    mkdir -p "$(dirname "$APT_AUTO_UPGRADES_FILE")"
    cat > "$APT_AUTO_UPGRADES_FILE" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
    chmod 644 "$APT_AUTO_UPGRADES_FILE"
  fi

  if cmd_exists apt-config; then
    if ! apt-config dump >/dev/null; then
      log_err "apt-config validation failed! Reverting ${UNATTENDED_CONF_FILE}."
      if [[ -n "$backup_file" && -f "$backup_file" ]]; then
        cp -a "$backup_file" "$UNATTENDED_CONF_FILE"
      fi
      return 1
    fi
  fi

  prune_old_archives "apt" "$(basename "$UNATTENDED_CONF_FILE")" || true
  prune_inline_backups "$UNATTENDED_CONF_FILE" 0 || true

  if has_systemd; then
    systemctl enable --now unattended-upgrades.service || log_warn "Could not enable unattended-upgrades.service."
  fi
  return 0
}

run_block_unattended_upgrades() {
  log_section "Phase 1.5 Block 2: Unattended Security Upgrades"

  run_check_or_prompt_env \
    "ENABLE_UNATTENDED_UPGRADES" \
    "Unattended security upgrades (${UNATTENDED_CONF_FILE})" \
    unattended_upgrades_check \
    unattended_upgrades_status \
    "Install and configure unattended-upgrades for Debian security updates?" \
    "Skip if you manage OS patching externally." \
    unattended_upgrades_apply
}
