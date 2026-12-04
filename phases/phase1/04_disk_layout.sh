#!/usr/bin/env bash
# Block 4: Disk Isolation (100 GB) and Modular Directory Layout
# - Isolates 3 Hermes Agents via fixed-size ext4 loop images (3 x 10G = 30G)
# - Preserves remaining ~70 GB (minus any swap) naturally on `/`
# - Idempotently creates /srv/infra, /srv/data, /srv/windmill, /srv/hermes, and .env (chmod 600)

HERMES_AGENTS=("hermes-1" "hermes-2" "hermes-3")
HERMES_DISK_SIZE="${HERMES_DISK_SIZE:-10G}"
HERMES_IMG_DIR="${HERMES_IMG_DIR:-/var/lib/hermes-images}"
SRV_ROOT="${SRV_ROOT:-/srv}"

_CURRENT_HERMES_AGENT=""

hermes_agent_check() {
  local mount_path="${SRV_ROOT}/hermes/${_CURRENT_HERMES_AGENT}"
  mountpoint -q "$mount_path"
}

hermes_agent_status() {
  local img_path="${HERMES_IMG_DIR}/${_CURRENT_HERMES_AGENT}.img"
  local mount_path="${SRV_ROOT}/hermes/${_CURRENT_HERMES_AGENT}"
  log_info "Hermes isolation status for ${_CURRENT_HERMES_AGENT}:"
  if [[ -f "$img_path" ]]; then
    local size_h=""
    size_h="$(du -h "$img_path" 2>/dev/null | awk '{print $1}')"
    log_info "  Image exists: $img_path ($size_h)"
  else
    log_info "  Image missing: $img_path (will allocate ${HERMES_DISK_SIZE})"
  fi
  log_info "  Mount point:   $mount_path (not mounted)"
  local root_avail=""
  root_avail="$(df -h / | awk 'NR==2 {print $4}')"
  log_info "  Root (/) free: $root_avail"
}

hermes_agent_apply() {
  local agent="$_CURRENT_HERMES_AGENT"
  local img_path="${HERMES_IMG_DIR}/${agent}.img"
  local mount_path="${SRV_ROOT}/hermes/${agent}"

  mkdir -p "$HERMES_IMG_DIR" "$mount_path" || return 1

  if [[ ! -f "$img_path" ]]; then
    if ! fallocate -l "$HERMES_DISK_SIZE" "$img_path" 2>/dev/null; then
      log_info "fallocate unavailable for $img_path; using dd..."
      # Convert size like 10G or 16M via numfmt if available, else pass bs=1M
      local bytes=""
      if cmd_exists numfmt; then
        bytes="$(numfmt --from=iec "$HERMES_DISK_SIZE" 2>/dev/null || true)"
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
    log_info "Formatting $img_path as ext4 (label: $agent)..."
    mkfs.ext4 -F -L "$agent" "$img_path" >/dev/null || return 1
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
    "${SRV_ROOT}/infra/portainer"
    "${SRV_ROOT}/infra/pihole"
    "${SRV_ROOT}/data"
    "${SRV_ROOT}/data/postgres"
    "${SRV_ROOT}/data/redis"
    "${SRV_ROOT}/data/jev"
    "${SRV_ROOT}/windmill"
    "${SRV_ROOT}/hermes"
    "${SRV_ROOT}/hermes/hermes-1"
    "${SRV_ROOT}/hermes/hermes-2"
    "${SRV_ROOT}/hermes/hermes-3"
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
  log_section "Block 4: Disk Isolation & Modular Directory Layout"

  # 4A. Hermes Agent loop images (3 x 10G)
  local agent
  for agent in "${HERMES_AGENTS[@]}"; do
    _CURRENT_HERMES_AGENT="$agent"
    run_check_or_prompt \
      "Hermes isolated disk (${agent}, ${HERMES_DISK_SIZE})" \
      hermes_agent_check \
      hermes_agent_status \
      "Create/mount ${HERMES_DISK_SIZE} isolated ext4 loop image for ${agent}?" \
      "Skip if you prefer not to lock into fixed-size loop images yet or plan to use external volumes." \
      hermes_agent_apply
  done

  # 4B. Root filesystem headroom note
  local root_line=""
  root_line="$(df -h / | awk 'NR==2 {printf "size=%s used=%s avail=%s (%s)", $2, $3, $4, $5}')"
  log_info "Root (/) headroom: ${root_line} — reserved naturally for Debian 13, Docker, Windmill, PostgreSQL/pgvector, Redis, Pi-hole, Portainer, JEV, and Traefik."

  # 4C. Modular /srv directory structure & .env template
  ensure_srv_directories
  ensure_env_file "$ENV_FILE"
}
