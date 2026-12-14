#!/usr/bin/env bash
# Phase 3 Block 2: Redis 7 (/srv/data/redis)
# - Network isolation: internal-net ONLY, zero published host ports
# - Memory guards: mem_limit 382m, memswap_limit 510m, --maxmemory 256mb allkeys-lru
# - Persistent AOF storage mapped to ./data

redis_dir() {
  printf '%s/data/redis\n' "${SRV_ROOT:-/srv}"
}

redis_check() {
  local dir
  dir="$(redis_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'redis' || return 1
  fi
  return 0
}

redis_status() {
  local dir
  dir="$(redis_dir)"
  log_info "Redis 7 stack is not yet deployed in ${dir}."
}

redis_apply() {
  local dir
  dir="$(redis_dir)"
  mkdir -p "${dir}/data" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export REDIS_IMAGE="${REDIS_IMAGE:-redis:7.4.12-alpine}"
  export REDIS_MEM_LIMIT="${REDIS_MEM_LIMIT:-382m}"
  export REDIS_SWAP_ADD="${REDIS_SWAP_ADD:-128m}"
  export REDIS_MEMSWAP_LIMIT
  REDIS_MEMSWAP_LIMIT="$(calc_memswap_limit "$REDIS_MEM_LIMIT" "$REDIS_SWAP_ADD")" || return 1

  export REDIS_MAXMEMORY="${REDIS_MAXMEMORY:-256mb}"
  export REDIS_MAXMEMORY_POLICY="${REDIS_MAXMEMORY_POLICY:-allkeys-lru}"
  resolve_existing_or_generate_secret "REDIS_PASSWORD" "${dir}/.env"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'Redis maxmemory [%s]: ' "$REDIS_MAXMEMORY"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export REDIS_MAXMEMORY="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "REDIS_MAXMEMORY" "$REDIS_MAXMEMORY" "$ENV_FILE" || true
    fi
    printf 'Redis maxmemory policy [%s]: ' "$REDIS_MAXMEMORY_POLICY"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export REDIS_MAXMEMORY_POLICY="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "REDIS_MAXMEMORY_POLICY" "$REDIS_MAXMEMORY_POLICY" "$ENV_FILE" || true
    fi
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/docker-compose.yml" "redis" || true
    archive_config_file "${dir}/.env" "redis" || true
  fi

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME \
    REDIS_IMAGE REDIS_MEM_LIMIT REDIS_MEMSWAP_LIMIT \
    REDIS_MAXMEMORY REDIS_MAXMEMORY_POLICY REDIS_PASSWORD || return 1
  set_compose_env_var "REDIS_PASSWORD" "$REDIS_PASSWORD" "${dir}/.env" || return 1

  cat > "${dir}/docker-compose.yml" <<'EOF'
services:
  redis:
    image: ${REDIS_IMAGE}
    container_name: redis
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
    command: >
      redis-server
      --requirepass ${REDIS_PASSWORD}
      --maxmemory ${REDIS_MAXMEMORY}
      --maxmemory-policy ${REDIS_MAXMEMORY_POLICY}
      --appendonly yes
    volumes:
      - ./data:/data
    networks:
      - internal-net
    mem_limit: ${REDIS_MEM_LIMIT}
    memswap_limit: ${REDIS_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD", "redis-cli", "-a", "${REDIS_PASSWORD}", "ping"]
      interval: 15s
      timeout: 5s
      retries: 5

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "Redis 7" || return 1
  wait_for_container_health "redis" 45 || true
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "redis" || true
    cleanup_stale_temp_files "$dir" || true
  fi
  return 0
}

run_block_redis() {
  log_section "Phase 3 Block 2: Redis 7"

  run_check_or_prompt_env \
    "ENABLE_REDIS" \
    "Redis 7 ($(redis_dir))" \
    redis_check \
    redis_status \
    "Deploy Redis 7 with maxmemory guard on internal-net?" \
    "Skip if Redis is managed externally." \
    redis_apply
}
