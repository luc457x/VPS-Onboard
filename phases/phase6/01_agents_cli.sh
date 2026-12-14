#!/usr/bin/env bash
# Phase 6 Block 1: Optional Interactive Agents CLI & Developer Tools
# - Offered at the end of install.sh (after Phase 5 backups)
# - Per-tool interactive install or skip: Agy, Codex, Claude Code, herdr, tokless
# - Pure automated installs skip automatically via --non-interactive, --skip-agents-cli, or ENABLE_AGENTS_CLI=no

_agents_cli_target_user() {
  if [[ -n "${AGENTS_CLI_TARGET_USER:-}" ]]; then
    printf '%s\n' "$AGENTS_CLI_TARGET_USER"
    return 0
  fi
  local admin="${ADMIN_USER:-deploy}"
  if [[ -n "$admin" ]] && id -u "$admin" >/dev/null 2>&1; then
    printf '%s\n' "$admin"
  else
    printf 'root\n'
  fi
}

_agents_cli_user_home() {
  local user="$1"
  local home_dir=""
  home_dir="$(getent passwd "$user" 2>/dev/null | cut -d: -f6 || true)"
  if [[ -n "$home_dir" ]]; then
    printf '%s\n' "$home_dir"
  elif [[ "$user" == "root" ]]; then
    printf '/root\n'
  else
    printf '/home/%s\n' "$user"
  fi
}

_agents_cli_ensure_local_bin_path() {
  local user="$1"
  local home_dir="$2"
  local local_bin="${home_dir}/.local/bin"

  mkdir -p "$local_bin" || return 1
  if [[ "$user" != "root" ]] && id -u "$user" >/dev/null 2>&1; then
    chown -R "${user}:${user}" "${home_dir}/.local" 2>/dev/null || true
  fi

  local rc_file=""
  for rc_file in "${home_dir}/.bashrc" "${home_dir}/.profile"; do
    if [[ ! -f "$rc_file" ]]; then
      : > "$rc_file"
      if [[ "$user" != "root" ]] && id -u "$user" >/dev/null 2>&1; then
        chown "${user}:${user}" "$rc_file" 2>/dev/null || true
      fi
    fi
    if ! grep -Fq '.local/bin' "$rc_file" 2>/dev/null; then
      printf '\n# Added by VPS-Onboard (Agents CLI PATH)\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$rc_file"
    fi
  done
}

_agents_cli_is_installed() {
  local bin_name="$1"
  local user="$2"
  local home_dir="$3"

  if [[ -x "${home_dir}/.local/bin/${bin_name}" || -x "/usr/local/bin/${bin_name}" ]]; then
    return 0
  fi
  if command -v "$bin_name" >/dev/null 2>&1; then
    return 0
  fi
  if [[ "$user" != "root" ]] && id -u "$user" >/dev/null 2>&1; then
    su - "$user" -c "export PATH=\"\$HOME/.local/bin:\$PATH\"; command -v ${bin_name}" >/dev/null 2>&1 && return 0
  fi
  return 1
}

_agents_cli_ensure_npm() {
  if cmd_exists npm; then
    return 0
  fi
  log_info "npm not found — installing nodejs and npm for Codex CLI..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nodejs npm || return 1
  cmd_exists npm
}

_agents_cli_ensure_curl() {
  if cmd_exists curl && [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    return 0
  fi
  if [[ "$(id -u)" -eq 0 ]]; then
    log_info "Ensuring curl and ca-certificates are installed..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates || return 1
  fi
  cmd_exists curl
}

_agents_cli_su_supports_pty() {
  su --help 2>&1 | grep -Eq '(^|[[:space:]])(-P|--pty)([[:space:],]|$)'
}

_agents_cli_exec_cmd() {
  local cmd="$1"
  local scope="$2"
  local user="$3"
  local home_dir="$4"

  local run_as_user=0
  if [[ "$scope" == "user" && "$user" != "root" ]] && id -u "$user" >/dev/null 2>&1; then
    run_as_user=1
  fi

  local use_tty=0
  if is_interactive && [[ -t 0 && -r /dev/tty && "${FORCE_INTERACTIVE:-0}" != "1" ]]; then
    use_tty=1
  fi

  if [[ "$run_as_user" == "1" ]]; then
    if [[ "$use_tty" == "1" ]]; then
      if _agents_cli_su_supports_pty; then
        su -P - "$user" -c "export PATH=\"\$HOME/.local/bin:\$PATH\"; ${cmd}" </dev/tty
      else
        su - "$user" -c "export PATH=\"\$HOME/.local/bin:\$PATH\"; ${cmd}" </dev/tty
      fi
    else
      su - "$user" -c "export PATH=\"\$HOME/.local/bin:\$PATH\"; ${cmd}" </dev/null
    fi
  else
    if [[ "$scope" == "npm" ]]; then
      if [[ "$use_tty" == "1" ]]; then
        bash -c "$cmd" </dev/tty
      else
        bash -c "$cmd" </dev/null
      fi
    elif [[ "$use_tty" == "1" ]]; then
      HOME="$home_dir" PATH="${home_dir}/.local/bin:${PATH}" bash -c "$cmd" </dev/tty
    else
      HOME="$home_dir" PATH="${home_dir}/.local/bin:${PATH}" bash -c "$cmd" </dev/null
    fi
  fi
}

_AGENTS_CLI_PARTIAL_CONFIG=0

_agents_cli_run_install_attempt() {
  local label="$1"
  local bin_name="$2"
  local install_cmd="$3"
  local scope="$4"
  local user="$5"
  local home_dir="$6"
  local was_installed="$7"

  _AGENTS_CLI_PARTIAL_CONFIG=0
  if _agents_cli_exec_cmd "$install_cmd" "$scope" "$user" "$home_dir"; then
    return 0
  fi

  if [[ "$was_installed" -eq 0 ]] && _agents_cli_is_installed "$bin_name" "$user" "$home_dir"; then
    log_warn "${label} (${bin_name}) binary was installed, but its post-install interactive setup did not finish cleanly."
    if is_interactive && [[ "$DRY_RUN" != "1" ]] && prompt_yes_no \
      "Run '${bin_name}' now as '${user}' to complete configuration?" \
      "Skip to configure it later by running '${bin_name}' as '${user}'."; then
      if _agents_cli_exec_cmd "$bin_name" "$scope" "$user" "$home_dir"; then
        log_ok "${label} (${bin_name}) configured."
        return 0
      fi
      log_warn "${label} (${bin_name}) interactive setup still did not complete cleanly."
    fi
    _AGENTS_CLI_PARTIAL_CONFIG=1
    log_info "You can finish configuring ${label} anytime as '${user}' by running: ${bin_name}"
    if [[ "$bin_name" == "tokless" ]]; then
      log_info "If tokless reports tool-wiring errors, run 'tokless doctor' as '${user}'."
    fi
    return 0
  fi

  return 1
}

_agents_cli_install_one() {
  local label="$1"
  local bin_name="$2"
  local toggle_var="$3"
  local cmd_var="$4"
  local scope="$5"
  local user="$6"
  local home_dir="$7"

  local reinstalling=0
  if _agents_cli_is_installed "$bin_name" "$user" "$home_dir"; then
    log_ok "${label} (${bin_name}) — already installed."
    COUNT_OK=$((COUNT_OK + 1))
    if ! prompt_reconfigure \
      "${label} (${bin_name})" \
      "Reinstall / update ${label} (${bin_name})?" \
      "Skip (default) to keep the installed version."; then
      return 0
    fi
    reinstalling=1
  fi

  if [[ "$reinstalling" -eq 0 ]]; then
    if ! prompt_yn_or_env \
      "$toggle_var" \
      "Install ${label} (${bin_name})?" \
      "Skip if you do not need ${label} on this VPS."; then
      log_skip "${label} (${bin_name})"
      COUNT_SKIP=$((COUNT_SKIP + 1))
      return 0
    fi
  fi

  require_env_vars "$cmd_var" || {
    log_warn "Missing install command variable ${cmd_var} for ${label} (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
    return 0
  }
  local install_cmd="${!cmd_var}"

  if [[ "$scope" == "npm" && "$install_cmd" == *npm* ]]; then
    if ! _agents_cli_ensure_npm; then
      log_warn "Could not install nodejs/npm prerequisite for ${label} (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
      return 0
    fi
  fi

  if [[ "$install_cmd" == *curl* ]]; then
    if ! _agents_cli_ensure_curl; then
      log_warn "Could not install curl/ca-certificates prerequisite for ${label} (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
      return 0
    fi
  fi

  if [[ "$scope" == "user" ]]; then
    _agents_cli_ensure_local_bin_path "$user" "$home_dir" || true
  fi

  log_run "Installing ${label} (${bin_name}) for user '${user}'"
  if run_with_retry "${label} (${bin_name})" _agents_cli_run_install_attempt "$label" "$bin_name" "$install_cmd" "$scope" "$user" "$home_dir" "$reinstalling"; then
    if [[ "${_AGENTS_CLI_PARTIAL_CONFIG:-0}" == "1" ]]; then
      COUNT_WARN=$((COUNT_WARN + 1))
    else
      log_ok "${label} (${bin_name}) installed."
      COUNT_RUN=$((COUNT_RUN + 1))
    fi
  else
    log_warn "${label} (${bin_name}) installation failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}

run_block_agents_cli() {
  log_section "Phase 6: Optional Interactive Agents CLI & Developer Tools"

  if [[ "${SKIP_AGENTS_CLI:-0}" == "1" ]]; then
    log_skip "Agents CLI installation skipped (--skip-agents-cli)."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  if ! prompt_yn_or_env \
    "ENABLE_AGENTS_CLI" \
    "Do you want to install optional Agents CLI & developer tools (Agy, Codex, Claude Code, herdr, tokless)?" \
    "Skip for a minimal/automated server install; you can run '--phase 6' later at any time."; then
    log_skip "Optional Agents CLI & developer tools"
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  local target_user target_home
  target_user="$(_agents_cli_target_user)"
  target_home="$(_agents_cli_user_home "$target_user")"
  log_info "Target user for user-scoped CLIs: ${target_user} (home: ${target_home})"

  _agents_cli_install_one "Agy (Antigravity CLI)"    "agy"     "INSTALL_CLI_AGY"     "CLI_AGY_INSTALL_CMD"     "user" "$target_user" "$target_home"
  _agents_cli_install_one "Codex (OpenAI Codex CLI)" "codex"   "INSTALL_CLI_CODEX"   "CLI_CODEX_INSTALL_CMD"   "npm"  "$target_user" "$target_home"
  _agents_cli_install_one "Claude Code"              "claude"  "INSTALL_CLI_CLAUDE"  "CLI_CLAUDE_INSTALL_CMD"  "user" "$target_user" "$target_home"
  _agents_cli_install_one "herdr"                    "herdr"   "INSTALL_CLI_HERDR"   "CLI_HERDR_INSTALL_CMD"   "user" "$target_user" "$target_home"
  _agents_cli_install_one "tokless"                  "tokless" "INSTALL_CLI_TOKLESS" "CLI_TOKLESS_INSTALL_CMD" "user" "$target_user" "$target_home"
  return 0
}
