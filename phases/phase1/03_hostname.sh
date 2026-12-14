#!/usr/bin/env bash
# Phase 1 Block 3: Hostname Configuration & /etc/hosts 127.0.1.1 Sync
# - Evaluates ENABLE_HOSTNAME (yes | no | ask) and VPS_HOSTNAME (RFC 1123)
# - Applies via hostnamectl set-hostname (or /etc/hostname fallback inside containers)
# - Idempotently updates 127.0.1.1 in /etc/hosts and persists VPS_HOSTNAME to /srv/infra/.env

HOSTNAME_FILE="${HOSTNAME_FILE:-/etc/hostname}"
HOSTS_FILE="${HOSTS_FILE:-/etc/hosts}"

_is_valid_hostname() {
  local name="$1"
  [[ -n "$name" && "${#name}" -le 253 ]] || return 1
  [[ "$name" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$ ]]
}

_get_current_hostname() {
  local cur=""
  if [[ "$HOSTNAME_FILE" == "/etc/hostname" ]] && has_systemd && cmd_exists hostnamectl; then
    cur="$(hostnamectl --static 2>/dev/null || true)"
  fi
  if [[ -z "$cur" && -f "$HOSTNAME_FILE" ]]; then
    cur="$(awk 'NF {print $1; exit}' "$HOSTNAME_FILE" 2>/dev/null || true)"
  fi
  if [[ -z "$cur" ]] && cmd_exists hostname; then
    cur="$(hostname 2>/dev/null || true)"
  fi
  printf '%s\n' "${cur:-unknown}"
}

_hosts_has_hostname() {
  local target="$1"
  [[ -f "$HOSTS_FILE" ]] || return 1
  awk -v tgt="$target" '
    {
      sub(/#.*/, "")
      if ($1 == "127.0.1.1") {
        for (i = 2; i <= NF; i++) {
          if ($i == tgt) { found = 1; exit 0 }
        }
      }
    }
    END { exit(found ? 0 : 1) }
  ' "$HOSTS_FILE"
}

_sync_hosts_entry() {
  local target="$1"
  local short="${target%%.*}"
  local entry="127.0.1.1 ${target}"
  if [[ "$short" != "$target" ]]; then
    entry="127.0.1.1 ${target} ${short}"
  fi

  local hosts_dir
  hosts_dir="$(dirname "$HOSTS_FILE")"
  mkdir -p "$hosts_dir" || return 1

  local tmp_file=""
  tmp_file="$(mktemp "${hosts_dir}/.hosts.tmp.XXXXXX")" || return 1

  local replaced=0
  if [[ -f "$HOSTS_FILE" ]]; then
    local raw_line=""
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
      if [[ "$replaced" -eq 0 && "$raw_line" =~ ^[[:space:]]*127\.0\.1\.1([[:space:]]|$) ]]; then
        printf '%s\n' "$entry" >> "$tmp_file"
        replaced=1
      else
        printf '%s\n' "$raw_line" >> "$tmp_file"
      fi
    done < "$HOSTS_FILE"
  fi

  if [[ "$replaced" -eq 0 ]]; then
    printf '%s\n' "$entry" >> "$tmp_file"
  fi

  chmod 644 "$tmp_file" || { rm -f "$tmp_file"; return 1; }
  mv "$tmp_file" "$HOSTS_FILE" || { rm -f "$tmp_file"; return 1; }
  return 0
}

hostname_check() {
  local target="${VPS_HOSTNAME:-}"
  [[ -n "$target" ]] || return 1
  local current=""
  current="$(_get_current_hostname)"
  [[ "$current" == "$target" ]] || return 1
  _hosts_has_hostname "$target"
}

hostname_status() {
  local current=""
  current="$(_get_current_hostname)"
  if [[ -n "${VPS_HOSTNAME:-}" ]]; then
    log_info "Current hostname: '${current}' (desired VPS_HOSTNAME='${VPS_HOSTNAME}')."
  else
    log_info "Current hostname: '${current}' (VPS_HOSTNAME not yet configured)."
  fi
}

hostname_apply() {
  local target="${VPS_HOSTNAME:-}"
  local current=""
  current="$(_get_current_hostname)"
  if [[ -z "$target" ]] || { [[ "${VPS_RECONFIGURING:-0}" == "1" && "$DRY_RUN" != "1" ]] && is_interactive; }; then
    if ! is_interactive; then
      log_err "VPS_HOSTNAME is empty in non-interactive mode."
      return 1
    fi
    local input=""
    if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
      printf 'New hostname (RFC 1123, current: %s) [%s]: ' "$current" "$current"
    else
      printf 'New hostname (RFC 1123, e.g. vps-debian13): '
    fi
    if ! IFS= read -r input; then
      printf '\n'
      return 1
    fi
    input="$(printf '%s' "$input" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ -n "$input" ]]; then
      target="$input"
    elif [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
      target="$current"
    else
      target=""
    fi
  fi

  if ! _is_valid_hostname "$target"; then
    log_err "Invalid hostname '${target}' (must follow RFC 1123: letters, digits, hyphens, optional dot-separated labels)."
    # Clear invalid value so retry prompts fresh in interactive mode
    if is_interactive; then
      unset VPS_HOSTNAME
    fi
    return 1
  fi

  mkdir -p "$(dirname "$HOSTNAME_FILE")" || return 1
  if [[ "$HOSTNAME_FILE" == "/etc/hostname" ]] && has_systemd && cmd_exists hostnamectl; then
    if ! hostnamectl set-hostname "$target" 2>/dev/null; then
      printf '%s\n' "$target" > "$HOSTNAME_FILE" || return 1
      hostname "$target" 2>/dev/null || true
    fi
  else
    printf '%s\n' "$target" > "$HOSTNAME_FILE" || return 1
    if [[ "$HOSTNAME_FILE" == "/etc/hostname" ]] && cmd_exists hostname; then
      hostname "$target" 2>/dev/null || true
    fi
  fi
  chmod 644 "$HOSTNAME_FILE" 2>/dev/null || true

  archive_config_file "$HOSTS_FILE" "hostname" || true
  _sync_hosts_entry "$target" || return 1
  prune_old_archives "hostname" "$(basename "$HOSTS_FILE")" || true
  cleanup_stale_temp_files "$(dirname "$HOSTS_FILE")" || true

  export VPS_HOSTNAME="$target"
  if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]]; then
    set_env_var "VPS_HOSTNAME" "$target" "$ENV_FILE" || true
  fi

  log_ok "Hostname set to '${target}' (updated ${HOSTS_FILE})."
  return 0
}

run_block_hostname() {
  log_section "Phase 1 Block 3: Hostname Configuration"

  local current=""
  current="$(_get_current_hostname)"
  run_check_or_prompt_env \
    "ENABLE_HOSTNAME" \
    "Host hostname (${VPS_HOSTNAME:-$current})" \
    hostname_check \
    hostname_status \
    "Change system hostname (current: ${current})?" \
    "Skip to keep the current hostname." \
    hostname_apply
}
