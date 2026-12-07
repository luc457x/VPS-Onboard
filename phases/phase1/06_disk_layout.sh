#!/usr/bin/env bash
# Phase 1 Block 6: Disk Isolation (100 GB) and Modular Directory Layout
# - Reserves LINUX_RESERVE_GB (default 45G) on / for Debian 13, Docker, Postgres/pgvector, JEV, and Prometheus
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

openbot_disk_apply() {
  local size_spec="${_CURRENT_OPENBOT_SIZE:-$OPENBOT_DISK_SIZE}"
  local img_path="${OPENBOT_IMG_DIR}/openbot.img"
  local mount_path="${SRV_ROOT}/openbot/workspace"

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
        local was_running=0
        if cmd_exists docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot'; then
          was_running=1
          docker stop openbot >/dev/null 2>&1 || true
        fi
        if ! umount "$mount_path"; then
          log_err "Could not unmount ${mount_path} (in use); aborting resize safely."
          [[ "$was_running" -eq 1 ]] && docker start openbot >/dev/null 2>&1 || true
          return 1
        fi
        truncate -s "${new_gb}G" "$img_path" || { mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || true; return 1; }
        e2fsck -f -y "$img_path" >/dev/null 2>&1 || true
        resize2fs "$img_path" >/dev/null || { mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || true; return 1; }
        mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || return 1
        [[ "$was_running" -eq 1 ]] && docker start openbot >/dev/null 2>&1 || true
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
        if cmd_exists docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot'; then
          docker stop openbot >/dev/null 2>&1 || true
        fi
        if ! umount "$mount_path"; then
          log_err "Could not unmount ${mount_path}; refusing to delete active loop image."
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
    mount -a 2>/dev/null || mount -o loop "$img_path" "$mount_path" || return 1
  fi

  mountpoint -q "$mount_path"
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
    "${SRV_ROOT}/data/jev"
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
  log_info "Root (/) headroom: ${root_line} (target reserve: ${LINUX_RESERVE_GB:-45}G for Debian 13, Docker, Windmill, PostgreSQL/pgvector, Redis, Pi-hole, Prometheus/exporters, JEV, and Traefik)."

  # 4C. Modular /srv directory structure & .env template
  ensure_srv_directories
  ensure_env_file "$ENV_FILE"
  cleanup_stale_temp_files "$(dirname "$ENV_FILE")" || true
}
