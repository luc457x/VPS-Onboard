#!/usr/bin/env bash
# Phase 4 Block 1: Windmill Workflow Automation (/srv/windmill)
# - Deploys windmill_server, 2 windmill_workers (NUM_WORKERS=2), and optional windmill_lsp (disabled by default)
# - Routes administrative UI via Traefik protected by tailscale-only@file & sec-headers@file
# - Optional isolated webhook route (/api/w/*/jobs/run/*) when WINDMILL_PUBLIC_WEBHOOKS=true

windmill_dir() {
  printf '%s/windmill\n' "${SRV_ROOT:-/srv}"
}

_windmill_expected_domain() {
  resolve_service_domain "${WINDMILL_DOMAIN:-}" "windmill"
}

_windmill_expected_cert_resolver() {
  local dom="$1"
  resolve_traefik_cert_resolver "$dom"
}

_windmill_container_is_healthy_or_running() {
  local name="$1"
  local state="" health=""
  state="$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)"
  [[ "$state" == "running" ]] || return 1
  health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$name" 2>/dev/null || true)"
  [[ "$health" != "unhealthy" ]] || return 1
  return 0
}

_windmill_reconcile_postgres_db() {
  if ! (cmd_exists docker && docker info >/dev/null 2>&1); then
    return 0
  fi
  local pg_state=""
  pg_state="$(docker inspect --format '{{.State.Status}}' postgres 2>/dev/null || true)"
  if [[ "$pg_state" != "running" ]]; then
    return 0
  fi

  local pg_super="${POSTGRES_SUPERUSER:-}"
  if [[ -z "$pg_super" && -f "${SRV_ROOT:-/srv}/data/postgres/.env" ]]; then
    pg_super="$(load_env_var "POSTGRES_SUPERUSER" "${SRV_ROOT:-/srv}/data/postgres/.env" 2>/dev/null || true)"
  fi
  pg_super="${pg_super:-postgres}"

  local wm_pw_sql="${WINDMILL_DB_PASSWORD//\'/\'\'}"
  log_info "Reconciling Windmill PostgreSQL roles (windmill_user, windmill_admin BYPASSRLS), grants & extensions..."
  if ! docker exec -i postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres >/dev/null 2>&1 <<EOSQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${WINDMILL_DB_USER}') THEN
    CREATE ROLE ${WINDMILL_DB_USER} LOGIN PASSWORD '${wm_pw_sql}';
  ELSE
    ALTER ROLE ${WINDMILL_DB_USER} LOGIN PASSWORD '${wm_pw_sql}';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'windmill_user') THEN
    CREATE ROLE windmill_user;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'windmill_admin') THEN
    CREATE ROLE windmill_admin WITH BYPASSRLS;
  ELSE
    ALTER ROLE windmill_admin WITH BYPASSRLS;
  END IF;
END
\$\$;
GRANT windmill_user TO windmill_admin;
GRANT windmill_user TO ${WINDMILL_DB_USER};
GRANT windmill_admin TO ${WINDMILL_DB_USER};
EOSQL
  then
    log_warn "Could not reconcile Windmill roles on running postgres container."
    return 1
  fi

  if ! docker exec postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${WINDMILL_DB_NAME}'" --username "$pg_super" --dbname postgres 2>/dev/null | grep -q 1; then
    docker exec postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres -c "CREATE DATABASE ${WINDMILL_DB_NAME} OWNER ${WINDMILL_DB_USER};" >/dev/null 2>&1 || return 1
  else
    docker exec postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres -c "ALTER DATABASE ${WINDMILL_DB_NAME} OWNER TO ${WINDMILL_DB_USER};" >/dev/null 2>&1 || true
  fi

  if ! docker exec -i postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname "${WINDMILL_DB_NAME}" >/dev/null 2>&1 <<EOSQL
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS pg_trgm;

GRANT ALL PRIVILEGES ON DATABASE ${WINDMILL_DB_NAME} TO ${WINDMILL_DB_USER};
ALTER SCHEMA public OWNER TO ${WINDMILL_DB_USER};
GRANT ALL ON SCHEMA public TO windmill_admin;
GRANT USAGE ON SCHEMA public TO windmill_user;
GRANT ALL ON ALL TABLES IN SCHEMA public TO windmill_admin;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO windmill_admin;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public TO windmill_admin;
GRANT ALL ON ALL TABLES IN SCHEMA public TO windmill_user;
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO windmill_user;
GRANT ALL ON ALL FUNCTIONS IN SCHEMA public TO windmill_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO windmill_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO windmill_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO windmill_admin;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO windmill_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO windmill_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO windmill_user;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON TABLES TO windmill_admin;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON SEQUENCES TO windmill_admin;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON FUNCTIONS TO windmill_admin;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON TABLES TO windmill_user;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON SEQUENCES TO windmill_user;
ALTER DEFAULT PRIVILEGES FOR ROLE ${WINDMILL_DB_USER} IN SCHEMA public GRANT ALL ON FUNCTIONS TO windmill_user;
EOSQL
  then
    log_warn "Could not reconcile Windmill database grants/extensions on running postgres container."
    return 1
  fi

  log_ok "Windmill PostgreSQL roles, grants & extensions reconciled."
  return 0
}

windmill_check() {
  local dir
  dir="$(windmill_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  grep -Fq 'BASE_URL:' "${dir}/docker-compose.yml" || return 1
  grep -Fq '/api/version' "${dir}/docker-compose.yml" || return 1

  local exp_dom="" exp_res="" cur_dom="" cur_res=""
  exp_dom="$(_windmill_expected_domain)"
  exp_res="$(_windmill_expected_cert_resolver "$exp_dom")"
  cur_dom="$(load_env_var "WINDMILL_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
  cur_res="$(load_env_var "TRAEFIK_CERT_RESOLVER" "${dir}/.env" 2>/dev/null || printf 'letsencrypt')"

  [[ "$cur_dom" == "$exp_dom" ]] || return 1
  [[ "$cur_res" == "$exp_res" ]] || return 1

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    _windmill_container_is_healthy_or_running "windmill_server" || return 1
    _windmill_container_is_healthy_or_running "windmill_worker" || return 1
  fi
  return 0
}

windmill_status() {
  local dir
  dir="$(windmill_dir)"
  if [[ -f "${dir}/docker-compose.yml" && -f "${dir}/.env" ]]; then
    local cur_dom="" exp_dom=""
    cur_dom="$(load_env_var "WINDMILL_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
    exp_dom="$(_windmill_expected_domain)"
    if [[ "$cur_dom" != "$exp_dom" ]]; then
      log_info "Windmill domain/TLS settings in ${dir}/.env need update ('${cur_dom:-unset}' -> '${exp_dom}')."
      return 0
    fi
  fi
  log_info "Windmill stack is not yet deployed in ${dir}."
}

windmill_apply() {
  local dir
  dir="$(windmill_dir)"
  mkdir -p "${dir}/worker_logs" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"

  export WINDMILL_IMAGE="${WINDMILL_IMAGE:-ghcr.io/windmill-labs/windmill:1.907.0}"
  export WINDMILL_LSP_IMAGE="${WINDMILL_LSP_IMAGE:-ghcr.io/windmill-labs/windmill-lsp@sha256:4e76621383915a938b8d45a9fab4bf4b8769068a73c079fccbbbc23be8da092e}"
  export WINDMILL_DOMAIN
  WINDMILL_DOMAIN="$(_windmill_expected_domain)"
  export TRAEFIK_CERT_RESOLVER
  TRAEFIK_CERT_RESOLVER="$(_windmill_expected_cert_resolver "$WINDMILL_DOMAIN")"
  export WINDMILL_WORKERS="${WINDMILL_WORKERS:-2}"
  export WINDMILL_DB_NAME="${WINDMILL_DB_NAME:-windmill}"
  export WINDMILL_DB_USER="${WINDMILL_DB_USER:-windmill}"
  resolve_existing_or_generate_secret "WINDMILL_DB_PASSWORD" "${SRV_ROOT:-/srv}/data/postgres/.env" "${dir}/.env"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'Windmill worker count [%s]: ' "$WINDMILL_WORKERS"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      if [[ "$in_val" =~ ^[1-9][0-9]*$ ]]; then
        export WINDMILL_WORKERS="$in_val"
        [[ -f "${ENV_FILE:-}" ]] && set_env_var "WINDMILL_WORKERS" "$WINDMILL_WORKERS" "$ENV_FILE" || true
      fi
    fi
    if prompt_yes_no "Enable Windmill LSP container (currently: ${WINDMILL_ENABLE_LSP:-false})?" "Disabling removes the windmill_lsp container cleanly."; then
      export WINDMILL_ENABLE_LSP="true"
    else
      export WINDMILL_ENABLE_LSP="false"
    fi
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "WINDMILL_ENABLE_LSP" "$WINDMILL_ENABLE_LSP" "$ENV_FILE" || true

    if prompt_yes_no "Expose public Windmill webhooks (/api/w/*/jobs/run/*) (currently: ${WINDMILL_PUBLIC_WEBHOOKS:-false})?" "Skip (default) to keep Windmill strictly Tailscale-only."; then
      export WINDMILL_PUBLIC_WEBHOOKS="true"
    else
      export WINDMILL_PUBLIC_WEBHOOKS="false"
    fi
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "WINDMILL_PUBLIC_WEBHOOKS" "$WINDMILL_PUBLIC_WEBHOOKS" "$ENV_FILE" || true
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/docker-compose.yml" "windmill" || true
    archive_config_file "${dir}/.env" "windmill" || true
  fi

  export WINDMILL_SERVER_MEM_LIMIT="${WINDMILL_SERVER_MEM_LIMIT:-512m}"
  export WINDMILL_SERVER_SWAP_ADD="${WINDMILL_SERVER_SWAP_ADD:-512m}"
  export WINDMILL_SERVER_MEMSWAP_LIMIT
  WINDMILL_SERVER_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_SERVER_MEM_LIMIT" "$WINDMILL_SERVER_SWAP_ADD")" || return 1

  export WINDMILL_WORKER_MEM_LIMIT="${WINDMILL_WORKER_MEM_LIMIT:-2048m}"
  export WINDMILL_WORKER_SWAP_ADD="${WINDMILL_WORKER_SWAP_ADD:-1024m}"
  export WINDMILL_WORKER_MEMSWAP_LIMIT
  WINDMILL_WORKER_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_WORKER_MEM_LIMIT" "$WINDMILL_WORKER_SWAP_ADD")" || return 1

  export WINDMILL_LSP_MEM_LIMIT="${WINDMILL_LSP_MEM_LIMIT:-384m}"
  export WINDMILL_LSP_SWAP_ADD="${WINDMILL_LSP_SWAP_ADD:-256m}"
  export WINDMILL_LSP_MEMSWAP_LIMIT
  WINDMILL_LSP_MEMSWAP_LIMIT="$(calc_memswap_limit "$WINDMILL_LSP_MEM_LIMIT" "$WINDMILL_LSP_SWAP_ADD")" || return 1

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE TRAEFIK_NET_NAME INTERNAL_NET_NAME \
    WINDMILL_IMAGE WINDMILL_LSP_IMAGE WINDMILL_DOMAIN TRAEFIK_CERT_RESOLVER WINDMILL_WORKERS \
    WINDMILL_DB_NAME WINDMILL_DB_USER WINDMILL_DB_PASSWORD \
    WINDMILL_SERVER_MEM_LIMIT WINDMILL_SERVER_MEMSWAP_LIMIT \
    WINDMILL_WORKER_MEM_LIMIT WINDMILL_WORKER_MEMSWAP_LIMIT \
    WINDMILL_LSP_MEM_LIMIT WINDMILL_LSP_MEMSWAP_LIMIT || return 1

  set_compose_env_var "WINDMILL_DOMAIN" "$WINDMILL_DOMAIN" "${dir}/.env" || return 1
  set_compose_env_var "TRAEFIK_CERT_RESOLVER" "$TRAEFIK_CERT_RESOLVER" "${dir}/.env" || return 1
  set_compose_env_var "WINDMILL_DB_PASSWORD" "$WINDMILL_DB_PASSWORD" "${dir}/.env" || return 1

  _windmill_reconcile_postgres_db || true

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
      BASE_URL: https://${WINDMILL_DOMAIN}
      WM_BASE_URL: https://${WINDMILL_DOMAIN}
      MODE: server
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${WINDMILL_SERVER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_SERVER_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:8000/api/version >/dev/null || wget -qO- http://127.0.0.1:8000/api/version >/dev/null"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 30s
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.windmill-admin.rule=Host(`${WINDMILL_DOMAIN}`)"
      - "traefik.http.routers.windmill-admin.entrypoints=websecure"
      - "traefik.http.routers.windmill-admin.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.windmill-admin.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.windmill.loadbalancer.server.port=8000"
EOF

  if [[ "${WINDMILL_PUBLIC_WEBHOOKS:-false}" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
      - "traefik.http.routers.windmill-webhooks.rule=Host(`${WINDMILL_DOMAIN}`) && PathRegexp(`^/api/w/[^/]+/jobs/run/`)"
      - "traefik.http.routers.windmill-webhooks.entrypoints=websecure"
      - "traefik.http.routers.windmill-webhooks.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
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
    depends_on:
      windmill_server:
        condition: service_healthy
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

  if [[ "${WINDMILL_ENABLE_LSP:-false}" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'

  windmill_lsp:
    image: ${WINDMILL_LSP_IMAGE}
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
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "windmill" || true
    cleanup_stale_temp_files "$dir" || true
  fi
  wait_for_container_health "windmill_server" 90 || true
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    if ! _windmill_container_is_healthy_or_running "windmill_worker"; then
      log_warn "windmill_worker is not running cleanly — inspect logs with: docker logs windmill_worker --tail 50"
    fi
  fi
  log_info "Windmill UI (Tailscale-only): https://${WINDMILL_DOMAIN}"
  return 0
}

run_block_windmill() {
  log_section "Phase 4 Block 1: Windmill"

  run_check_or_prompt_env \
    "ENABLE_WINDMILL" \
    "Windmill stack ($(windmill_dir))" \
    windmill_check \
    windmill_status \
    "Deploy Windmill (server + 2 workers) with Traefik tailscale-only ingress?" \
    "Skip if Windmill is not needed." \
    windmill_apply
}
