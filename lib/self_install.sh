#!/usr/bin/env bash
# Persistent host CLI installer & updater for VPS-Onboard (`config` / `vps-onboard`).
# Installs only runtime files into $VPS_ONBOARD_INSTALL_DIR (/usr/local/lib/vps-onboard)
# and exposes /usr/local/bin/config (plus vps-onboard symlink) without /tmp residue.

VPS_ONBOARD_REPO="${VPS_ONBOARD_REPO:-luc457x/VPS-Onboard}"
VPS_ONBOARD_REF="${VPS_ONBOARD_REF:-master}"
VPS_ONBOARD_TARBALL_URL="${VPS_ONBOARD_TARBALL_URL:-https://github.com/${VPS_ONBOARD_REPO}/archive/refs/heads/${VPS_ONBOARD_REF}.tar.gz}"
VPS_ONBOARD_INSTALL_DIR="${VPS_ONBOARD_INSTALL_DIR:-/usr/local/lib/vps-onboard}"
VPS_ONBOARD_BIN_DIR="${VPS_ONBOARD_BIN_DIR:-/usr/local/bin}"
_VPS_CLI_MARKER="# Managed by VPS-Onboard (config CLI)"

_self_install_validate_source() {
  local src_dir="${1:-}"
  [[ -n "$src_dir" && -d "$src_dir" ]] || return 1
  [[ -f "${src_dir}/install.sh" ]] || return 1
  [[ -f "${src_dir}/.env.example" ]] || return 1
  [[ -f "${src_dir}/lib/common.sh" ]] || return 1
  [[ -f "${src_dir}/phases/phase1/run.sh" ]] || return 1
  return 0
}

_self_install_check_bin_target() {
  local bin_path="$1"
  local alias_path="${2:-}"
  if [[ -e "$bin_path" || -L "$bin_path" ]]; then
    if [[ ! -f "$bin_path" ]] || ! grep -Fq "$_VPS_CLI_MARKER" "$bin_path" 2>/dev/null; then
      log_err "Refusing to overwrite unrelated existing command/symlink at ${bin_path} (missing VPS-Onboard marker)."
      return 1
    fi
  fi
  if [[ -n "$alias_path" && ( -e "$alias_path" || -L "$alias_path" ) ]]; then
    if [[ -L "$alias_path" ]]; then
      local link_target=""
      link_target="$(readlink "$alias_path" 2>/dev/null || true)"
      if [[ "$link_target" != "config" && "$link_target" != "$bin_path" ]]; then
        if [[ ! -f "$alias_path" ]] || ! grep -Fq "$_VPS_CLI_MARKER" "$alias_path" 2>/dev/null; then
          log_err "Refusing to overwrite unrelated existing symlink at ${alias_path}."
          return 1
        fi
      fi
    elif [[ ! -f "$alias_path" ]] || ! grep -Fq "$_VPS_CLI_MARKER" "$alias_path" 2>/dev/null; then
      log_err "Refusing to overwrite unrelated existing command at ${alias_path}."
      return 1
    fi
  fi
  return 0
}

_self_install_write_wrapper() {
  local bin_dir="$1"
  local install_dir="$2"
  local bin_path="${bin_dir}/config"
  local tmp_bin=""

  tmp_bin="$(mktemp "${bin_dir}/.config.tmp.XXXXXX")" || return 1
  chmod 755 "$tmp_bin" || { rm -f "$tmp_bin"; return 1; }

  {
    printf '#!/usr/bin/env bash\n'
    printf '%s\n' "$_VPS_CLI_MARKER"
    printf 'set -euo pipefail\n'
    printf 'INSTALL_DIR=%q\n' "$install_dir"
    printf 'BIN_DIR=%q\n' "$bin_dir"
    cat <<'EOF'

export VPS_ONBOARD_INSTALL_DIR="${VPS_ONBOARD_INSTALL_DIR:-$INSTALL_DIR}"
export VPS_ONBOARD_BIN_DIR="${VPS_ONBOARD_BIN_DIR:-$BIN_DIR}"

read_only=0
has_mutating_cli=0
for arg in "$@"; do
  case "$arg" in
    --dry-run|--list|-h|--help)
      read_only=1
      ;;
    --install-cli|--update)
      has_mutating_cli=1
      ;;
  esac
done

if [[ "$has_mutating_cli" -eq 1 ]]; then
  read_only=0
  for arg in "$@"; do
    [[ "$arg" == "--dry-run" ]] && read_only=1
  done
fi

if [[ ! -x "${INSTALL_DIR}/install.sh" ]]; then
  printf 'Error: VPS-Onboard runtime missing at %s/install.sh\n' "$INSTALL_DIR" >&2
  exit 1
fi

if [[ "${EUID:-$(id -u)}" -ne 0 && "$read_only" -eq 0 ]]; then
  if command -v sudo >/dev/null 2>&1 && [[ -t 0 ]]; then
    exec sudo -E "${INSTALL_DIR}/install.sh" "$@"
  fi
  printf 'Error: root privileges required. Run: sudo config%s (or pass --dry-run)\n' "${*:+ $*}" >&2
  exit 1
fi

exec "${INSTALL_DIR}/install.sh" "$@"
EOF
  } > "$tmp_bin" || { rm -f "$tmp_bin"; return 1; }

  chmod 755 "$tmp_bin" || { rm -f "$tmp_bin"; return 1; }
  mv "$tmp_bin" "$bin_path" || { rm -f "$tmp_bin"; return 1; }
  ln -sfn config "${bin_dir}/vps-onboard" || return 1
  return 0
}

self_install_cli() {
  local src_dir="${1:-${SCRIPT_DIR:-${VPS_REPO_ROOT:-}}}"
  if ! _self_install_validate_source "$src_dir"; then
    log_err "Cannot install config CLI: incomplete runtime source at '${src_dir}'."
    return 1
  fi

  local install_dir="$VPS_ONBOARD_INSTALL_DIR"
  local bin_dir="$VPS_ONBOARD_BIN_DIR"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    log_skip "[dry-run] Would install 'config' CLI (${bin_dir}/config -> ${install_dir})."
    return 0
  fi

  local install_parent
  install_parent="$(dirname "$install_dir")"
  mkdir -p "$install_parent" "$bin_dir" || return 1

  _self_install_check_bin_target "${bin_dir}/config" "${bin_dir}/vps-onboard" || return 1

  local stage_dir=""
  stage_dir="$(mktemp -d "${install_parent}/.vps-onboard-stage.XXXXXX")" || return 1
  chmod 755 "$stage_dir" || { rm -rf "$stage_dir"; return 1; }

  cp -a "${src_dir}/install.sh" "${stage_dir}/install.sh" \
    && cp -a "${src_dir}/.env.example" "${stage_dir}/.env.example" \
    && cp -a "${src_dir}/lib" "${stage_dir}/lib" \
    && cp -a "${src_dir}/phases" "${stage_dir}/phases" \
    || { rm -rf "$stage_dir"; return 1; }

  if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    chown -R 0:0 "$stage_dir" || { rm -rf "$stage_dir"; return 1; }
  fi

  local version_str=""
  if cmd_exists git && [[ -d "${src_dir}/.git" ]]; then
    version_str="$(git -C "$src_dir" rev-parse --short HEAD 2>/dev/null || true)"
  fi
  if [[ -z "$version_str" && -f "${src_dir}/VERSION" ]]; then
    version_str="$(head -n 1 "${src_dir}/VERSION" 2>/dev/null || true)"
    version_str="${version_str//[[:space:]]/}"
  fi
  if [[ -z "$version_str" ]]; then
    version_str="${VPS_ONBOARD_REF}-$(date -u +%Y%m%d)"
  fi
  printf '%s\n' "$version_str" > "${stage_dir}/VERSION" || { rm -rf "$stage_dir"; return 1; }

  find "$stage_dir" -type d -exec chmod 755 {} + || { rm -rf "$stage_dir"; return 1; }
  find "$stage_dir" -type f -name '*.sh' -exec chmod 644 {} + || { rm -rf "$stage_dir"; return 1; }
  chmod 755 "${stage_dir}/install.sh" || { rm -rf "$stage_dir"; return 1; }
  chmod 644 "${stage_dir}/.env.example" "${stage_dir}/VERSION" || { rm -rf "$stage_dir"; return 1; }

  local sh_file=""
  for sh_file in "${stage_dir}/install.sh" "${stage_dir}"/lib/*.sh "${stage_dir}"/phases/*/*.sh; do
    if ! bash -n "$sh_file" 2>/dev/null; then
      log_err "Syntax validation failed in staged runtime file: $sh_file"
      rm -rf "$stage_dir"
      return 1
    fi
  done

  local prev_dir=""
  if [[ -e "$install_dir" ]]; then
    prev_dir="${install_parent}/.vps-onboard-prev.$$"
    rm -rf "$prev_dir" 2>/dev/null || true
    mv "$install_dir" "$prev_dir" || { rm -rf "$stage_dir"; return 1; }
  fi

  if ! mv "$stage_dir" "$install_dir"; then
    rm -rf "$stage_dir"
    if [[ -n "$prev_dir" && -d "$prev_dir" ]]; then
      mv "$prev_dir" "$install_dir" 2>/dev/null || true
    fi
    return 1
  fi
  if [[ -n "$prev_dir" && -d "$prev_dir" ]]; then
    rm -rf "$prev_dir" 2>/dev/null || true
  fi

  if ! _self_install_write_wrapper "$bin_dir" "$install_dir"; then
    return 1
  fi

  log_ok "Installed 'config' CLI (${bin_dir}/config -> ${install_dir}, version ${version_str})."
  return 0
}

_SELF_UPDATE_TMP_DIR=""
_SELF_UPDATE_PREV_INT=""
_SELF_UPDATE_PREV_TERM=""

_self_update_cleanup() {
  if [[ -n "${_SELF_UPDATE_TMP_DIR:-}" && -d "$_SELF_UPDATE_TMP_DIR" ]]; then
    rm -rf "$_SELF_UPDATE_TMP_DIR"
  fi
  _SELF_UPDATE_TMP_DIR=""
}

_self_update_on_signal() {
  local sig="$1"
  _self_update_cleanup
  trap - INT TERM
  kill -s "$sig" "$$"
}

_self_update_restore_traps() {
  _self_update_cleanup
  if [[ -n "$_SELF_UPDATE_PREV_INT" ]]; then
    eval "$_SELF_UPDATE_PREV_INT"
  else
    trap - INT
  fi
  if [[ -n "$_SELF_UPDATE_PREV_TERM" ]]; then
    eval "$_SELF_UPDATE_PREV_TERM"
  else
    trap - TERM
  fi
}

self_update_cli() {
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    log_skip "[dry-run] Would download and update 'config' CLI from ${VPS_ONBOARD_TARBALL_URL} into ${VPS_ONBOARD_INSTALL_DIR}."
    return 0
  fi
  if ! cmd_exists curl; then
    log_err "Cannot update config CLI: 'curl' is required."
    return 1
  fi
  if ! cmd_exists tar; then
    log_err "Cannot update config CLI: 'tar' is required."
    return 1
  fi

  local tmp_dl=""
  tmp_dl="$(mktemp -d)" || return 1
  _SELF_UPDATE_TMP_DIR="$tmp_dl"
  _SELF_UPDATE_PREV_INT="$(trap -p INT || true)"
  _SELF_UPDATE_PREV_TERM="$(trap -p TERM || true)"
  trap '_self_update_on_signal INT' INT
  trap '_self_update_on_signal TERM' TERM
  trap '_self_update_restore_traps' RETURN

  local tarball="${tmp_dl}/vps-onboard.tar.gz"
  local extract_dir="${tmp_dl}/src"
  mkdir -p "$extract_dir" || return 1

  log_run "Downloading latest VPS-Onboard (${VPS_ONBOARD_REF})..."
  if ! curl -fsSL "$VPS_ONBOARD_TARBALL_URL" -o "$tarball"; then
    log_err "Failed to download ${VPS_ONBOARD_TARBALL_URL}."
    return 1
  fi

  if ! tar -xzf "$tarball" --no-same-owner --strip-components=1 -C "$extract_dir"; then
    log_err "Failed to extract downloaded archive."
    return 1
  fi

  if ! _self_install_validate_source "$extract_dir"; then
    log_err "Downloaded archive is missing required VPS-Onboard runtime files."
    return 1
  fi

  if ! self_install_cli "$extract_dir"; then
    return 1
  fi

  log_ok "Updated 'config' CLI at ${VPS_ONBOARD_BIN_DIR}/config."
  return 0
}

maybe_auto_self_install() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    return 0
  fi
  if [[ "${DRY_RUN:-0}" == "1" || "${NON_INTERACTIVE:-0}" == "1" || "${VPS_NO_SELF_INSTALL:-0}" == "1" ]]; then
    return 0
  fi
  if [[ ! -t 0 || ! -t 1 ]]; then
    return 0
  fi

  local src_real="" dest_real=""
  src_real="$(readlink -f "${SCRIPT_DIR:-${VPS_REPO_ROOT:-}}" 2>/dev/null || printf '%s' "${SCRIPT_DIR:-}")"
  dest_real="$(readlink -f "$VPS_ONBOARD_INSTALL_DIR" 2>/dev/null || printf '%s' "$VPS_ONBOARD_INSTALL_DIR")"

  if [[ "$src_real" != "$dest_real" || ! -x "${VPS_ONBOARD_BIN_DIR}/config" ]]; then
    if ! self_install_cli "${SCRIPT_DIR:-${VPS_REPO_ROOT:-}}"; then
      log_warn "Could not auto-install 'config' CLI (continuing with current run)."
    fi
  fi
  return 0
}
