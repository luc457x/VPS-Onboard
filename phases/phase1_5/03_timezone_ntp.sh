#!/usr/bin/env bash
# Phase 1.5 Block 3: Timezone & NTP Synchronization
# - Resolves VPS_TIMEZONE (default from .env, OS fallback, or UTC)
# - Applies timezone via timedatectl or /etc/localtime + /etc/timezone fallback
# - Enables systemd-timesyncd when systemd is available

timezone_ntp_check() {
  local target_tz="${VPS_TIMEZONE:-UTC}"
  local current_tz=""
  if cmd_exists timedatectl && has_systemd; then
    current_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  elif [[ -f "$TIMEZONE_FILE" ]]; then
    current_tz="$(awk 'NF {print $1; exit}' "$TIMEZONE_FILE" 2>/dev/null || true)"
  fi

  [[ "$current_tz" == "$target_tz" ]] || return 1
  local link_target=""
  link_target="$(readlink -f "$LOCALTIME_FILE" 2>/dev/null || true)"
  [[ "$link_target" == */zoneinfo/"$target_tz" ]] || return 1

  if has_systemd; then
    systemctl is-active --quiet systemd-timesyncd || return 1
  fi
  return 0
}

timezone_ntp_apply() {
  local target_tz="${VPS_TIMEZONE:-UTC}"
  local zonefile="/usr/share/zoneinfo/${target_tz}"

  if [[ ! -f "$zonefile" ]]; then
    log_info "Zoneinfo file ${zonefile} missing; installing tzdata..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tzdata || return 1
  fi

  if [[ ! -f "$zonefile" ]]; then
    log_err "Invalid timezone '${target_tz}' (${zonefile} not found)."
    return 1
  fi

  if has_systemd && cmd_exists timedatectl; then
    if ! timedatectl set-timezone "$target_tz" 2>/dev/null; then
      ln -snf "$zonefile" "$LOCALTIME_FILE" || return 1
      printf '%s\n' "$target_tz" > "$TIMEZONE_FILE" || return 1
    fi
    systemctl enable --now systemd-timesyncd 2>/dev/null || log_warn "Could not enable systemd-timesyncd."
  else
    ln -snf "$zonefile" "$LOCALTIME_FILE" || return 1
    printf '%s\n' "$target_tz" > "$TIMEZONE_FILE" || return 1
  fi

  log_ok "Timezone configured: ${target_tz}"
  return 0
}

timezone_ntp_reconfigure_apply() {
  local cur_tz="${VPS_TIMEZONE:-UTC}"
  if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local new_tz=""
    printf 'New IANA timezone (e.g. America/Sao_Paulo, UTC) [%s]: ' "$cur_tz"
    if ! IFS= read -r new_tz; then
      printf '\n'
      return 1
    fi
    new_tz="${new_tz#"${new_tz%%[![:space:]]*}"}"
    new_tz="${new_tz%"${new_tz##*[![:space:]]}"}"
    new_tz="${new_tz:-$cur_tz}"
    export VPS_TIMEZONE="$new_tz"
  fi

  timezone_ntp_apply || return 1

  if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]]; then
    set_env_var "VPS_TIMEZONE" "${VPS_TIMEZONE}" "$ENV_FILE" || true
  fi
  return 0
}

run_block_timezone_ntp() {
  log_section "Phase 1.5 Block 3: Timezone & NTP"

  local resolved_tz=""
  resolved_tz="$(resolve_vps_timezone "$ENV_FILE")"
  log_info "Resolved VPS_TIMEZONE=${resolved_tz}"

  if timezone_ntp_check; then
    log_ok "Timezone (${resolved_tz}) & NTP — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    if prompt_reconfigure \
      "Timezone & NTP (${resolved_tz})" \
      "Reconfigure Timezone & NTP (current: ${resolved_tz})?" \
      "Skip (default) to keep current timezone (${resolved_tz}) untouched."; then
      log_run "Reconfiguring Timezone & NTP"
      local prev_reconf="${VPS_RECONFIGURING:-0}"
      export VPS_RECONFIGURING=1
      if run_with_retry "Timezone & NTP" timezone_ntp_reconfigure_apply; then
        export VPS_RECONFIGURING="$prev_reconf"
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        export VPS_RECONFIGURING="$prev_reconf"
        log_warn "Timezone & NTP reconfiguration failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    fi
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would set timezone to ${resolved_tz} and enable systemd-timesyncd."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  log_run "Configuring timezone (${resolved_tz}) & NTP"
  if timezone_ntp_apply; then
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    log_warn "Timezone & NTP configuration failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}
