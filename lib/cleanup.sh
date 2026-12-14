#!/usr/bin/env bash
# Safe configuration archiving and obsolete file cleanup helpers for VPS-Onboard.
# Designed to be sourced after lib/common.sh under `set -uo pipefail`.
# Never deletes persistent data directories, Let's Encrypt acme.json, or master .env.

COUNT_CLEANED="${COUNT_CLEANED:-0}"
_VPS_RECONFIGURED_DOCKER="${_VPS_RECONFIGURED_DOCKER:-0}"
_LAST_ARCHIVE_PATH=""
_ARCHIVE_SEQ=0

cleanup_reset_run_state() {
  _VPS_RECONFIGURED_DOCKER=0
}

# _cleanup_is_protected_path <path>
# Returns 0 if <path> is protected and must NEVER be deleted by automated cleanup.
_cleanup_is_protected_path() {
  local raw="${1:-}"
  [[ -n "$raw" ]] || return 0

  # Normalize trailing slashes (keep "/" as "/")
  local path="$raw"
  while [[ "$path" != "/" && "$path" == */ ]]; do
    path="${path%/}"
  done

  local srv_root="${SRV_ROOT:-/srv}"
  srv_root="${srv_root%/}"
  local env_file="${ENV_FILE:-${srv_root}/infra/.env}"
  env_file="${env_file%/}"

  case "$path" in
    "/"|"/etc"|"/srv"|"/var"|"/usr"|"/home"|"/root"|"/tmp"|"$srv_root"|"$env_file")
      return 0
      ;;
    */pgdata|*/pgdata/*|\
    */data/redis/data|*/data/redis/data/*|\
    */etc-pihole|*/etc-pihole/*|\
    */etc-dnsmasq.d|*/etc-dnsmasq.d/*|\
    */prometheus/data|*/prometheus/data/*|\
    */windmill/worker_logs|*/windmill/worker_logs/*|\
    */openbot/workspace|*/openbot/workspace/*|\
    */gdrive|*/gdrive/*|\
    */acme/acme.json)
      return 0
      ;;
  esac

  local gdrive_mount="${GDRIVE_MOUNT_PATH:-}"
  gdrive_mount="${gdrive_mount%/}"
  if [[ -n "$gdrive_mount" && ( "$path" == "$gdrive_mount" || "$path" == "${gdrive_mount}/"* ) ]]; then
    return 0
  fi

  return 1
}

# safe_remove_file <file_path> [reason]
# Safely removes a regular non-symlink file after checking path protection and dry-run.
safe_remove_file() {
  local file_path="${1:-}"
  local reason="${2:-}"

  [[ -n "$file_path" ]] || return 0
  if [[ ! -f "$file_path" || -L "$file_path" ]]; then
    return 0
  fi

  if _cleanup_is_protected_path "$file_path"; then
    log_warn "Refusing to delete protected path: $file_path"
    return 1
  fi

  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    log_skip "[dry-run] Would remove obsolete file: ${file_path}${reason:+ ($reason)}"
    return 0
  fi

  rm -f "$file_path" || return 1
  COUNT_CLEANED=$((COUNT_CLEANED + 1))
  log_info "Cleaned up obsolete file: ${file_path}${reason:+ ($reason)}"
  return 0
}

# archive_config_file <file_path> <scope> [mode]
# mode: "archive" (default, stores under $VPS_ARCHIVE_DIR/$scope) or "inline" (<file>.bak.<ts>)
# Sets _LAST_ARCHIVE_PATH to the created archive path.
archive_config_file() {
  local file_path="${1:-}"
  local scope="${2:-general}"
  local mode="${3:-archive}"

  _LAST_ARCHIVE_PATH=""
  [[ -n "$file_path" && -f "$file_path" ]] || return 0
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    return 0
  fi

  _ARCHIVE_SEQ=$((_ARCHIVE_SEQ + 1))
  local ts=""
  ts="$(date +%Y%m%d%H%M%S)-$(printf '%03d' "$_ARCHIVE_SEQ")"

  local dest=""
  if [[ "$mode" == "inline" ]]; then
    dest="${file_path}.bak.${ts}"
    cp -a "$file_path" "$dest" || return 1
  else
    local archive_root="${VPS_ARCHIVE_DIR:-${SRV_ROOT:-/srv}/infra/.reconfig-archives}"
    local dest_dir="${archive_root}/${scope}"
    mkdir -p "$archive_root" "$dest_dir" || return 1
    chmod 700 "$archive_root" "$dest_dir" 2>/dev/null || true

    local base=""
    base="$(basename "$file_path")"
    dest="${dest_dir}/${base}.${ts}.bak"
    cp -a "$file_path" "$dest" || return 1

    local base_lc="${base,,}"
    if [[ "$base" == ".env" || "$base_lc" == *password* || "$base_lc" == *secret* || "$base_lc" == *key* || "$base_lc" == *token* ]]; then
      chmod 600 "$dest" 2>/dev/null || true
    fi
  fi

  _LAST_ARCHIVE_PATH="$dest"
  return 0
}

# prune_old_archives <scope> [filename_prefix] [keep_count]
# Retains the newest <keep_count> archives in $VPS_ARCHIVE_DIR/$scope and safely removes older ones.
prune_old_archives() {
  local scope="${1:-}"
  local filename_prefix="${2:-}"
  local keep="${3:-${VPS_RECONFIG_KEEP_ARCHIVES:-3}}"

  [[ -n "$scope" ]] || return 0
  if [[ ! "$keep" =~ ^[0-9]+$ ]]; then
    keep=3
  fi

  local archive_root="${VPS_ARCHIVE_DIR:-${SRV_ROOT:-/srv}/infra/.reconfig-archives}"
  local dest_dir="${archive_root}/${scope}"
  [[ -d "$dest_dir" ]] || return 0

  local prev_nullglob=0 prev_dotglob=0
  shopt -q nullglob && prev_nullglob=1
  shopt -q dotglob && prev_dotglob=1
  shopt -s nullglob dotglob

  local matches=()
  if [[ -n "$filename_prefix" ]]; then
    matches=("${dest_dir}/${filename_prefix}."*.bak)
  else
    matches=("${dest_dir}/"*.bak)
  fi

  if [[ "$prev_nullglob" -eq 0 ]]; then
    shopt -u nullglob
  fi
  if [[ "$prev_dotglob" -eq 0 ]]; then
    shopt -u dotglob
  fi

  [[ "${#matches[@]}" -gt "$keep" ]] || return 0

  local to_remove=()
  local item=""
  while IFS= read -r item; do
    [[ -n "$item" ]] && to_remove+=("$item")
  done < <(
    printf '%s\n' "${matches[@]}" | LC_ALL=C sort -r | awk -v keep="$keep" '
      {
        path = $0
        n = split(path, parts, "/")
        base = parts[n]
        prefix = base
        if (!sub(/\.[0-9]{14}-[0-9]+\.bak$/, "", prefix)) {
          sub(/\.[^.]+\.bak$/, "", prefix)
        }
        cnt[prefix]++
        if (cnt[prefix] > keep) {
          print path
        }
      }
    '
  )

  for item in "${to_remove[@]}"; do
    safe_remove_file "$item" "older archive (> keep=${keep})" || true
  done
  return 0
}

# prune_inline_backups <target_file> [keep_count]
# Retains the newest <keep_count> inline <target_file>.bak.* backups and safely removes older ones.
prune_inline_backups() {
  local target_file="${1:-}"
  local keep="${2:-${VPS_KEEP_INLINE_BACKUPS:-1}}"

  [[ -n "$target_file" ]] || return 0
  if [[ ! "$keep" =~ ^[0-9]+$ ]]; then
    keep=1
  fi

  local prev_nullglob=0
  shopt -q nullglob && prev_nullglob=1
  shopt -s nullglob

  local matches=("${target_file}.bak."*)

  if [[ "$prev_nullglob" -eq 0 ]]; then
    shopt -u nullglob
  fi

  [[ "${#matches[@]}" -gt "$keep" ]] || return 0

  local sorted=()
  local item=""
  while IFS= read -r item; do
    [[ -n "$item" ]] && sorted+=("$item")
  done < <(printf '%s\n' "${matches[@]}" | LC_ALL=C sort -r)

  local idx=0
  for item in "${sorted[@]}"; do
    idx=$((idx + 1))
    if [[ "$idx" -gt "$keep" ]]; then
      safe_remove_file "$item" "older backup (> keep=${keep})" || true
    fi
  done
  return 0
}

# cleanup_stale_temp_files <dir>
# Safely removes leftover VPS-Onboard temp files directly inside <dir>.
cleanup_stale_temp_files() {
  local dir="${1:-}"
  [[ -n "$dir" && -d "$dir" ]] || return 0

  local prev_nullglob=0
  shopt -q nullglob && prev_nullglob=1
  shopt -s nullglob

  local f=""
  for f in \
    "${dir}/.env.tmp."* \
    "${dir}/.env.set."* \
    "${dir}/.env.render."* \
    "${dir}/.remote_write_password."* \
    "${dir}/.seccomp.json."* \
    "${dir}/.hosts.tmp."* \
    "${dir}/authorized_keys.tmp."*; do
    safe_remove_file "$f" "stale temp file" || true
  done

  if [[ "$prev_nullglob" -eq 0 ]]; then
    shopt -u nullglob
  fi
  return 0
}

# cleanup_post_reconfigure_summary
# Offers optional safe Docker dangling image cleanup if any stack was reconfigured.
cleanup_post_reconfigure_summary() {
  if [[ "${_VPS_RECONFIGURED_DOCKER:-0}" == "1" && "${DRY_RUN:-0}" != "1" ]]; then
    if cmd_exists docker && docker info >/dev/null 2>&1 && is_interactive; then
      if prompt_yes_no \
        "Remove unused dangling Docker images left over from reconfiguration ('docker image prune -f')?" \
        "Safe — only removes untagged/dangling images; never removes volumes, containers, or active images."; then
        if docker image prune -f >/dev/null 2>&1; then
          log_ok "Pruned unused dangling Docker images."
        else
          log_warn "Could not prune dangling Docker images."
        fi
      fi
    fi
  fi
  return 0
}
