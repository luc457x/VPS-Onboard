#!/usr/bin/env bash
# Phase 4 Block 3: OpenBot (/srv/openbot)
# - Single container capped at 4 GB max RAM + 2 GB max swap (memswap_limit: 6144m), uncapped CPU by default
# - Mounts isolated /srv/openbot/workspace into /workspace
# - Connects to postgres, redis logical DB /1, and jev_embeddings over internal-net

openbot_dir() {
  printf '%s/openbot\n' "${SRV_ROOT:-/srv}"
}

openbot_check() {
  local dir
  dir="$(openbot_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot' || return 1
  fi
  return 0
}

openbot_status() {
  local dir
  dir="$(openbot_dir)"
  log_info "OpenBot stack is not yet deployed in ${dir}."
}

openbot_apply() {
  local dir srv_root
  dir="$(openbot_dir)"
  srv_root="${SRV_ROOT:-/srv}"
  mkdir -p "${dir}/workspace" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"

  export OPENBOT_IMAGE="${OPENBOT_IMAGE:-openbot:latest}"
  export OPENBOT_GIT_NAME="${OPENBOT_GIT_NAME:-openbot}"
  export OPENBOT_GIT_EMAIL="${OPENBOT_GIT_EMAIL:-openbot@users.noreply.github.com}"

  export APP_DB_NAME="${APP_DB_NAME:-openbot_memory}"
  export APP_DB_USER="${APP_DB_USER:-openbot_app}"
  export APP_DB_PASSWORD="${APP_DB_PASSWORD:-$(generate_secret_hex24)}"
  export REDIS_PASSWORD="${REDIS_PASSWORD:-$(generate_secret_hex24)}"

  require_env_vars JEV_PORT JEV_MODEL_ID JEV_EMBEDDING_DIM || return 1

  export OPENBOT_MEM_LIMIT="${OPENBOT_MEM_LIMIT:-4g}"
  export OPENBOT_SWAP_ADD="${OPENBOT_SWAP_ADD:-2g}"
  export OPENBOT_MEMSWAP_LIMIT
  OPENBOT_MEMSWAP_LIMIT="$(calc_memswap_limit "$OPENBOT_MEM_LIMIT" "$OPENBOT_SWAP_ADD")" || return 1
  export OPENBOT_CPUS="${OPENBOT_CPUS:-}"
  export OPENBOT_EXPOSE_TRAEFIK="${OPENBOT_EXPOSE_TRAEFIK:-false}"
  export OPENBOT_DOMAIN="${OPENBOT_DOMAIN:-openbot.${BASE_DOMAIN:-example.com}}"

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME TRAEFIK_NET_NAME \
    OPENBOT_IMAGE OPENBOT_GIT_NAME OPENBOT_GIT_EMAIL \
    APP_DB_NAME APP_DB_USER APP_DB_PASSWORD REDIS_PASSWORD \
    JEV_PORT JEV_MODEL_ID JEV_EMBEDDING_DIM \
    OPENBOT_MEM_LIMIT OPENBOT_MEMSWAP_LIMIT OPENBOT_CPUS OPENBOT_DOMAIN || return 1

  local compose_file="${dir}/docker-compose.yml"
  cat > "$compose_file" <<EOF
services:
  openbot:
    image: \${OPENBOT_IMAGE}
    container_name: openbot
    restart: unless-stopped
    environment:
      TZ: \${VPS_TIMEZONE}
      DATABASE_URL: postgres://\${APP_DB_USER}:\${APP_DB_PASSWORD}@postgres:5432/\${APP_DB_NAME}?sslmode=disable
      REDIS_URL: redis://:\${REDIS_PASSWORD}@redis:6379/1
      EMBEDDINGS_URL: http://jev_embeddings:\${JEV_PORT}/v1/embeddings
      EMBEDDINGS_MODEL: \${JEV_MODEL_ID}
      EMBEDDINGS_DIM: \${JEV_EMBEDDING_DIM}
      GIT_AUTHOR_NAME: \${OPENBOT_GIT_NAME}
      GIT_AUTHOR_EMAIL: \${OPENBOT_GIT_EMAIL}
    volumes:
      - ${srv_root}/openbot/workspace:/workspace
    networks:
      - internal-net
EOF

  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    printf '      - traefik-net\n' >> "$compose_file"
  fi
  if [[ -n "$OPENBOT_CPUS" ]]; then
    printf '    cpus: %s\n' "$OPENBOT_CPUS" >> "$compose_file"
  fi

  cat >> "$compose_file" <<'EOF'
    mem_limit: ${OPENBOT_MEM_LIMIT}
    memswap_limit: ${OPENBOT_MEMSWAP_LIMIT}
EOF

  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.openbot.rule=Host(`${OPENBOT_DOMAIN}`)"
      - "traefik.http.routers.openbot.entrypoints=websecure"
      - "traefik.http.routers.openbot.tls.certresolver=letsencrypt"
      - "traefik.http.routers.openbot.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.openbot.loadbalancer.server.port=8000"
EOF
  fi

  cat >> "$compose_file" <<'EOF'

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
EOF
  fi
  chmod 644 "$compose_file"

  compose_up_stack "$dir" "OpenBot" || return 1
  return 0
}

run_block_openbot() {
  log_section "Phase 4 Block 3: OpenBot"

  run_check_or_prompt_env \
    "ENABLE_OPENBOT" \
    "OpenBot ($(openbot_dir))" \
    openbot_check \
    openbot_status \
    "Deploy OpenBot container (4 GB max RAM + 2 GB max swap)?" \
    "Skip if OpenBot is managed separately." \
    openbot_apply
}
