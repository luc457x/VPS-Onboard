#!/usr/bin/env bash
# Phase 5 Block 2: Systemd Service & Daily Randomized Backup Timer
# - Deploys vps-backup.service and vps-backup.timer
# - Enables and starts vps-backup.timer when systemd is active

SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
BACKUP_DIR="${BACKUP_DIR:-${SRV_ROOT:-/srv}/infra/backup}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"

backup_timer_check() {
  [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup.service" ]] || return 1
  [[ -f "${SYSTEMD_UNIT_DIR}/vps-backup.timer" ]] || return 1
  if has_systemd; then
    systemctl is-enabled --quiet vps-backup.timer 2>/dev/null || return 1
  fi
  return 0
}

backup_timer_status() {
  log_info "Systemd backup units (vps-backup.service, vps-backup.timer) are not yet installed."
}

backup_timer_apply() {
  mkdir -p "$SYSTEMD_UNIT_DIR" "$(dirname "$BACKUP_LOG_FILE")" || return 1

  local on_cal="${BACKUP_SCHEDULE_ONCALENDAR:-*-*-* 03:30:00}"
  local rand_delay="${BACKUP_RANDOMIZED_DELAY:-30m}"

  cat > "${SYSTEMD_UNIT_DIR}/vps-backup.service" <<EOF
[Unit]
Description=VPS-Onboard Encrypted Daily Cloudflare R2 Backup
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=${BACKUP_DIR}/run-backup.sh
StandardOutput=append:${BACKUP_LOG_FILE}
StandardError=append:${BACKUP_LOG_FILE}
EOF
  chmod 644 "${SYSTEMD_UNIT_DIR}/vps-backup.service"

  cat > "${SYSTEMD_UNIT_DIR}/vps-backup.timer" <<EOF
[Unit]
Description=Run VPS-Onboard R2 Backup Daily at Off-Peak Hours

[Timer]
OnCalendar=${on_cal}
RandomizedDelaySec=${rand_delay}
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 "${SYSTEMD_UNIT_DIR}/vps-backup.timer"

  if has_systemd; then
    systemctl daemon-reload || return 1
    systemctl enable --now vps-backup.timer || return 1
  fi
  return 0
}

run_block_backup_timer() {
  log_section "Phase 5 Block 2: Daily Backup Systemd Timer"

  run_check_or_prompt_env \
    "ENABLE_R2_BACKUP" \
    "Systemd daily backup timer (${SYSTEMD_UNIT_DIR}/vps-backup.timer)" \
    backup_timer_check \
    backup_timer_status \
    "Install and enable daily systemd timer for automated R2 backups?" \
    "Skip if backup scheduling is managed externally." \
    backup_timer_apply
}
