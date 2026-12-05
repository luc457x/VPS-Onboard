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

ssh_import_github_keys_for_user() {
  local gh_user="$1"
  local target_user="${2:-root}"
  local mode="${3:-append}"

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

ssh_add_pubkey_apply() {
  local mode="${1:-append}"
  local preset_target_user="${2:-}"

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

  # Admin user already selected: import straight into that user's authorized_keys.
  if [[ -n "$preset_target_user" ]]; then
    ssh_import_github_keys_for_user "$gh_user" "$preset_target_user" "$mode"
    return $?
  fi

  local default_user="${SUDO_USER:-root}"
  local default_home=""
  default_home="$(getent passwd "$default_user" 2>/dev/null | cut -d: -f6 || printf '/root')"

  # Fetch and validate first by calling helper after target user prompt, or validate user first
  local target_user=""
  # Keep original prompt flow: fetch keys first, then prompt local user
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

  printf 'Local Linux user on this VPS [%s] (Enter for %s/.ssh/authorized_keys): ' "$default_user" "$default_home"
  if ! IFS= read -r target_user; then
    printf '\n'
    return 1
  fi
  target_user="${target_user:-$default_user}"

  ssh_import_github_keys_for_user "$gh_user" "$target_user" "$mode"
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
  if [[ -n "${SSH_PORT:-}" && "${SSH_PORT}" != "22" && "${SSH_PORT}" =~ ^[0-9]+$ ]]; then
    printf 'Port %s\n' "${SSH_PORT}" >> "$SSH_HARDENING_CONF"
  fi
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

# ---------------------------------------------------------------------------
# Unified Phase 1 SSH flow (admin user first):
#   1A. Create non-root admin user (sudo + docker)
#   1B. Import SSH public keys directly into that user's authorized_keys
#   1C. Key-only SSH hardening (PasswordAuthentication no)
#   1D. Guarded root SSH lockdown (PermitRootLogin no)
# ---------------------------------------------------------------------------
SSH_ROOT_LOCK_CONF="${SSH_ROOT_LOCK_CONF:-/etc/ssh/sshd_config.d/99-vps-onboard-root.conf}"
SUDOERS_DIR="${SUDOERS_DIR:-/etc/sudoers.d}"

_SSH_TARGET_USER="${SUDO_USER:-root}"
_SSH_ADMIN_SELECTED=0
_NONROOT_LOCK_USER=""

admin_user_check() {
  local user="${ADMIN_USER:-deploy}"
  id -u "$user" >/dev/null 2>&1 || return 1

  local groups=""
  groups=" $(id -nG "$user" 2>/dev/null || true) "
  [[ "$groups" == *" sudo "* && "$groups" == *" docker "* ]] || return 1

  [[ -f "${SUDOERS_DIR}/90-vps-onboard-${user}" ]] || return 1

  local home_dir=""
  home_dir="$(getent passwd "$user" | cut -d: -f6)"
  [[ -d "${home_dir}/.ssh" ]] || return 1
  return 0
}

admin_user_status() {
  local user="${ADMIN_USER:-deploy}"
  if ! id -u "$user" >/dev/null 2>&1; then
    log_info "Admin user '${user}' does not exist."
  else
    log_info "Admin user '${user}' exists; groups: $(id -nG "$user" 2>/dev/null || true)"
  fi
}

admin_user_apply() {
  local user="${ADMIN_USER:-deploy}"
  if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    log_err "Invalid ADMIN_USER='${user}'."
    return 1
  fi

  getent group sudo >/dev/null 2>&1 || groupadd sudo || return 1
  getent group docker >/dev/null 2>&1 || groupadd docker || return 1

  if ! id -u "$user" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo,docker "$user" || return 1
    log_info "Created user '${user}' with groups sudo, docker."
  else
    usermod -aG sudo,docker "$user" || return 1
    log_info "Added '${user}' to groups sudo, docker."
  fi

  mkdir -p "$SUDOERS_DIR" || return 1
  local sudoers_file="${SUDOERS_DIR}/90-vps-onboard-${user}"
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > "$sudoers_file" || return 1
  chmod 0440 "$sudoers_file" || return 1
  if cmd_exists visudo; then
    if ! visudo -cf "$sudoers_file" >/dev/null 2>&1; then
      log_err "visudo validation failed for ${sudoers_file}; removing."
      rm -f "$sudoers_file"
      return 1
    fi
  fi

  local home_dir target_group ssh_dir auth_file
  home_dir="$(getent passwd "$user" | cut -d: -f6)"
  target_group="$(id -gn "$user" 2>/dev/null || printf '%s' "$user")"
  ssh_dir="${home_dir}/.ssh"
  auth_file="${ssh_dir}/authorized_keys"

  mkdir -p "$ssh_dir" || return 1
  chmod 700 "$ssh_dir" || return 1
  touch "$auth_file" || return 1
  chmod 600 "$auth_file" || return 1

  # Transfer valid keys already present in /root/.ssh/authorized_keys (e.g. cloud-init), if any
  if [[ -s /root/.ssh/authorized_keys ]]; then
    local line=""
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
      if ssh_is_valid_pubkey "$line" && ! grep -Fqx "$line" "$auth_file" 2>/dev/null; then
        printf '%s\n' "$line" >> "$auth_file" || return 1
      fi
    done < /root/.ssh/authorized_keys
  fi

  # Fetch GitHub public keys if GITHUB_USER is configured
  if [[ -n "${GITHUB_USER:-}" ]]; then
    ssh_import_github_keys_for_user "$GITHUB_USER" "$user" append || log_warn "Could not import GitHub keys for ${GITHUB_USER} into ${user}."
  fi

  chown -R "${user}:${target_group}" "$ssh_dir" || return 1

  if [[ "$DRY_RUN" != "1" && -f "$ENV_FILE" ]]; then
    set_env_var "ADMIN_USER" "$user" "$ENV_FILE" || true
  fi
  return 0
}

root_ssh_lock_check() {
  [[ -f "$SSH_ROOT_LOCK_CONF" ]] || return 1
  cmd_exists sshd || return 1
  sshd -t >/dev/null 2>&1 || return 1
  local cfg=""
  cfg="$(sshd -T 2>/dev/null)" || return 1
  printf '%s\n' "$cfg" | grep -qx 'permitrootlogin no'
}

root_ssh_lock_status() {
  local user="${_NONROOT_LOCK_USER:-${ADMIN_USER:-deploy}}"
  log_info "Root SSH login is not locked via ${SSH_ROOT_LOCK_CONF} (verified admin user: ${user})."
}

# _has_nonroot_verified_keys
# Sets _NONROOT_LOCK_USER and returns 0 if a non-root user exists with >= 1 valid SSH key.
_has_nonroot_verified_keys() {
  local user="${ADMIN_USER:-deploy}"
  if [[ -n "${_SSH_TARGET_USER:-}" && "${_SSH_TARGET_USER}" != "root" ]]; then
    user="$_SSH_TARGET_USER"
  fi
  id -u "$user" >/dev/null 2>&1 || return 1

  local home_dir count=""
  home_dir="$(getent passwd "$user" | cut -d: -f6)"
  count="$(ssh_count_valid_keys_in_file "${home_dir}/.ssh/authorized_keys" 2>/dev/null || true)"
  count="${count:-0}"
  if [[ "$count" -ge 1 ]]; then
    _NONROOT_LOCK_USER="$user"
    return 0
  fi
  return 1
}

root_ssh_lock_apply() {
  local user="${_NONROOT_LOCK_USER:-${ADMIN_USER:-deploy}}"
  if ! id -u "$user" >/dev/null 2>&1; then
    log_err "Refusing to lock root SSH: admin user '${user}' does not exist."
    return 1
  fi

  local home_dir auth_file key_count=""
  home_dir="$(getent passwd "$user" | cut -d: -f6)"
  auth_file="${home_dir}/.ssh/authorized_keys"
  key_count="$(ssh_count_valid_keys_in_file "$auth_file" 2>/dev/null || true)"
  key_count="${key_count:-0}"
  if [[ "$key_count" -lt 1 ]]; then
    log_err "Refusing to lock root SSH: ${auth_file} has no valid SSH public keys (anti-lockout guard)."
    return 1
  fi

  if ! cmd_exists sshd; then
    log_err "openssh-server (sshd) is not installed; cannot lock root SSH."
    return 1
  fi

  mkdir -p /run/sshd
  if ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    ssh-keygen -A || return 1
  fi

  local conf_dir
  conf_dir="$(dirname "$SSH_ROOT_LOCK_CONF")"
  mkdir -p "$conf_dir" || return 1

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
  if [[ -f "$SSH_ROOT_LOCK_CONF" ]]; then
    backup_file="${SSH_ROOT_LOCK_CONF}.bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$SSH_ROOT_LOCK_CONF" "$backup_file"
  fi

  cat > "$SSH_ROOT_LOCK_CONF" <<'EOF'
# Managed by VPS-Onboard
PermitRootLogin no
EOF
  chmod 644 "$SSH_ROOT_LOCK_CONF"

  if ! sshd -t; then
    log_err "sshd -t failed! Reverting ${SSH_ROOT_LOCK_CONF}."
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      mv "$backup_file" "$SSH_ROOT_LOCK_CONF"
    else
      rm -f "$SSH_ROOT_LOCK_CONF"
    fi
    return 1
  fi

  service_reload_or_restart ssh || service_reload_or_restart sshd || return 1

  local post_cfg=""
  post_cfg="$(sshd -T 2>/dev/null)" || return 1
  printf '%s\n' "$post_cfg" | grep -qx 'permitrootlogin no' || return 1
  return 0
}

_ssh_prompt_admin_username() {
  local default_user="${ADMIN_USER:-deploy}" ans=""
  printf 'Admin username to create [%s]: ' "$default_user"
  if ! IFS= read -r ans; then
    printf '\n'
    ans=""
  fi
  ans="$(printf '%s' "$ans" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  ans="${ans:-$default_user}"
  if ! [[ "$ans" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    log_err "Invalid admin username '${ans}'."
    return 1
  fi
  export ADMIN_USER="$ans"
  return 0
}

# 1A. Non-root admin user
_ssh_step_admin_user() {
  _SSH_TARGET_USER="${SUDO_USER:-root}"
  _SSH_ADMIN_SELECTED=0
  local user="${ADMIN_USER:-deploy}"

  if admin_user_check; then
    log_ok "Admin user '${user}' (sudo, docker) — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    _SSH_TARGET_USER="$user"
    _SSH_ADMIN_SELECTED=1
    return 0
  fi

  admin_user_status
  if prompt_yn_or_env \
    "ENABLE_ADMIN_USER" \
    "Create a non-root login user (sudo + docker) BEFORE adding SSH keys?" \
    "Skip to keep using '${SUDO_USER:-root}' or if you manage users externally."; then
    local ev="${ENABLE_ADMIN_USER:-ask}"
    if is_interactive && { [[ -z "$ev" ]] || [[ "${ev,,}" == "ask" ]]; }; then
      if ! run_with_retry "Admin username" _ssh_prompt_admin_username; then
        COUNT_WARN=$((COUNT_WARN + 1))
        return 0
      fi
    fi
    user="${ADMIN_USER:-deploy}"
    log_run "Admin user provisioning (${user})"
    if run_with_retry "Admin user provisioning (${user})" admin_user_apply; then
      log_ok "Admin user '${user}' — applied."
      COUNT_RUN=$((COUNT_RUN + 1))
      _SSH_TARGET_USER="$user"
      _SSH_ADMIN_SELECTED=1
    else
      log_warn "Admin user provisioning (${user}) — failed (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
  else
    log_skip "Admin user provisioning (SSH keys will target '${_SSH_TARGET_USER}')"
    COUNT_SKIP=$((COUNT_SKIP + 1))
  fi
  return 0
}

# 1B. SSH keys for the selected target user
_ssh_step_keys() {
  local target="$_SSH_TARGET_USER" preset="" home_dir="" auth_file="" count=""
  if [[ "$_SSH_ADMIN_SELECTED" == "1" ]]; then
    preset="$target"
  fi

  home_dir="$(getent passwd "$target" 2>/dev/null | cut -d: -f6)"
  if [[ -z "$home_dir" ]]; then
    log_warn "Cannot resolve home directory for '${target}'; skipping SSH key import."
    COUNT_WARN=$((COUNT_WARN + 1))
    return 0
  fi
  auth_file="${home_dir}/.ssh/authorized_keys"

  count="$(ssh_count_valid_keys_in_file "$auth_file" 2>/dev/null || true)"
  count="${count:-0}"

  if [[ "$count" -gt 0 ]]; then
    log_ok "SSH public key(s) already present in ${auth_file}."
    ssh_list_authorized_keys
    COUNT_OK=$((COUNT_OK + 1))
    if prompt_yes_no \
      "Overwrite existing ${auth_file} with SSH public keys from a GitHub account?" \
      "Skip to keep your existing authorized_keys untouched."; then
      log_run "Overwriting ${auth_file} from GitHub"
      if run_with_retry "GitHub SSH public key overwrite" ssh_add_pubkey_apply overwrite "$preset"; then
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        log_warn "GitHub SSH public key overwrite failed (existing authorized_keys preserved)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    else
      log_skip "Keep existing authorized_keys"
      COUNT_SKIP=$((COUNT_SKIP + 1))
    fi
    return 0
  fi

  log_warn "No valid SSH public key found in ${auth_file}."
  if [[ -n "${GITHUB_USER:-}" && "$DRY_RUN" != "1" ]] && { [[ "$NON_INTERACTIVE" == "1" ]] || [[ "${SSH_IMPORT_GITHUB_KEYS:-}" == "yes" ]]; }; then
    log_run "Importing SSH public keys from GitHub (${GITHUB_USER}) into ${auth_file}"
    if ssh_import_github_keys_for_user "$GITHUB_USER" "$target" append; then
      COUNT_RUN=$((COUNT_RUN + 1))
    else
      log_warn "GitHub SSH public key import failed (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
  elif prompt_yes_no \
    "Import SSH public keys from a GitHub account into ${auth_file} now?" \
    "Skip if you manage SSH keys externally via cloud-init, Hostinger panel, or Tailscale SSH."; then
    log_run "Importing SSH public keys from GitHub"
    if run_with_retry "GitHub SSH public key import" ssh_add_pubkey_apply append "$preset"; then
      COUNT_RUN=$((COUNT_RUN + 1))
    else
      log_warn "GitHub SSH public key import failed (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
  else
    log_skip "GitHub SSH public key import"
    COUNT_SKIP=$((COUNT_SKIP + 1))
  fi
  return 0
}

# 1C. Key-only SSH hardening with anti-lockout guard
_ssh_step_hardening() {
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

  run_check_or_prompt_env \
    "ENABLE_SSH_HARDENING" \
    "SSH access & key-only hardening" \
    ssh_check \
    ssh_show_status \
    "Harden SSH (disable password auth, enable pubkey auth, validate & reload)?" \
    "Skip if SSH is already customized/managed elsewhere." \
    ssh_apply
  return 0
}

# 1D. Guarded root SSH lockdown
_ssh_step_root_lock() {
  if root_ssh_lock_check; then
    log_ok "Root SSH login lockdown (PermitRootLogin no) — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  if ! _has_nonroot_verified_keys; then
    local lv="${LOCK_ROOT_SSH:-ask}"
    case "${lv,,}" in
      yes|y|true|1)
        log_err "Refusing to lock root SSH: no valid SSH public keys found for a non-root admin user (anti-lockout guard)."
        COUNT_WARN=$((COUNT_WARN + 1))
        ;;
      *)
        log_skip "Root SSH login lockdown — skipped (no non-root user with verified SSH keys)."
        COUNT_SKIP=$((COUNT_SKIP + 1))
        ;;
    esac
    return 0
  fi

  run_check_or_prompt_env \
    "LOCK_ROOT_SSH" \
    "Root SSH login lockdown (PermitRootLogin no)" \
    root_ssh_lock_check \
    root_ssh_lock_status \
    "Disable root SSH login (PermitRootLogin no) now that '${_NONROOT_LOCK_USER}' has verified SSH key(s)?" \
    "Skip to keep root SSH login enabled." \
    root_ssh_lock_apply
  return 0
}

run_block_ssh() {
  log_section "Block 1: Admin User, SSH Keys & Hardening"
  _ssh_step_admin_user
  _ssh_step_keys
  _ssh_step_hardening
  _ssh_step_root_lock
}

# Standalone: --only admin-user (admin user provisioning + guarded root lockdown)
run_block_admin_user() {
  log_section "Admin User & Guarded Root SSH Lock"
  _ssh_step_admin_user
  _ssh_step_root_lock
}
