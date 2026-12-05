#!/usr/bin/env bash
# Phase 4 Block 1: Windmill Workflow Automation (/srv/windmill)
# - Deploys windmill_server, 1 windmill_worker (NUM_WORKERS=1), and optional windmill_lsp
# - Routes administrative UI via Traefik protected by tailscale-only@file & sec-headers@file
# - Optional isolated webhook route (/api/w/*/jobs/run/*) when WINDMILL_PUBLIC_WEBHOOKS=true

windmill_dir() {
  printf '%s/windmill\n' "${SRV_ROOT:-/srv}"
}

windmill_check() {
  local dir
  dir="$(windmill_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'windmill_server' || return 1
  fi
  return 0
}

windmill_status() {
  local dir
  dir="$(windmill_dir)"
  log_info "Windmill stack is not yet deployed in ${dir}."
}

windmill_apply() {
  local dir
  dir="$(windmill_dir)"
  mkdir -p "${dir}/worker_logs" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"

  export WINDMILL_IMAGE="${WINDMILL_IMAGE:-ghcr.io/windmill-labs/windmill:main}"
  export WINDMILL_DOMAIN="${WINDMILL_DOMAIN:-windmill.${BASE_DOMAIN:-example.com}}"
  export WINDMILL_WORKERS="${WINDMILL_WORKERS:-1}"
  export WINDMILL_DB_NAME="${WINDMILL_DB_NAME:-windmill}"
  export WINDMILL_DB_USER="${WINDMILL_DB_USER:-windmill}"
  export WINDMILL_DB_PASSWORD="${WINDMILL_DB_PASSWORD:-$(generate_secret_hex24)}"

  export WINDMILL_SERVER_MEM_LIMIT="${WINDMILL_SERVER_MEM_LIMIT:-512m}"
  export WINDMILL_SERVER_SWAP_ADD="${WINDMILL_SERVER_SWAP_ADD:-512m}"
  export WINDMILL_SERVER_MEMSWAP_LIMIT
  WINDMILL_SERVER_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_SERVER_MEM_LIMIT" "$WINDMILL_SERVER_SWAP_ADD")" || return 1

  export WINDMILL_WORKER_MEM_LIMIT="${WINDMILL_WORKER_MEM_LIMIT:-1024m}"
  export WINDMILL_WORKER_SWAP_ADD="${WINDMILL_WORKER_SWAP_ADD:-1024m}"
  export WINDMILL_WORKER_MEMSWAP_LIMIT
  WINDMILL_WORKER_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_WORKER_MEM_LIMIT" "$WINDMILL_WORKER_SWAP_ADD")" || return 1

  export WINDMILL_LSP_MEM_LIMIT="${WINDMILL_LSP_MEM_LIMIT:-384m}"
  export WINDMILL_LSP_SWAP_ADD="${WINDMILL_LSP_SWAP_ADD:-256m}"
  export WINDMILL_LSP_MEMSWAP_LIMIT
  WINDMILL_LSP_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_LSP_MEM_LIMIT" "$WINDMILL_LSP_SWAP_ADD")" || return 1

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE TRAEFIK_NET_NAME INTERNAL_NET_NAME \
    WINDMILL_IMAGE WINDMILL_DOMAIN WINDMILL_WORKERS \
    WINDMILL_DB_NAME WINDMILL_DB_USER WINDMILL_DB_PASSWORD \
    WINDMILL_SERVER_MEM_LIMIT WINDMILL_SERVER_MEMSWAP_LIMIT \
    WINDMILL_WORKER_MEM_LIMIT WINDMILL_WORKER_MEMSWAP_LIMIT \
    WINDMILL_LSP_MEM_LIMIT WINDMILL_LSP_MEMSWAP_LIMIT || return 1

  local compose_file="${dir}/docker-compose.yml"
  cat > "$compose_file" <<'EOF'
services:
  windmill_server:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_server
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable
      WM_BASE_URL: https://${WINDMILL_DOMAIN}
      MODE: server
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${WINDMILL_SERVER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_SERVER_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.windmill-admin.rule=Host(`${WINDMILL_DOMAIN}`)"
      - "traefik.http.routers.windmill-admin.entrypoints=websecure"
      - "traefik.http.routers.windmill-admin.tls.certresolver=letsencrypt"
      - "traefik.http.routers.windmill-admin.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.windmill.loadbalancer.server.port=8000"
EOF

  if [[ "${WINDMILL_PUBLIC_WEBHOOKS:-false}" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
      - "traefik.http.routers.windmill-webhooks.rule=Host(`${WINDMILL_DOMAIN}`) && PathRegexp(`^/api/w/[^/]+/jobs/run/`)"
      - "traefik.http.routers.windmill-webhooks.entrypoints=websecure"
      - "traefik.http.routers.windmill-webhooks.tls.certresolver=letsencrypt"
      - "traefik.http.routers.windmill-webhooks.priority=100"
      - "traefik.http.routers.windmill-webhooks.middlewares=sec-headers@file"
      - "traefik.http.routers.windmill-webhooks.service=windmill"
EOF
  fi

  cat >> "$compose_file" <<'EOF'

  windmill_worker:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_worker
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable
      MODE: worker
      WORKER_GROUP: default
      NUM_WORKERS: ${WINDMILL_WORKERS}
    volumes:
      - ./worker_logs:/tmp/windmill/logs
    networks:
      - internal-net
    mem_limit: ${WINDMILL_WORKER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_WORKER_MEMSWAP_LIMIT}
EOF

  if [[ "${WINDMILL_ENABLE_LSP:-true}" != "false" ]]; then
    cat >> "$compose_file" <<'EOF'

  windmill_lsp:
    image: ghcr.io/windmill-labs/windmill-lsp:latest
    container_name: windmill_lsp
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
    networks:
      - internal-net
    mem_limit: ${WINDMILL_LSP_MEM_LIMIT}
    memswap_limit: ${WINDMILL_LSP_MEMSWAP_LIMIT}
EOF
  fi

  cat >> "$compose_file" <<'EOF'

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "$compose_file"

  compose_up_stack "$dir" "Windmill" || return 1
  return 0
}

run_block_windmill() {
  log_section "Phase 4 Block 1: Windmill"

  run_check_or_prompt_env \
    "ENABLE_WINDMILL" \
    "Windmill stack ($(windmill_dir))" \
    windmill_check \
    windmill_status \
    "Deploy Windmill (server + 1 worker + LSP) with Traefik tailscale-only ingress?" \
    "Skip if Windmill is not needed." \
    windmill_apply
}
