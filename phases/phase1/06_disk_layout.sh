#!/usr/bin/env bash
# Phase 1 Block 6: Disk Isolation (100 GB) and Modular Directory Layout
# - Reserves LINUX_RESERVE_GB (default 45G) on / for Debian 13, Docker, Postgres/pgvector, and Prometheus
# - Isolates OpenBot via an ext4 loop image (OPENBOT_DISK_GB=auto -> remainder after 45G Linux + 8G swap, or explicit GB)
# - Idempotently creates /srv/infra, /srv/data, /srv/windmill, /srv/openbot, /srv/openbot/workspace, and .env (chmod 600)

if [[ -n "${OPENBOT_DISK_SIZE+x}" ]]; then
  _OPENBOT_DISK_SIZE_EXPLICIT=1
else
  _OPENBOT_DISK_SIZE_EXPLICIT=0
fi
OPENBOT_DISK_SIZE="${OPENBOT_DISK_SIZE:-10G}"
OPENBOT_IMG_DIR="${OPENBOT_IMG_DIR:-/var/lib/openbot-images}"
SRV_ROOT="${SRV_ROOT:-/srv}"

_CURRENT_OPENBOT_SIZE=""

_get_root_avail_gb() {
  if [[ -n "${OPENBOT_ROOT_AVAIL_GB:-}" && "${OPENBOT_ROOT_AVAIL_GB}" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "${OPENBOT_ROOT_AVAIL_GB}"
    return 0
  fi
  df -Pk / | awk 'NR==2 {print int($4 / 1048576)}'
}

_resolve_openbot_disk_size() {
  if [[ "$_OPENBOT_DISK_SIZE_EXPLICIT" == "1" ]]; then
    printf '%s\n' "$OPENBOT_DISK_SIZE"
    return 0
  fi

  local img_path="${OPENBOT_IMG_DIR}/openbot.img"
  if [[ -f "$img_path" ]]; then
    local existing_size=""
    existing_size="$(du -h --apparent-size "$img_path" 2>/dev/null | awk '{print $1}')"
    if [[ -n "$existing_size" ]]; then
      printf '%s\n' "$existing_size"
      return 0
    fi
  fi

  local gb="${OPENBOT_DISK_GB:-auto}"
  if [[ "$gb" =~ ^[1-9][0-9]*$ ]]; then
    printf '%sG\n' "$gb"
    return 0
  fi

  if [[ -z "$gb" || "${gb,,}" == "auto" ]]; then
    local reserve_gb="${LINUX_RESERVE_GB:-45}"
    if [[ ! "$reserve_gb" =~ ^[0-9]+$ ]]; then
      reserve_gb=45
    fi
    local avail_gb=""
    avail_gb="$(_get_root_avail_gb)"
    if [[ -z "$avail_gb" || ! "$avail_gb" =~ ^[0-9]+$ ]]; then
      return 1
    fi
    local openbot_gb=$((avail_gb - reserve_gb))
    if [[ "$openbot_gb" -lt 1 ]]; then
      return 1
    fi
    printf '%sG\n' "$openbot_gb"
    return 0
  fi

  printf '%s\n' "$OPENBOT_DISK_SIZE"
}

openbot_disk_check() {
  local mount_path="${SRV_ROOT}/openbot/workspace"
  mountpoint -q "$mount_path"
}

openbot_disk_status() {
  local img_path="${OPENBOT_IMG_DIR}/openbot.img"
  local mount_path="${SRV_ROOT}/openbot/workspace"
  log_info "OpenBot isolation status:"
  local size_spec="${_CURRENT_OPENBOT_SIZE:-$OPENBOT_DISK_SIZE}"
  if [[ -f "$img_path" ]]; then
    local size_h=""
    size_h="$(du -h --apparent-size "$img_path" 2>/dev/null | awk '{print $1}')"
    log_info "  Image exists: $img_path ($size_h)"
  else
    log_info "  Image missing: $img_path (will allocate ${size_spec})"
  fi
  log_info "  Mount point:   $mount_path (not mounted)"
  local root_avail=""
  root_avail="$(df -h / | awk 'NR==2 {print $4}')"
  log_info "  Root (/) free: $root_avail (Linux reserve: ${LINUX_RESERVE_GB:-45}G)"
}

_OB_STOPPED_OPENBOT=0
_OB_STOPPED_DIND=0

_openbot_img_bytes() {
  local img_path="$1"
  if stat -c '%s' "$img_path" >/dev/null 2>&1; then
    stat -c '%s' "$img_path"
  else
    wc -c < "$img_path" | tr -d '[:space:]'
  fi
}

_openbot_stop_loop_containers() {
  _OB_STOPPED_OPENBOT=0
  _OB_STOPPED_DIND=0
  cmd_exists docker || return 0
  local running=""
  running="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
  if printf '%s\n' "$running" | grep -Fxq 'openbot'; then
    _OB_STOPPED_OPENBOT=1
    docker stop openbot >/dev/null 2>&1 || true
  fi
  if printf '%s\n' "$running" | grep -Fxq 'openbot-dind'; then
    _OB_STOPPED_DIND=1
    docker stop openbot-dind >/dev/null 2>&1 || true
  fi
}

_openbot_start_loop_containers() {
  cmd_exists docker || return 0
  if [[ "${_OB_STOPPED_DIND:-0}" -eq 1 ]]; then
    docker start openbot-dind >/dev/null 2>&1 || true
  fi
  if [[ "${_OB_STOPPED_OPENBOT:-0}" -eq 1 ]]; then
    docker start openbot >/dev/null 2>&1 || true
  fi
  _OB_STOPPED_OPENBOT=0
  _OB_STOPPED_DIND=0
}

openbot_disk_apply() {
  local size_spec="${_CURRENT_OPENBOT_SIZE:-$OPENBOT_DISK_SIZE}"
  local img_path="${OPENBOT_IMG_DIR}/openbot.img"
  local mount_path="${SRV_ROOT}/openbot/workspace"
  local rebuilt_loop=0

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && mountpoint -q "$mount_path" && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local cur_size=""
    cur_size="$(du -h --apparent-size "$img_path" 2>/dev/null | awk '{print $1}')"
    log_info "Current OpenBot loop disk: ${img_path} (${cur_size:-unknown}) mounted at ${mount_path}"
    local disk_choice=""
    disk_choice="$(prompt_choice \
      "OpenBot isolated disk reconfiguration:
  [1] Grow existing loop image non-destructively (preserves ${mount_path} data)
  [2] Rebuild loop image from scratch (DESTRUCTIVE — wipes ${mount_path})
  [3] Skip / keep current disk untouched (default)" \
      "Select option [1/2/3]" \
      "Option 1 safely resizes ext4 without data loss; Option 2 requires typing REBUILD.")"
    case "$disk_choice" in
      1)
        local new_gb=""
        printf 'New total size in GB (must be larger than current %s): ' "${cur_size:-current}"
        if ! IFS= read -r new_gb; then
          printf '\n'
          return 0
        fi
        if [[ ! "$new_gb" =~ ^[1-9][0-9]*$ ]]; then
          log_err "Invalid size '${new_gb}' (expected positive integer GB)."
          return 1
        fi
        local cur_bytes="" new_bytes=""
        cur_bytes="$(_openbot_img_bytes "$img_path" 2>/dev/null || printf '0')"
        new_bytes=$((new_gb * 1073741824))
        if [[ ! "$cur_bytes" =~ ^[0-9]+$ ]] || (( new_bytes <= cur_bytes )); then
          log_err "Refusing to shrink or keep same size (${new_gb}G <= current ${cur_size:-${cur_bytes}B}). Growing ext4 requires a strictly larger size."
          return 1
        fi
        if [[ "${OPENBOT_SKIP_SPACE_CHECK:-0}" != "1" ]]; then
          local avail_kb=""
          if [[ -n "${OPENBOT_ROOT_AVAIL_GB:-}" && "${OPENBOT_ROOT_AVAIL_GB}" =~ ^[0-9]+$ ]]; then
            avail_kb=$((OPENBOT_ROOT_AVAIL_GB * 1048576))
          else
            avail_kb="$(df -Pk "$(dirname "$img_path")" | awk 'NR==2 {print $4}')"
          fi
          local delta_kb=$(( (new_bytes - cur_bytes + 1023) / 1024 ))
          if [[ -n "$avail_kb" && "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < delta_kb + 1048576 )); then
            log_err "Insufficient free space in $(dirname "$img_path") to grow by $((delta_kb / 1024)) MiB (need >= 1 GiB host headroom)."
            return 1
          fi
        fi
        _openbot_stop_loop_containers
        rebuilt_loop=1
        if ! umount "$mount_path"; then
          log_err "Could not unmount ${mount_path} (in use); aborting resize safely."
          _openbot_start_loop_containers
          return 1
        fi
        if ! truncate -s "${new_gb}G" "$img_path"; then
          mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || true
          _openbot_start_loop_containers
          return 1
        fi
        local fsck_rc=0
        e2fsck -f -p "$img_path" >/dev/null 2>&1 || fsck_rc=$?
        if [[ "$fsck_rc" -gt 1 ]]; then
          log_err "e2fsck reported uncorrected errors (exit ${fsck_rc}) on ${img_path}; aborting resize2fs."
          mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || true
          _openbot_start_loop_containers
          return 1
        fi
        if ! resize2fs "$img_path" >/dev/null; then
          mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || true
          _openbot_start_loop_containers
          return 1
        fi
        if ! (mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path"); then
          log_err "Resized ${img_path}, but failed to remount ${mount_path}."
          return 1
        fi
        _openbot_start_loop_containers
        if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" && "${OPENBOT_DISK_GB:-auto}" =~ ^[1-9][0-9]*$ ]]; then
          set_env_var "OPENBOT_DISK_GB" "$new_gb" "$ENV_FILE" || true
        fi
        log_ok "Resized OpenBot loop image to ${new_gb}G safely."
        return 0
        ;;
      2)
        local confirm=""
        printf "Type 'REBUILD' to confirm wiping %s and recreating %s: " "$mount_path" "$img_path"
        if ! IFS= read -r confirm || [[ "$confirm" != "REBUILD" ]]; then
          log_skip "OpenBot loop image rebuild cancelled."
          return 0
        fi
        _openbot_stop_loop_containers
        rebuilt_loop=1
        if ! umount "$mount_path"; then
          log_err "Could not unmount ${mount_path}; refusing to delete active loop image."
          _openbot_start_loop_containers
          return 1
        fi
        safe_remove_file "$img_path" "rebuilding OpenBot loop image" || return 1
        remove_fstab_entry "$mount_path" || true
        ;;
      *)
        log_skip "OpenBot isolated disk reconfiguration"
        return 0
        ;;
    esac
  fi

  mkdir -p "$OPENBOT_IMG_DIR" "$mount_path" || return 1

  if [[ ! -f "$img_path" ]]; then
    if ! fallocate -l "$size_spec" "$img_path" 2>/dev/null; then
      log_info "fallocate unavailable for $img_path; using dd..."
      # Convert size like 10G or 16M via numfmt if available, else pass bs=1M
      local bytes=""
      if cmd_exists numfmt; then
        bytes="$(numfmt --from=iec "$size_spec" 2>/dev/null || true)"
      fi
      if [[ -n "$bytes" ]]; then
        dd if=/dev/zero of="$img_path" bs=1M count=$((bytes / 1024 / 1024)) status=none || return 1
      else
        log_err "Could not allocate $img_path with fallocate or dd."
        return 1
      fi
    fi
  fi

  # Protect existing filesystems: only format if blkid finds no filesystem signature
  if ! blkid "$img_path" >/dev/null 2>&1; then
    log_info "Formatting $img_path as ext4 (label: openbot)..."
    mkfs.ext4 -F -L openbot "$img_path" >/dev/null || return 1
  else
    log_ok "Existing filesystem detected on $img_path — skipping mkfs.ext4."
  fi

  ensure_fstab_entry "$mount_path" "${img_path} ${mount_path} ext4 loop,defaults,nofail 0 2"

  if ! mountpoint -q "$mount_path"; then
    if ! (mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path"); then
      [[ "$rebuilt_loop" -eq 1 ]] && _openbot_start_loop_containers
      return 1
    fi
  fi

  if mountpoint -q "$mount_path"; then
    if [[ "$rebuilt_loop" -eq 1 ]]; then
      _openbot_start_loop_containers
    fi
    return 0
  fi
  return 1
}

ensure_srv_directories() {
  local dirs=(
    "${SRV_ROOT}/infra"
    "${SRV_ROOT}/infra/pihole"
    "${SRV_ROOT}/infra/prometheus"
    "${SRV_ROOT}/infra/backup"
    "${SRV_ROOT}/traefik"
    "${SRV_ROOT}/data"
    "${SRV_ROOT}/data/postgres"
    "${SRV_ROOT}/data/redis"
    "${SRV_ROOT}/windmill"
    "${SRV_ROOT}/openbot"
    "${SRV_ROOT}/openbot/workspace"
  )

  local missing=0
  local d
  for d in "${dirs[@]}"; do
    if [[ ! -d "$d" ]]; then
      missing=$((missing + 1))
    fi
  done

  if [[ "$missing" -eq 0 ]]; then
    log_ok "Modular directory layout under ${SRV_ROOT} already exists."
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would create $missing missing directory(ies) under ${SRV_ROOT}."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  log_run "Creating modular directory layout under ${SRV_ROOT} ($missing missing)"
  mkdir -p "${dirs[@]}"
  log_ok "Modular directory layout ready under ${SRV_ROOT}."
  COUNT_RUN=$((COUNT_RUN + 1))
}

run_block_disk_layout() {
  log_section "Phase 1 Block 6: Disk Isolation & Modular Directory Layout"

  # 4A. OpenBot loop image (OPENBOT_DISK_GB=auto remainder after LINUX_RESERVE_GB=45, or explicit GB)
  local disk_size=""
  if disk_size="$(_resolve_openbot_disk_size)"; then
    _CURRENT_OPENBOT_SIZE="$disk_size"
    run_check_or_prompt \
      "OpenBot isolated disk (${disk_size})" \
      openbot_disk_check \
      openbot_disk_status \
      "Create/mount ${disk_size} isolated ext4 loop image for openbot?" \
      "Skip if you prefer not to lock into a fixed-size loop image yet or plan to use an external volume." \
      openbot_disk_apply
  else
    local avail_gb=""
    avail_gb="$(_get_root_avail_gb)"
    log_warn "Insufficient free space on / (${avail_gb:-0}G available <= LINUX_RESERVE_GB=${LINUX_RESERVE_GB:-45}G) — skipping OpenBot auto loop image to avoid starving /."
    if [[ "$DRY_RUN" == "1" ]]; then
      COUNT_SKIP=$((COUNT_SKIP + 1))
    else
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
  fi

  # 4B. Root filesystem headroom note
  local root_line=""
  root_line="$(df -h / | awk 'NR==2 {printf "size=%s used=%s avail=%s (%s)", $2, $3, $4, $5}')"
  log_info "Root (/) headroom: ${root_line} (target reserve: ${LINUX_RESERVE_GB:-45}G for Debian 13, Docker, Windmill, PostgreSQL/pgvector, Redis, Pi-hole, Prometheus/exporters, and Traefik)."

  # 4C. Modular /srv directory structure & .env template
  ensure_srv_directories
  ensure_env_file "$ENV_FILE"
  cleanup_stale_temp_files "$(dirname "$ENV_FILE")" || true
}
