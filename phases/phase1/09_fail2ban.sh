#!/usr/bin/env bash
# Phase 1 Block 9: Fail2ban SSH Protection
# - Installs fail2ban (+ python3-systemd for backend = systemd on Debian 13)
# - Configures /etc/fail2ban/jail.d/sshd.local ignoring loopback & Tailscale CGNAT (100.64.0.0/10)
# - Validates via `fail2ban-client -t` before enabling/restarting

FAIL2BAN_JAIL_FILE="${FAIL2BAN_JAIL_FILE:-/etc/fail2ban/jail.d/sshd.local}"

fail2ban_check() {
  cmd_exists fail2ban-client || return 1
  [[ -f "$FAIL2BAN_JAIL_FILE" ]] || return 1
  local ssh_port="${SSH_PORT:-22}"
  if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then
    grep -Eq "^[[:space:]]*port[[:space:]]*=[[:space:]]*${ssh_port}([[:space:]]|$)" "$FAIL2BAN_JAIL_FILE" || return 1
  fi
  grep -Eq '^[[:space:]]*backend[[:space:]]*=[[:space:]]*systemd' "$FAIL2BAN_JAIL_FILE" || return 1
  grep -Fq '100.64.0.0/10' "$FAIL2BAN_JAIL_FILE" || return 1
  fail2ban-client -t >/dev/null 2>&1 || return 1
  if has_systemd; then
    systemctl is-active --quiet fail2ban || return 1
  fi
  return 0
}

fail2ban_status() {
  if ! cmd_exists fail2ban-client; then
    log_info "Fail2ban is not installed."
  else
    log_info "Fail2ban jail ${FAIL2BAN_JAIL_FILE} is missing or needs configuration."
  fi
}

fail2ban_apply() {
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq fail2ban python3-systemd || return 1

  local jail_dir
  jail_dir="$(dirname "$FAIL2BAN_JAIL_FILE")"
  mkdir -p "$jail_dir" || return 1

  local backup_file=""
  if [[ -f "$FAIL2BAN_JAIL_FILE" ]]; then
    archive_config_file "$FAIL2BAN_JAIL_FILE" "fail2ban" || return 1
    backup_file="$_LAST_ARCHIVE_PATH"
  fi

  local ssh_port="${SSH_PORT:-22}"
  local maxretry="${FAIL2BAN_MAXRETRY:-5}"
  local findtime="${FAIL2BAN_FINDTIME:-10m}"
  local bantime="${FAIL2BAN_BANTIME:-1h}"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'Fail2ban maxretry [%s]: ' "$maxretry"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      maxretry="$in_val"
      export FAIL2BAN_MAXRETRY="$maxretry"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "FAIL2BAN_MAXRETRY" "$maxretry" "$ENV_FILE" || true
    fi
    printf 'Fail2ban findtime [%s]: ' "$findtime"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      findtime="$in_val"
      export FAIL2BAN_FINDTIME="$findtime"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "FAIL2BAN_FINDTIME" "$findtime" "$ENV_FILE" || true
    fi
    printf 'Fail2ban bantime [%s]: ' "$bantime"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      bantime="$in_val"
      export FAIL2BAN_BANTIME="$bantime"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "FAIL2BAN_BANTIME" "$bantime" "$ENV_FILE" || true
    fi
  fi

  cat > "$FAIL2BAN_JAIL_FILE" <<EOF
[sshd]
enabled = true
mode = normal
port = ${ssh_port}
backend = systemd
maxretry = ${maxretry}
findtime = ${findtime}
bantime = ${bantime}
ignoreip = 127.0.0.1/8 ::1 100.64.0.0/10
EOF
  chmod 644 "$FAIL2BAN_JAIL_FILE"

  if ! fail2ban-client -t >/dev/null 2>&1; then
    log_err "fail2ban-client -t failed! Reverting ${FAIL2BAN_JAIL_FILE}."
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      cp -a "$backup_file" "$FAIL2BAN_JAIL_FILE"
    else
      rm -f "$FAIL2BAN_JAIL_FILE"
    fi
    return 1
  fi

  if has_systemd; then
    systemctl enable fail2ban >/dev/null 2>&1 || true
    service_reload_or_restart fail2ban || log_warn "Could not reload/restart fail2ban service."
  fi
  prune_old_archives "fail2ban" "$(basename "$FAIL2BAN_JAIL_FILE")" || true
  prune_inline_backups "$FAIL2BAN_JAIL_FILE" 0 || true
  return 0
}

run_block_fail2ban() {
  log_section "Phase 1 Block 9: Fail2ban SSH Jail"

  run_check_or_prompt_env \
    "ENABLE_FAIL2BAN" \
    "Fail2ban SSH jail (${FAIL2BAN_JAIL_FILE})" \
    fail2ban_check \
    fail2ban_status \
    "Install and configure Fail2ban for sshd (backend=systemd, Tailscale CGNAT ignored)?" \
    "Skip if intrusion prevention is managed externally." \
    fail2ban_apply
}
