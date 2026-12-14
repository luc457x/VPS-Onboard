#!/usr/bin/env bash
# Phase 1 Block 7: Admin User, SSH Keys & Hardening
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
      archive_config_file "$auth_file" "ssh" inline || return 1
      chmod 600 "$_LAST_ARCHIVE_PATH" || return 1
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
    prune_inline_backups "$auth_file" || true
    cleanup_stale_temp_files "$ssh_dir" || true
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
  local target_port="${SSH_PORT:-22}"
  if [[ "$target_port" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$effective_cfg" | grep -qx "port ${target_port}" || return 1
  fi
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

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local cur_port="${SSH_PORT:-22}"
    local new_port=""
    printf 'SSH port [%s]: ' "$cur_port"
    if IFS= read -r new_port; then
      new_port="${new_port#"${new_port%%[![:space:]]*}"}"
      new_port="${new_port%"${new_port##*[![:space:]]}"}"
      new_port="${new_port:-$cur_port}"
      if [[ "$new_port" =~ ^[0-9]+$ && "$new_port" -ge 1 && "$new_port" -le 65535 ]]; then
        export SSH_PORT="$new_port"
        if [[ -f "${ENV_FILE:-}" ]]; then
          set_env_var "SSH_PORT" "$new_port" "$ENV_FILE" || true
        fi
      else
        log_err "Invalid SSH port '${new_port}' (must be 1-65535)."
        return 1
      fi
    fi
  fi

  local conf_dir
  conf_dir="$(dirname "$SSH_HARDENING_CONF")"
  mkdir -p "$conf_dir"

  # Ensure main sshd_config includes drop-in directory
  if [[ -f "$SSH_MAIN_CONF" ]] && ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSH_MAIN_CONF"; then
    archive_config_file "$SSH_MAIN_CONF" "ssh" inline || return 1
    local tmp_main
    tmp_main="$(mktemp)"
    {
      printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
      cat "$SSH_MAIN_CONF"
    } > "$tmp_main"
    chmod 644 "$tmp_main"
    mv "$tmp_main" "$SSH_MAIN_CONF"
  fi

  local backup_file=""
  if [[ -f "$SSH_HARDENING_CONF" ]]; then
    archive_config_file "$SSH_HARDENING_CONF" "ssh" inline || return 1
    backup_file="$_LAST_ARCHIVE_PATH"
  fi

  local ssh_port="${SSH_PORT:-22}"
  cat > "$SSH_HARDENING_CONF" <<'EOF'
# Managed by Debian 13 VPS bootstrap script
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
EOF
  if [[ -n "$ssh_port" && "$ssh_port" != "22" && "$ssh_port" =~ ^[0-9]+$ ]]; then
    printf 'Port %s\n' "$ssh_port" >> "$SSH_HARDENING_CONF"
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

  # Proactively allow the configured SSH port in active UFW before reloading sshd
  if [[ "$ssh_port" =~ ^[0-9]+$ ]] && cmd_exists ufw; then
    local ufw_out=""
    ufw_out="$(ufw status 2>/dev/null || true)"
    if printf '%s\n' "$ufw_out" | grep -q '^Status: active'; then
      if ! printf '%s\n' "$ufw_out" | grep -Eq "^${ssh_port}(/tcp)?([[:space:]]+\(v6\))?[[:space:]]+ALLOW([[:space:]]|$)"; then
        log_info "Allowing SSH port ${ssh_port}/tcp in active UFW before reloading sshd..."
        ufw allow "${ssh_port}/tcp" comment 'SSH' || return 1
      fi
    fi
  fi

  service_reload_or_restart ssh || service_reload_or_restart sshd || return 1

  # Post-reload verification
  local effective_cfg=""
  effective_cfg="$(sshd -T 2>/dev/null)" || return 1
  printf '%s\n' "$effective_cfg" | grep -qx 'passwordauthentication no' || return 1
  printf '%s\n' "$effective_cfg" | grep -qx 'pubkeyauthentication yes' || return 1
  if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$effective_cfg" | grep -qx "port ${ssh_port}" || return 1
  fi
  prune_inline_backups "$SSH_HARDENING_CONF" || true
  prune_inline_backups "$SSH_MAIN_CONF" || true
  return 0
}

# ---------------------------------------------------------------------------
# Unified Phase 1 SSH flow (admin user first):
#   1A. Create non-root admin user (sudo with password by default; NOPASSWD & docker group opt-in)
#   1B. Import SSH public keys directly into that user's authorized_keys
#   1C. Key-only SSH hardening (PasswordAuthentication no)
#   1D. Guarded root SSH lockdown (PermitRootLogin no)
# ---------------------------------------------------------------------------
SSH_ROOT_LOCK_CONF="${SSH_ROOT_LOCK_CONF:-/etc/ssh/sshd_config.d/01-vps-onboard-root.conf}"
SSH_LEGACY_ROOT_LOCK_CONF="${SSH_LEGACY_ROOT_LOCK_CONF:-/etc/ssh/sshd_config.d/99-vps-onboard-root.conf}"
SUDOERS_DIR="${SUDOERS_DIR:-/etc/sudoers.d}"

_SSH_TARGET_USER="${SUDO_USER:-root}"
_SSH_ADMIN_SELECTED=0
_NONROOT_LOCK_USER=""

_admin_is_true() {
  case "${1,,}" in
    yes|y|true|1) return 0 ;;
    *) return 1 ;;
  esac
}

_admin_nopasswd_enabled() {
  _admin_is_true "${ADMIN_SUDO_NOPASSWD:-false}"
}

_admin_docker_group_enabled() {
  _admin_is_true "${ADMIN_DOCKER_GROUP:-false}"
}

_admin_user_has_password() {
  local user="$1"
  local status=""
  status="$(passwd -S "$user" 2>/dev/null | awk '{print $2}' || true)"
  [[ "$status" == "P" ]]
}

_admin_sudoers_matches_policy() {
  local sudoers_file="$1"
  local user="$2"
  [[ -f "$sudoers_file" ]] || return 1
  if _admin_nopasswd_enabled; then
    grep -Eq "^${user}[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+NOPASSWD:ALL$" "$sudoers_file"
  else
    grep -Eq "^${user}[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+ALL$" "$sudoers_file" \
      && ! grep -Fq "NOPASSWD" "$sudoers_file"
  fi
}

_admin_user_has_sudo_grant() {
  local user="$1"
  local sudoers_file="${SUDOERS_DIR}/90-vps-onboard-${user}"
  if id -nG "$user" 2>/dev/null | grep -qw 'sudo'; then
    return 0
  fi
  if [[ -f "$sudoers_file" ]] && grep -Eq "^${user}[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+(NOPASSWD:)?ALL$" "$sudoers_file"; then
    return 0
  fi
  return 1
}

_admin_user_can_sudo() {
  local user="$1"
  local sudoers_file="${SUDOERS_DIR}/90-vps-onboard-${user}"
  _admin_user_has_sudo_grant "$user" || return 1
  if [[ -f "$sudoers_file" ]] && grep -Eq "^${user}[[:space:]]+ALL=\(ALL(:ALL)?\)[[:space:]]+NOPASSWD:ALL$" "$sudoers_file"; then
    return 0
  fi
  _admin_user_has_password "$user"
}

_ssh_prompt_admin_password() {
  local user="$1"
  local pw1="" pw2=""
  log_info "Set a sudo password for '${user}' (required because ADMIN_SUDO_NOPASSWD=false; SSH stays key-only)."
  printf 'Sudo password for %s (min 8 chars; Enter to skip and set later with passwd %s): ' "$user" "$user" >&2
  if [[ -t 0 ]]; then
    IFS= read -rs pw1 || true
    printf '\n' >&2
  else
    IFS= read -r pw1 || true
  fi
  if [[ -z "$pw1" ]]; then
    log_warn "No sudo password set for '${user}' yet. Run 'passwd ${user}' before locking root SSH."
    return 0
  fi
  if [[ "${#pw1}" -lt 8 ]]; then
    log_err "Sudo password must be at least 8 characters."
    return 1
  fi
  printf 'Confirm sudo password for %s: ' "$user" >&2
  if [[ -t 0 ]]; then
    IFS= read -rs pw2 || true
    printf '\n' >&2
  else
    IFS= read -r pw2 || true
  fi
  if [[ "$pw1" != "$pw2" ]]; then
    log_err "Passwords did not match."
    return 1
  fi
  printf '%s:%s\n' "$user" "$pw1" | chpasswd || return 1
  log_ok "Sudo password set for '${user}'."
  return 0
}

admin_user_check() {
  local user="${ADMIN_USER:-deploy}"
  id -u "$user" >/dev/null 2>&1 || return 1

  local groups=""
  groups=" $(id -nG "$user" 2>/dev/null || true) "
  [[ "$groups" == *" sudo "* ]] || return 1
  if _admin_docker_group_enabled; then
    [[ "$groups" == *" docker "* ]] || return 1
  else
    [[ "$groups" != *" docker "* ]] || return 1
  fi

  _admin_sudoers_matches_policy "${SUDOERS_DIR}/90-vps-onboard-${user}" "$user" || return 1

  local home_dir=""
  home_dir="$(getent passwd "$user" | cut -d: -f6)"
  [[ -d "${home_dir}/.ssh" ]] || return 1
  return 0
}

admin_user_status() {
  local user="${ADMIN_USER:-deploy}"
  local sudo_policy="password required"
  _admin_nopasswd_enabled && sudo_policy="NOPASSWD:ALL (opt-in)"
  local docker_policy="no (use 'sudo docker'; docker group is root-equivalent)"
  _admin_docker_group_enabled && docker_policy="yes (opt-in; root-equivalent)"

  if ! id -u "$user" >/dev/null 2>&1; then
    log_info "Admin user '${user}' does not exist (target policy: sudo=${sudo_policy}, docker group=${docker_policy})."
  else
    local pw_state="not set"
    _admin_user_has_password "$user" && pw_state="set"
    log_info "Admin user '${user}' exists; groups: $(id -nG "$user" 2>/dev/null || true); sudo password: ${pw_state} (target policy: sudo=${sudo_policy}, docker group=${docker_policy})."
  fi
}

admin_user_apply() {
  local user="${ADMIN_USER:-deploy}"
  if ! [[ "$user" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    log_err "Invalid ADMIN_USER='${user}'."
    return 1
  fi

  getent group sudo >/dev/null 2>&1 || groupadd sudo || return 1
  local target_groups="sudo"
  if _admin_docker_group_enabled; then
    getent group docker >/dev/null 2>&1 || groupadd docker || return 1
    target_groups="sudo,docker"
    log_warn "Adding '${user}' to the 'docker' group (ADMIN_DOCKER_GROUP=true). Note: docker group membership is root-equivalent on the host."
  fi

  if ! id -u "$user" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G "$target_groups" "$user" || return 1
    log_info "Created user '${user}' with group(s): ${target_groups}."
  else
    usermod -aG "$target_groups" "$user" || return 1
    if ! _admin_docker_group_enabled && id -nG "$user" 2>/dev/null | grep -qw docker; then
      gpasswd -d "$user" docker >/dev/null 2>&1 || true
      log_info "Removed '${user}' from root-equivalent 'docker' group (ADMIN_DOCKER_GROUP=false; use 'sudo docker')."
    fi
    log_info "Ensured '${user}' is in group(s): ${target_groups}."
  fi

  mkdir -p "$SUDOERS_DIR" || return 1
  local sudoers_file="${SUDOERS_DIR}/90-vps-onboard-${user}"
  if [[ -f "$sudoers_file" ]]; then
    archive_config_file "$sudoers_file" "ssh" || true
  fi
  if _admin_nopasswd_enabled; then
    log_warn "Granting passwordless sudo (NOPASSWD:ALL) to '${user}' (ADMIN_SUDO_NOPASSWD=true)."
    printf '%s ALL=(ALL:ALL) NOPASSWD:ALL\n' "$user" > "$sudoers_file" || return 1
  else
    printf '%s ALL=(ALL:ALL) ALL\n' "$user" > "$sudoers_file" || return 1
  fi
  chmod 0440 "$sudoers_file" || return 1
  if cmd_exists visudo; then
    if ! visudo -cf "$sudoers_file" >/dev/null 2>&1; then
      log_err "visudo validation failed for ${sudoers_file}; removing."
      rm -f "$sudoers_file"
      return 1
    fi
  fi

  if ! _admin_nopasswd_enabled && ! _admin_user_has_password "$user"; then
    if [[ -n "${ADMIN_PASSWORD_HASH:-}" ]]; then
      if [[ "${ADMIN_PASSWORD_HASH}" != \$* ]]; then
        log_err "ADMIN_PASSWORD_HASH must be a crypt hash (e.g. generated with 'openssl passwd -6')."
        return 1
      fi
      printf '%s:%s\n' "$user" "$ADMIN_PASSWORD_HASH" | chpasswd -e || return 1
      log_ok "Applied ADMIN_PASSWORD_HASH for '${user}'."
    elif is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      run_with_retry "Set sudo password for '${user}'" _ssh_prompt_admin_password "$user" || true
    else
      log_warn "Admin user '${user}' requires a sudo password (ADMIN_SUDO_NOPASSWD=false) but has no password set yet. Run 'passwd ${user}' (or provide ADMIN_PASSWORD_HASH / opt-in ADMIN_SUDO_NOPASSWD=true) before locking root SSH."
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
  if [[ "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" && -f "$SSH_LEGACY_ROOT_LOCK_CONF" ]]; then
    return 1
  fi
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

  if ! _admin_user_has_sudo_grant "$user"; then
    log_err "Refusing to lock root SSH: admin user '${user}' does not have sudo privileges (anti-lockout guard)."
    return 1
  fi

  if ! _admin_user_can_sudo "$user"; then
    log_err "Refusing to lock root SSH: admin user '${user}' requires a sudo password (ADMIN_SUDO_NOPASSWD=false) but has no password set yet (anti-lockout guard). Run 'passwd ${user}' first or set ADMIN_SUDO_NOPASSWD=true."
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
    archive_config_file "$SSH_MAIN_CONF" "ssh" inline || return 1
    local tmp_main
    tmp_main="$(mktemp)"
    {
      printf 'Include /etc/ssh/sshd_config.d/*.conf\n'
      cat "$SSH_MAIN_CONF"
    } > "$tmp_main"
    chmod 644 "$tmp_main"
    mv "$tmp_main" "$SSH_MAIN_CONF"
  fi

  local backup_file="" legacy_backup=""
  if [[ -f "$SSH_ROOT_LOCK_CONF" ]]; then
    archive_config_file "$SSH_ROOT_LOCK_CONF" "ssh" inline || return 1
    backup_file="$_LAST_ARCHIVE_PATH"
  fi
  if [[ "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" && -f "$SSH_LEGACY_ROOT_LOCK_CONF" ]]; then
    archive_config_file "$SSH_LEGACY_ROOT_LOCK_CONF" "ssh" inline || return 1
    legacy_backup="$_LAST_ARCHIVE_PATH"
    rm -f "$SSH_LEGACY_ROOT_LOCK_CONF" || return 1
  fi

  cat > "$SSH_ROOT_LOCK_CONF" <<'EOF'
# Managed by VPS-Onboard
PermitRootLogin no
EOF
  chmod 644 "$SSH_ROOT_LOCK_CONF"

  _revert_root_lock_files() {
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      mv "$backup_file" "$SSH_ROOT_LOCK_CONF"
    else
      rm -f "$SSH_ROOT_LOCK_CONF"
    fi
    if [[ -n "$legacy_backup" && -f "$legacy_backup" && "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" ]]; then
      mv "$legacy_backup" "$SSH_LEGACY_ROOT_LOCK_CONF"
    fi
  }

  if ! sshd -t; then
    log_err "sshd -t failed! Reverting ${SSH_ROOT_LOCK_CONF}."
    _revert_root_lock_files
    return 1
  fi

  service_reload_or_restart ssh || service_reload_or_restart sshd || {
    _revert_root_lock_files
    return 1
  }

  local post_cfg=""
  post_cfg="$(sshd -T 2>/dev/null || true)"
  if ! printf '%s\n' "$post_cfg" | grep -qx 'permitrootlogin no'; then
    log_err "Post-reload verification failed: 'sshd -T' does not report 'permitrootlogin no' (earlier drop-in may override ${SSH_ROOT_LOCK_CONF}). Reverting."
    _revert_root_lock_files
    service_reload_or_restart ssh || service_reload_or_restart sshd || true
    return 1
  fi
  prune_inline_backups "$SSH_ROOT_LOCK_CONF" || true
  if [[ "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" ]]; then
    prune_inline_backups "$SSH_LEGACY_ROOT_LOCK_CONF" 0 || true
  fi
  return 0
}

root_ssh_unlock_apply() {
  local has_lock=0 has_legacy=0
  [[ -f "$SSH_ROOT_LOCK_CONF" ]] && has_lock=1
  [[ "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" && -f "$SSH_LEGACY_ROOT_LOCK_CONF" ]] && has_legacy=1
  if [[ "$has_lock" -eq 0 && "$has_legacy" -eq 0 ]]; then
    return 0
  fi

  local backup_file="" legacy_backup=""
  if [[ "$has_lock" -eq 1 ]]; then
    archive_config_file "$SSH_ROOT_LOCK_CONF" "ssh" || return 1
    backup_file="$_LAST_ARCHIVE_PATH"
    rm -f "$SSH_ROOT_LOCK_CONF" || return 1
  fi
  if [[ "$has_legacy" -eq 1 ]]; then
    archive_config_file "$SSH_LEGACY_ROOT_LOCK_CONF" "ssh" || return 1
    legacy_backup="$_LAST_ARCHIVE_PATH"
    rm -f "$SSH_LEGACY_ROOT_LOCK_CONF" || return 1
  fi

  if ! sshd -t; then
    log_err "sshd -t failed after removing root SSH lock drop-in! Reverting."
    if [[ -n "$backup_file" && -f "$backup_file" ]]; then
      cp -a "$backup_file" "$SSH_ROOT_LOCK_CONF"
    fi
    if [[ -n "$legacy_backup" && -f "$legacy_backup" ]]; then
      cp -a "$legacy_backup" "$SSH_LEGACY_ROOT_LOCK_CONF"
    fi
    return 1
  fi

  service_reload_or_restart ssh || service_reload_or_restart sshd || return 1
  if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]]; then
    set_env_var "LOCK_ROOT_SSH" "no" "$ENV_FILE" || true
  fi
  prune_old_archives "ssh" "$(basename "$SSH_ROOT_LOCK_CONF")" || true
  prune_inline_backups "$SSH_ROOT_LOCK_CONF" 0 || true
  if [[ "$SSH_LEGACY_ROOT_LOCK_CONF" != "$SSH_ROOT_LOCK_CONF" ]]; then
    prune_old_archives "ssh" "$(basename "$SSH_LEGACY_ROOT_LOCK_CONF")" || true
    prune_inline_backups "$SSH_LEGACY_ROOT_LOCK_CONF" 0 || true
  fi
  log_ok "Re-enabled root SSH login (removed ${SSH_ROOT_LOCK_CONF})."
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
    local grp_desc="sudo"
    _admin_docker_group_enabled && grp_desc="sudo, docker"
    local sudo_desc="password required"
    _admin_nopasswd_enabled && sudo_desc="NOPASSWD:ALL"
    log_ok "Admin user '${user}' (${grp_desc}; ${sudo_desc}) — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    _SSH_TARGET_USER="$user"
    _SSH_ADMIN_SELECTED=1
    if prompt_reconfigure \
      "Admin user '${user}'" \
      "Reconfigure admin user '${user}' (refresh groups/sudoers/password or switch admin user)?" \
      "Skip (default) to keep '${user}' untouched."; then
      local old_user="$user"
      if is_interactive; then
        if ! run_with_retry "Admin username" _ssh_prompt_admin_username; then
          COUNT_WARN=$((COUNT_WARN + 1))
          return 0
        fi
      fi
      user="${ADMIN_USER:-deploy}"
      log_run "Reconfiguring admin user (${user})"
      local prev_reconf="${VPS_RECONFIGURING:-0}"
      export VPS_RECONFIGURING=1
      if run_with_retry "Admin user provisioning (${user})" admin_user_apply; then
        export VPS_RECONFIGURING="$prev_reconf"
        log_ok "Admin user '${user}' — reconfigured."
        COUNT_RUN=$((COUNT_RUN + 1))
        _SSH_TARGET_USER="$user"
        _SSH_ADMIN_SELECTED=1
        if [[ "$user" != "$old_user" && "$old_user" != "${SUDO_USER:-}" && -f "${SUDOERS_DIR}/90-vps-onboard-${old_user}" ]]; then
          if prompt_yes_no \
            "Remove old managed sudoers drop-in for '${old_user}' (${SUDOERS_DIR}/90-vps-onboard-${old_user})?" \
            "Safe — archives the old sudoers file first and never deletes the Linux user or home directory."; then
            archive_config_file "${SUDOERS_DIR}/90-vps-onboard-${old_user}" "ssh" || true
            safe_remove_file "${SUDOERS_DIR}/90-vps-onboard-${old_user}" "replaced by admin user '${user}'" || true
            prune_old_archives "ssh" "90-vps-onboard-${old_user}" || true
          fi
        fi
      else
        export VPS_RECONFIGURING="$prev_reconf"
        log_warn "Admin user reconfiguration (${user}) — failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    fi
    return 0
  fi

  admin_user_status
  if prompt_yn_or_env \
    "ENABLE_ADMIN_USER" \
    "Create a non-root login user (sudo; password required by default) BEFORE adding SSH keys?" \
    "Skip to keep using '${SUDO_USER:-root}' or if you manage users externally. Note: 'docker' group is root-equivalent and opt-in (ADMIN_DOCKER_GROUP=true)."; then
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
    if prompt_reconfigure \
      "SSH access & key-only hardening" \
      "Reconfigure SSH access & key-only hardening (or SSH port)?" \
      "Skip (default) to keep current SSH hardening untouched."; then
      log_run "Reconfiguring SSH access & key-only hardening"
      local prev_reconf="${VPS_RECONFIGURING:-0}"
      export VPS_RECONFIGURING=1
      if run_with_retry "SSH access & key-only hardening" ssh_apply; then
        export VPS_RECONFIGURING="$prev_reconf"
        log_ok "SSH access & key-only hardening — reconfigured."
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        export VPS_RECONFIGURING="$prev_reconf"
        log_warn "SSH access & key-only hardening — reconfiguration failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    fi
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
    if prompt_reconfigure \
      "Root SSH login lockdown" \
      "Reconfigure root SSH login lockdown (currently locked: PermitRootLogin no)?" \
      "Skip (default) to keep root SSH login disabled."; then
      local rl_choice=""
      rl_choice="$(prompt_choice \
        "Root SSH login lockdown options:
  [1] Re-apply PermitRootLogin no
  [2] Re-enable root SSH login (remove ${SSH_ROOT_LOCK_CONF})
  [3] Skip / keep current setting (default)" \
        "Select option [1/2/3]" \
        "Keeping root SSH login disabled is recommended.")"
      local prev_reconf="${VPS_RECONFIGURING:-0}"
      export VPS_RECONFIGURING=1
      case "$rl_choice" in
        1)
          if run_with_retry "Root SSH login lockdown" root_ssh_lock_apply; then
            log_ok "Root SSH login lockdown — reconfigured."
            COUNT_RUN=$((COUNT_RUN + 1))
          else
            log_warn "Root SSH login lockdown — reconfiguration failed (continuing)."
            COUNT_WARN=$((COUNT_WARN + 1))
          fi
          ;;
        2)
          if run_with_retry "Re-enable root SSH login" root_ssh_unlock_apply; then
            COUNT_RUN=$((COUNT_RUN + 1))
          else
            log_warn "Re-enabling root SSH login failed (continuing)."
            COUNT_WARN=$((COUNT_WARN + 1))
          fi
          ;;
        *)
          log_skip "Root SSH login lockdown reconfiguration"
          COUNT_SKIP=$((COUNT_SKIP + 1))
          ;;
      esac
      export VPS_RECONFIGURING="$prev_reconf"
    fi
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

  if ! _admin_user_can_sudo "$_NONROOT_LOCK_USER"; then
    local lv="${LOCK_ROOT_SSH:-ask}"
    local guard_reason="requires a sudo password (ADMIN_SUDO_NOPASSWD=false) but has no password set yet (anti-lockout guard). Run 'passwd ${_NONROOT_LOCK_USER}' first or set ADMIN_SUDO_NOPASSWD=true"
    if ! _admin_user_has_sudo_grant "$_NONROOT_LOCK_USER"; then
      guard_reason="does not have sudo group/sudoers access (anti-lockout guard). Grant sudo access or re-run --only admin-user"
    fi
    case "${lv,,}" in
      yes|y|true|1)
        log_err "Refusing to lock root SSH: admin user '${_NONROOT_LOCK_USER}' ${guard_reason}."
        COUNT_WARN=$((COUNT_WARN + 1))
        ;;
      *)
        log_warn "Refusing to lock root SSH: admin user '${_NONROOT_LOCK_USER}' ${guard_reason}."
        COUNT_WARN=$((COUNT_WARN + 1))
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
  log_section "Phase 1 Block 7: Admin User, SSH Keys & Hardening"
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
