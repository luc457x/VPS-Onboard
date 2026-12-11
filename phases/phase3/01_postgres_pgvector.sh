#!/usr/bin/env bash
# Phase 3 Block 1: PostgreSQL 16 + pgvector (/srv/data/postgres)
# - 100% .env-driven configuration; internal-net ONLY, zero published host ports, no Traefik labels, no CPU cap
# - Tuned postgresql.conf for 8 GB shared VPS architecture
# - Idempotent initdb/01-init-databases.sh (roles, Windmill & App DBs, pg_monitor, vector extension)

postgres_dir() {
  printf '%s/data/postgres\n' "${SRV_ROOT:-/srv}"
}

postgres_check() {
  local dir
  dir="$(postgres_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/conf/postgresql.conf" ]] || return 1
  [[ -f "${dir}/initdb/01-init-databases.sh" ]] || return 1
  grep -Fq 'windmill_admin' "${dir}/initdb/01-init-databases.sh" || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'postgres' || return 1
  fi
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "postgres" || true
    cleanup_stale_temp_files "$dir" || true
  fi

  return 0
}

postgres_status() {
  local dir
  dir="$(postgres_dir)"
  log_info "PostgreSQL + pgvector stack is not yet deployed in ${dir}."
}

postgres_apply() {
  local dir
  dir="$(postgres_dir)"
  mkdir -p "${dir}/pgdata" "${dir}/conf" "${dir}/initdb" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"

  require_env_vars \
    POSTGRES_IMAGE POSTGRES_MEM_LIMIT POSTGRES_SWAP_ADD POSTGRES_SUPERUSER \
    POSTGRES_SHARED_BUFFERS POSTGRES_EFFECTIVE_CACHE_SIZE POSTGRES_WORK_MEM \
    POSTGRES_MAINTENANCE_WORK_MEM POSTGRES_MAX_CONNECTIONS \
    WINDMILL_DB_NAME WINDMILL_DB_USER APP_DB_NAME APP_DB_USER \
    POSTGRES_EXPORTER_USER || return 1

  if [[ "$POSTGRES_EXPORTER_USER" == "pg_exporter" ]]; then
    log_warn "POSTGRES_EXPORTER_USER='pg_exporter' uses PostgreSQL's reserved 'pg_' role prefix; migrating to 'postgres_exporter'."
    export POSTGRES_EXPORTER_USER="postgres_exporter"
    if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]]; then
      set_env_var "POSTGRES_EXPORTER_USER" "$POSTGRES_EXPORTER_USER" "$ENV_FILE" || true
    fi
  elif [[ "$POSTGRES_EXPORTER_USER" == pg_* ]]; then
    log_err "Invalid POSTGRES_EXPORTER_USER='${POSTGRES_EXPORTER_USER}': PostgreSQL forbids role names starting with 'pg_'."
    return 1
  fi

  export POSTGRES_MEMSWAP_LIMIT
  POSTGRES_MEMSWAP_LIMIT="$(calc_memswap_limit "$POSTGRES_MEM_LIMIT" "$POSTGRES_SWAP_ADD")" || return 1

  resolve_existing_or_generate_secret "POSTGRES_SUPERUSER_PASSWORD" "${dir}/.env"
  resolve_existing_or_generate_secret "WINDMILL_DB_PASSWORD" "${dir}/.env"
  resolve_existing_or_generate_secret "APP_DB_PASSWORD" "${dir}/.env"
  resolve_existing_or_generate_secret "POSTGRES_EXPORTER_PASSWORD" "${dir}/.env"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/conf/postgresql.conf" "postgres" || true
    archive_config_file "${dir}/docker-compose.yml" "postgres" || true
    archive_config_file "${dir}/.env" "postgres" || true
  fi

  cat > "${dir}/conf/postgresql.conf" <<EOF
# Managed by VPS-Onboard — PostgreSQL 16 tuned for 8 GB shared VPS
listen_addresses = '*'
max_connections = ${POSTGRES_MAX_CONNECTIONS}
shared_buffers = ${POSTGRES_SHARED_BUFFERS}
effective_cache_size = ${POSTGRES_EFFECTIVE_CACHE_SIZE}
work_mem = ${POSTGRES_WORK_MEM}
maintenance_work_mem = ${POSTGRES_MAINTENANCE_WORK_MEM}
EOF
  chmod 644 "${dir}/conf/postgresql.conf"

  cat > "${dir}/initdb/01-init-databases.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

_wm_pw_sql="${WINDMILL_DB_PASSWORD//\'/\'\'}"
_app_pw_sql="${APP_DB_PASSWORD//\'/\'\'}"
_exp_pw_sql="${POSTGRES_EXPORTER_PASSWORD//\'/\'\'}"

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<-EOSQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${WINDMILL_DB_USER}') THEN
    CREATE ROLE ${WINDMILL_DB_USER} LOGIN PASSWORD '${_wm_pw_sql}';
  ELSE
    ALTER ROLE ${WINDMILL_DB_USER} LOGIN PASSWORD '${_wm_pw_sql}';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${APP_DB_USER}') THEN
    CREATE ROLE ${APP_DB_USER} LOGIN PASSWORD '${_app_pw_sql}';
  ELSE
    ALTER ROLE ${APP_DB_USER} LOGIN PASSWORD '${_app_pw_sql}';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${POSTGRES_EXPORTER_USER}') THEN
    CREATE ROLE ${POSTGRES_EXPORTER_USER} LOGIN PASSWORD '${_exp_pw_sql}';
  ELSE
    ALTER ROLE ${POSTGRES_EXPORTER_USER} LOGIN PASSWORD '${_exp_pw_sql}';
  END IF;

  -- Windmill internal roles required by Windmill SQLx migrations & RLS (official init-db-as-superuser.sql)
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
GRANT pg_monitor TO ${POSTGRES_EXPORTER_USER};
GRANT windmill_user TO windmill_admin;
GRANT windmill_user TO ${WINDMILL_DB_USER};
GRANT windmill_admin TO ${WINDMILL_DB_USER};
EOSQL

if ! psql -tAc "SELECT 1 FROM pg_database WHERE datname='${WINDMILL_DB_NAME}'" --username "$POSTGRES_USER" --dbname postgres | grep -q 1; then
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres -c "CREATE DATABASE ${WINDMILL_DB_NAME} OWNER ${WINDMILL_DB_USER};"
else
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres -c "ALTER DATABASE ${WINDMILL_DB_NAME} OWNER TO ${WINDMILL_DB_USER};"
fi

if ! psql -tAc "SELECT 1 FROM pg_database WHERE datname='${APP_DB_NAME}'" --username "$POSTGRES_USER" --dbname postgres | grep -q 1; then
  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres -c "CREATE DATABASE ${APP_DB_NAME} OWNER ${APP_DB_USER};"
fi

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "${WINDMILL_DB_NAME}" <<-EOSQL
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

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "${APP_DB_NAME}" -c "CREATE EXTENSION IF NOT EXISTS vector;"
EOF
  chmod 755 "${dir}/initdb/01-init-databases.sh"
  rm -f "${dir}/initdb/02-jev-hybrid-schema.sh"

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME \
    POSTGRES_IMAGE POSTGRES_MEM_LIMIT POSTGRES_MEMSWAP_LIMIT \
    POSTGRES_SUPERUSER POSTGRES_SUPERUSER_PASSWORD \
    WINDMILL_DB_NAME WINDMILL_DB_USER WINDMILL_DB_PASSWORD \
    APP_DB_NAME APP_DB_USER APP_DB_PASSWORD \
    POSTGRES_EXPORTER_USER POSTGRES_EXPORTER_PASSWORD || return 1

  set_env_var "POSTGRES_SUPERUSER_PASSWORD" "$POSTGRES_SUPERUSER_PASSWORD" "${dir}/.env" || return 1
  set_env_var "WINDMILL_DB_PASSWORD" "$WINDMILL_DB_PASSWORD" "${dir}/.env" || return 1
  set_env_var "APP_DB_PASSWORD" "$APP_DB_PASSWORD" "${dir}/.env" || return 1
  set_env_var "POSTGRES_EXPORTER_PASSWORD" "$POSTGRES_EXPORTER_PASSWORD" "${dir}/.env" || return 1

  cat > "${dir}/docker-compose.yml" <<'EOF'
services:
  postgres:
    image: ${POSTGRES_IMAGE}
    container_name: postgres
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      POSTGRES_USER: ${POSTGRES_SUPERUSER}
      POSTGRES_PASSWORD: ${POSTGRES_SUPERUSER_PASSWORD}
      WINDMILL_DB_NAME: ${WINDMILL_DB_NAME}
      WINDMILL_DB_USER: ${WINDMILL_DB_USER}
      WINDMILL_DB_PASSWORD: ${WINDMILL_DB_PASSWORD}
      APP_DB_NAME: ${APP_DB_NAME}
      APP_DB_USER: ${APP_DB_USER}
      APP_DB_PASSWORD: ${APP_DB_PASSWORD}
      POSTGRES_EXPORTER_USER: ${POSTGRES_EXPORTER_USER}
      POSTGRES_EXPORTER_PASSWORD: ${POSTGRES_EXPORTER_PASSWORD}
    command: ["postgres", "-c", "config_file=/etc/postgresql/postgresql.conf"]
    volumes:
      - ./pgdata:/var/lib/postgresql/data
      - ./conf/postgresql.conf:/etc/postgresql/postgresql.conf:ro
      - ./initdb:/docker-entrypoint-initdb.d:ro
    networks:
      - internal-net
    mem_limit: ${POSTGRES_MEM_LIMIT}
    memswap_limit: ${POSTGRES_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_SUPERUSER}"]
      interval: 15s
      timeout: 5s
      retries: 5

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "PostgreSQL + pgvector" || return 1
  wait_for_container_health "postgres" 60 || true

  # Idempotently reconcile roles/grants/extensions on an already-running DB
  if cmd_exists docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'postgres'; then
    docker exec \
      -e POSTGRES_USER="${POSTGRES_SUPERUSER}" \
      -e WINDMILL_DB_NAME="${WINDMILL_DB_NAME}" \
      -e WINDMILL_DB_USER="${WINDMILL_DB_USER}" \
      -e WINDMILL_DB_PASSWORD="${WINDMILL_DB_PASSWORD}" \
      -e APP_DB_NAME="${APP_DB_NAME}" \
      -e APP_DB_USER="${APP_DB_USER}" \
      -e APP_DB_PASSWORD="${APP_DB_PASSWORD}" \
      -e POSTGRES_EXPORTER_USER="${POSTGRES_EXPORTER_USER}" \
      -e POSTGRES_EXPORTER_PASSWORD="${POSTGRES_EXPORTER_PASSWORD}" \
      postgres /docker-entrypoint-initdb.d/01-init-databases.sh >/dev/null 2>&1 \
      || log_warn "Could not auto-apply 01-init-databases.sh on running postgres."
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "postgres" || true
    cleanup_stale_temp_files "$dir" || true
  fi

  return 0
}

run_block_postgres_pgvector() {
  log_section "Phase 3 Block 1: PostgreSQL 16 + pgvector"

  run_check_or_prompt_env \
    "ENABLE_POSTGRES" \
    "PostgreSQL 16 + pgvector ($(postgres_dir))" \
    postgres_check \
    postgres_status \
    "Deploy PostgreSQL 16 + pgvector on internal-net?" \
    "Skip if PostgreSQL is managed externally." \
    postgres_apply
}
