#!/usr/bin/env bash
# Block 1: SSH Access & Hardening
# - Checks for valid SSH public keys in authorized_keys; if missing, prompts to import
#   keys from a GitHub account (https://github.com/<username>.keys).
# - Refuses to disable PasswordAuthentication if no valid authorized_keys exist (anti-lockout guard).
# - Checks if ssh service is active, passes `sshd -t`, and enforces
#   PasswordAuthentication no + PubkeyAuthentication yes.
# - Always validates with `sshd -t` before reloading/starting ssh.

SSH_HARDENING_CONF="${SSH_HARDENING_CONF:-/etc/ssh/sshd_config.d/00-bootstrap-hardening.conf}"
SSH_MAIN_CONF="${SSH_MAIN_CONF:-/etc/ssh/sshd_config}"
GITHUB_KEYS_BASE_URL="${GITHUB_KEYS_BASE_URL:-https://github.com}"

ssh_is_valid_pubkey() {
  local key_line="$1"
  [[ -n "$key_line" ]] || return 1

  local key_regex='^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]]+.*)?$'
  if ! printf '%s\n' "$key_line" | grep -Eq "$key_regex"; then
    return 1
  fi

  if cmd_exists ssh-keygen; then
    printf '%s\n' "$key_line" | ssh-keygen -lf - >/dev/null 2>&1 || return 1
  fi
  return 0
}

ssh_is_valid_github_user() {
  local gh_user="$1"
  [[ -n "$gh_user" ]] || return 1
  printf '%s\n' "$gh_user" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$'
}

ssh_count_valid_keys_in_file() {
  local key_file="$1"
  [[ -f "$key_file" && -s "$key_file" ]] || {
    printf '0\n'
    return 1
  }
  local count=0
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Skip blank lines and comments
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    if ssh_is_valid_pubkey "$line"; then
      count=$((count + 1))
    fi
  done < "$key_file"
  printf '%s\n' "$count"
  [[ "$count" -gt 0 ]]
}

ssh_has_authorized_keys() {
  local key_file
  if [[ -f /root/.ssh/authorized_keys ]] && ssh_count_valid_keys_in_file /root/.ssh/authorized_keys >/dev/null; then
    return 0
  fi
  for key_file in /home/*/.ssh/authorized_keys; do
    if [[ -f "$key_file" ]] && ssh_count_valid_keys_in_file "$key_file" >/dev/null; then
      return 0
    fi
  done
  return 1
}

ssh_list_authorized_keys() {
  local key_file count
  for key_file in /root/.ssh/authorized_keys /home/*/.ssh/authorized_keys; do
    if [[ -f "$key_file" ]]; then
      count="$(ssh_count_valid_keys_in_file "$key_file" || true)"
      if [[ "${count:-0}" -gt 0 ]]; then
        log_info "  $key_file ($count valid key(s))"
      fi
    fi
  done
}

ssh_add_pubkey_apply() {
  local mode="${1:-append}"

  local gh_user=""
  printf 'GitHub username (fetches %s/<username>.keys): ' "$GITHUB_KEYS_BASE_URL"
  if ! IFS= read -r gh_user; then
    printf '\n'
    return 1
  fi
  gh_user="$(printf '%s' "$gh_user" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

  if ! ssh_is_valid_github_user "$gh_user"; then
    log_err "Invalid GitHub username '$gh_user'. Nothing was written."
    return 1
  fi

  local keys_url="${GITHUB_KEYS_BASE_URL}/${gh_user}.keys"
  if (! cmd_exists curl && ! cmd_exists wget) || ([[ "$keys_url" == https://* ]] && [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]); then
    log_info "Installing curl and ca-certificates to fetch GitHub keys..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates || return 1
  fi

  log_info "Fetching ${keys_url}..."
  local raw_keys=""
  if cmd_exists curl; then
    raw_keys="$(curl -fsSL --max-time 15 "$keys_url" 2>/dev/null || true)"
  else
    raw_keys="$(wget -qO- --timeout=15 "$keys_url" 2>/dev/null || true)"
  fi

  if [[ -z "$raw_keys" ]]; then
    log_err "Failed to fetch keys from $keys_url (user not found, no keys published, or network error)."
    return 1
  fi

  local valid_keys=()
  local line=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" || "$line" =~ ^# ]] && continue
    if ssh_is_valid_pubkey "$line"; then
      valid_keys+=("$line")
    fi
  done <<< "$raw_keys"

  if [[ "${#valid_keys[@]}" -eq 0 ]]; then
    log_err "No valid SSH public keys found for GitHub user '$gh_user'."
    return 1
  fi

  log_info "Found ${#valid_keys[@]} valid SSH public key(s) for GitHub user '${gh_user}'."

  local default_user="${SUDO_USER:-root}"
  local default_home=""
  default_home="$(getent passwd "$default_user" 2>/dev/null | cut -d: -f6 || printf '/root')"
  local target_user=""
  printf 'Local Linux user on this VPS [%s] (Enter for %s/.ssh/authorized_keys): ' "$default_user" "$default_home"
  if ! IFS= read -r target_user; then
    printf '\n'
    return 1
  fi
  target_user="${target_user:-$default_user}"

  local passwd_entry=""
  passwd_entry="$(getent passwd "$target_user" 2>/dev/null || true)"
  if [[ -z "$passwd_entry" ]]; then
    log_err "Local Linux user '$target_user' does not exist on this VPS."
    return 1
  fi

  local target_home target_group
  target_home="$(printf '%s' "$passwd_entry" | cut -d: -f6)"
  target_group="$(id -gn "$target_user" 2>/dev/null || printf '%s' "$target_user")"

  local ssh_dir="${target_home}/.ssh"
  local auth_file="${ssh_dir}/authorized_keys"

  mkdir -p "$ssh_dir" || return 1
  chmod 700 "$ssh_dir" || return 1

  if [[ "$mode" == "overwrite" ]]; then
    if [[ -f "$auth_file" ]]; then
      local auth_bak="${auth_file}.bak.$(date +%Y%m%d%H%M%S)"
      cp -a "$auth_file" "$auth_bak" || return 1
      chmod 600 "$auth_bak" || return 1
    fi

    local tmp_auth
    tmp_auth="$(mktemp "${ssh_dir}/authorized_keys.tmp.XXXXXX")" || return 1
    chmod 600 "$tmp_auth" || {
      rm -f "$tmp_auth"
      return 1
    }

    local written=0
    local k=""
    for k in "${valid_keys[@]}"; do
      if ! grep -Fqx "$k" "$tmp_auth" 2>/dev/null; then
        printf '%s\n' "$k" >> "$tmp_auth" || {
          rm -f "$tmp_auth"
          return 1
        }
        written=$((written + 1))
      fi
    done

    mv "$tmp_auth" "$auth_file" || {
      rm -f "$tmp_auth"
      return 1
    }
    chmod 600 "$auth_file" || return 1
    chown -R "${target_user}:${target_group}" "$ssh_dir" || return 1
    log_ok "Overwrote ${auth_file} with ${written} SSH public key(s) from GitHub user '${gh_user}' (chmod 600)."
    return 0
  fi

  touch "$auth_file" || return 1
  chmod 600 "$auth_file" || return 1

  local added=0
  local k=""
  for k in "${valid_keys[@]}"; do
    if ! grep -Fqx "$k" "$auth_file" 2>/dev/null; then
      printf '%s\n' "$k" >> "$auth_file" || return 1
      added=$((added + 1))
    fi
  done

  chown -R "${target_user}:${target_group}" "$ssh_dir" || return 1
  log_ok "Imported ${added} new SSH public key(s) (${#valid_keys[@]} total valid) from GitHub user '${gh_user}' into ${auth_file} (chmod 600)."
  return 0
}

ssh_check() {
  cmd_exists sshd || return 1

  if ! service_is_active ssh && ! service_is_active sshd; then
    return 1
  fi

  sshd -t >/dev/null 2>&1 || return 1

  local effective_cfg=""
  effective_cfg="$(sshd -T 2>/dev/null)" || return 1

  printf '%s\n' "$effective_cfg" | grep -qx 'passwordauthentication no' || return 1
  printf '%s\n' "$effective_cfg" | grep -qx 'pubkeyauthentication yes' || return 1
  return 0
}

ssh_show_status() {
  log_info "Current SSH state:"
  if ! cmd_exists sshd; then
    log_info "  openssh-server (sshd): NOT installed"
    return 0
  fi

  if service_is_active ssh || service_is_active sshd; then
    log_info "  ssh service: active"
  else
    log_info "  ssh service: inactive"
  fi

  if sshd -t >/dev/null 2>&1; then
    log_info "  sshd -t syntax check: PASS"
    local pw_auth pub_auth
    pw_auth="$(sshd -T 2>/dev/null | awk '/^passwordauthentication / {print $2; exit}')"
    pub_auth="$(sshd -T 2>/dev/null | awk '/^pubkeyauthentication / {print $2; exit}')"
    log_info "  PasswordAuthentication: ${pw_auth:-unknown}"
    log_info "  PubkeyAuthentication:   ${pub_auth:-unknown}"
  else
    log_warn "  sshd -t syntax check: FAIL"
  fi
}

ssh_apply() {
  if ! ssh_has_authorized_keys; then
    log_err "Refusing to disable PasswordAuthentication: no valid SSH public key found in authorized_keys."
    return 1
  fi

  if ! cmd_exists sshd; then
    log_info "Installing openssh-server..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server || return 1
  fi

  mkdir -p /run/sshd

  # Generate host keys only if none exist yet
  if ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    ssh-keygen -A || return 1
  fi

  local conf_dir
  conf_dir="$(dirname "$SSH_HARDENING_CONF")"
  mkdir -p "$conf_dir"

  # Ensure main sshd_config includes drop-in directory
  if [[ -f "$SSH_MAIN_CONF" ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSH_MAIN_CONF"; then
    cp -a "$SSH_MAIN_CONF" "${SSH_MAIN_CONF}.bak.$(date +%Y%m%d%H%M%S)"
    local tmp_main
    tmp_main="$(mktemp)"
    {
      printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
      cat "$SSH_MAIN_CONF"
    } > "$tmp_main"
    mv "$tmp_main" "$SSH_MAIN_CONF"
  fi

  local backup_file=""
  if [[ -f "$SSH_HARDENING_CONF" ]]; then
    backup_file="${SSH_HARDENING_CONF}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$SSH_HARDENING_CONF" "$backup_file"
  fi

  cat > "$SSH_HARDENING_CONF" <<'EOF'
# Managed by Debian 13 VPS bootstrap script
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
EOF
  chmod 644 "$SSH_HARDENING_CONF"

  if ! sshd -t; then
    log_err "sshd -t validation failed! Reverting $SSH_HARDENING_CONF without reloading ssh."
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      mv "$backup_file" "$SSH_HARDENING_CONF"
    else
      rm -f "$SSH_HARDENING_CONF"
    fi
    return 1
  fi

  service_reload_or_restart ssh || service_reload_or_restart sshd || return 1

  # Post-reload verification
  local effective_cfg=""
  effective_cfg="$(sshd -T 2>/dev/null)" || return 1
  printf '%s\n' "$effective_cfg" | grep -qx 'passwordauthentication no' || return 1
  printf '%s\n' "$effective_cfg" | grep -qx 'pubkeyauthentication yes' || return 1
  return 0
}

run_block_ssh() {
  log_section "Block 1: SSH Access & Hardening"

  # Sub-step 1A: Ensure at least one valid SSH public key exists in authorized_keys
  if ssh_has_authorized_keys; then
    log_ok "SSH public key(s) already present in authorized_keys."
    ssh_list_authorized_keys
    COUNT_OK=$((COUNT_OK + 1))
    if prompt_yes_no \
      "Overwrite existing authorized_keys with SSH public keys from a GitHub account?" \
      "Skip to keep your existing authorized_keys untouched."; then
      log_run "Overwriting authorized_keys from GitHub"
      if ssh_add_pubkey_apply overwrite; then
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        log_warn "GitHub SSH public key overwrite failed (existing authorized_keys preserved)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    else
      log_skip "Keep existing authorized_keys"
      COUNT_SKIP=$((COUNT_SKIP + 1))
    fi
  else
    log_warn "No valid SSH public key found in /root/.ssh/authorized_keys or /home/*/.ssh/authorized_keys."
    if prompt_yes_no \
      "Import SSH public keys from a GitHub account into authorized_keys now?" \
      "Skip if you manage SSH keys externally via cloud-init, Hostinger panel, or Tailscale SSH."; then
      log_run "Importing SSH public keys from GitHub"
      if ssh_add_pubkey_apply append; then
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        log_warn "GitHub SSH public key import failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    else
      log_skip "GitHub SSH public key import"
      COUNT_SKIP=$((COUNT_SKIP + 1))
    fi
  fi

  # Sub-step 1B: SSH hardening with hard anti-lockout guard
  if ssh_check; then
    log_ok "SSH access & key-only hardening — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  if ! ssh_has_authorized_keys; then
    log_warn "Refusing to disable PasswordAuthentication: no valid SSH public key exists in authorized_keys (anti-lockout guard)."
    COUNT_WARN=$((COUNT_WARN + 1))
    return 0
  fi

  run_check_or_prompt \
    "SSH access & key-only hardening" \
    ssh_check \
    ssh_show_status \
    "Harden SSH (disable password auth, enable pubkey auth, validate & reload)?" \
    "Skip if SSH is already customized/managed elsewhere." \
    ssh_apply
}
