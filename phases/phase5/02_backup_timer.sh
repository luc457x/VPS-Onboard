#!/usr/bin/env bash
# Phase 5 Block 2: Systemd Services & Daily/Weekly/Monthly Backup Timers
# - Deploys vps-backup-{daily,weekly,monthly}.{service,timer}
# - Safely migrates & removes legacy single vps-backup.{service,timer} if present
# - Enables and starts all 3 timers when systemd is active

SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
BACKUP_DIR="${BACKUP_DIR:-${SRV_ROOT:-/srv}/infra/backup}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"

backup_timer_check() {
  local tier=""
  for tier in daily weekly monthly; do
    [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.service" ]] || return 1
    [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.timer" ]] || return 1
  done
  # Trigger migration if legacy single timer is still present
  [[ ! -f "${SYSTEMD_UNIT_DIR}/vps-backup.timer" ]] || return 1
  if has_systemd; then
    for tier in daily weekly monthly; do
      systemctl is-enabled --quiet "vps-backup-${tier}.timer" 2>/dev/null || return 1
    done
  fi
  return 0
}

backup_timer_status() {
  if [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup.timer" ]]; then
    log_info "Legacy single timer (${SYSTEMD_UNIT_DIR}/vps-backup.timer) detected — will migrate to daily/weekly/monthly timers."
  else
    log_info "Systemd backup units (vps-backup-{daily,weekly,monthly}.{service,timer}) are not yet installed."
  fi
}

_write_backup_unit_pair() {
  local tier="$1"
  local desc="$2"
  local on_cal="$3"
  local rand_delay="$4"

  local svc_file="${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.service"
  local tmr_file="${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.timer"

  cat > "$svc_file" <<EOF
[Unit]
Description=VPS-Onboard Encrypted Cloudflare R2 Backup (${desc})
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=${BACKUP_DIR}/run-backup.sh ${tier}
StandardOutput=append:${BACKUP_LOG_FILE}
StandardError=append:${BACKUP_LOG_FILE}
EOF
  chmod 644 "$svc_file" || return 1

  cat > "$tmr_file" <<EOF
[Unit]
Description=Run VPS-Onboard R2 Backup (${desc})

[Timer]
OnCalendar=${on_cal}
EOF
  if [[ -n "$rand_delay" && "$rand_delay" != "0" && "$rand_delay" != "0s" ]]; then
    printf 'RandomizedDelaySec=%s\n' "$rand_delay" >> "$tmr_file"
  fi
  cat >> "$tmr_file" <<'EOF'
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 "$tmr_file" || return 1
  return 0
}

backup_timer_apply() {
  mkdir -p "$SYSTEMD_UNIT_DIR" "$(dirname "$BACKUP_LOG_FILE")" || return 1

  local daily_cal="${BACKUP_DAILY_ONCALENDAR:-*-*-* 00:00:00}"
  local weekly_cal="${BACKUP_WEEKLY_ONCALENDAR:-Fri *-*-* 23:00:00}"
  local monthly_cal="${BACKUP_MONTHLY_ONCALENDAR:-*-*-01 01:00:00}"
  local rand_delay="${BACKUP_RANDOMIZED_DELAY:-0}"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'Daily backup OnCalendar schedule [%s]: ' "$daily_cal"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      daily_cal="$in_val"
      export BACKUP_DAILY_ONCALENDAR="$daily_cal"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "BACKUP_DAILY_ONCALENDAR" "$daily_cal" "$ENV_FILE" || true
    fi
    printf 'Weekly promotion OnCalendar schedule [%s]: ' "$weekly_cal"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      weekly_cal="$in_val"
      export BACKUP_WEEKLY_ONCALENDAR="$weekly_cal"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "BACKUP_WEEKLY_ONCALENDAR" "$weekly_cal" "$ENV_FILE" || true
    fi
    printf 'Monthly promotion OnCalendar schedule [%s]: ' "$monthly_cal"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      monthly_cal="$in_val"
      export BACKUP_MONTHLY_ONCALENDAR="$monthly_cal"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "BACKUP_MONTHLY_ONCALENDAR" "$monthly_cal" "$ENV_FILE" || true
    fi
    printf 'Backup randomized delay (0 for exact schedule) [%s]: ' "$rand_delay"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      rand_delay="$in_val"
      export BACKUP_RANDOMIZED_DELAY="$rand_delay"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "BACKUP_RANDOMIZED_DELAY" "$rand_delay" "$ENV_FILE" || true
    fi
  fi

  # Safe migration from legacy single vps-backup.{service,timer}
  if [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup.timer" || -f "${SYSTEMD_UNIT_DIR}/vps-backup.service" ]]; then
    if has_systemd; then
      systemctl disable --now vps-backup.timer 2>/dev/null || true
    fi
    archive_config_file "${SYSTEMD_UNIT_DIR}/vps-backup.service" "backup-timer" || true
    archive_config_file "${SYSTEMD_UNIT_DIR}/vps-backup.timer" "backup-timer" || true
    safe_remove_file "${SYSTEMD_UNIT_DIR}/vps-backup.service" "superseded by daily/weekly/monthly backup timers" || true
    safe_remove_file "${SYSTEMD_UNIT_DIR}/vps-backup.timer" "superseded by daily/weekly/monthly backup timers" || true
  fi

  # Archive outside /etc/systemd/system/ so systemd never sees backup unit files
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    local tier=""
    for tier in daily weekly monthly; do
      archive_config_file "${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.service" "backup-timer" || true
      archive_config_file "${SYSTEMD_UNIT_DIR}/vps-backup-${tier}.timer" "backup-timer" || true
    done
  fi

  _write_backup_unit_pair "daily" "Daily" "$daily_cal" "$rand_delay" || return 1
  _write_backup_unit_pair "weekly" "Weekly Promotion" "$weekly_cal" "$rand_delay" || return 1
  _write_backup_unit_pair "monthly" "Monthly Promotion" "$monthly_cal" "$rand_delay" || return 1

  if has_systemd; then
    systemctl daemon-reload || return 1
    systemctl enable --now vps-backup-daily.timer vps-backup-weekly.timer vps-backup-monthly.timer || return 1
  fi
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "backup-timer" || true
  fi
  return 0
}

run_block_backup_timer() {
  log_section "Phase 5 Block 2: Daily/Weekly/Monthly Backup Systemd Timers"

  run_check_or_prompt_env \
    "ENABLE_R2_BACKUP" \
    "Systemd backup timers (${SYSTEMD_UNIT_DIR}/vps-backup-{daily,weekly,monthly}.timer)" \
    backup_timer_check \
    backup_timer_status \
    "Install and enable daily/weekly/monthly systemd timers for automated R2 backups?" \
    "Skip if backup scheduling is managed externally." \
    backup_timer_apply
}
