#!/usr/bin/env bash
# Phase 3 Block 4: Prometheus + Exporters + Tailscale remote_write (/srv/infra/prometheus)
# - Split retention: lean 3d / 2GB local TSDB on VPS (no Grafana on VPS), 60s scrape interval
# - Pushes metrics via remote_write over Tailscale to local PC receiver + Grafana
# - Interactive prompt fallback when PROMETHEUS_REMOTE_WRITE_URL is undeclared/empty
# - Exporters bind ONLY to internal-net (zero public ports); Prometheus optionally binds ${TAILSCALE_IP}:9090

prometheus_dir() {
  printf '%s/infra/prometheus\n' "${SRV_ROOT:-/srv}"
}

_prometheus_traefik_enabled() {
  case "${PROMETHEUS_EXPOSE_TRAEFIK:-true}" in
    true|TRUE|yes|YES|1) return 0 ;;
    *) return 1 ;;
  esac
}

_prometheus_expected_domain() {
  resolve_service_domain "${PROMETHEUS_DOMAIN:-}" "prometheus"
}

_prometheus_expected_cert_resolver() {
  local dom="$1"
  resolve_traefik_cert_resolver "$dom"
}

_prometheus_expected_entrypoint() {
  local dom="$1"
  local dmode="${TRAEFIK_DOMAIN_MODE:-}"
  if [[ "${dmode,,}" == "tailscale" ]] || is_tailscale_dns_domain "$dom"; then
    printf 'prometheus\n'
  else
    printf 'websecure\n'
  fi
}

prometheus_check() {
  local dir
  dir="$(prometheus_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/prometheus.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1

  if _prometheus_traefik_enabled; then
    grep -Fq 'traefik.http.routers.prometheus.rule' "${dir}/docker-compose.yml" || return 1
    local exp_dom="" exp_res="" exp_ep="" cur_dom="" cur_res="" cur_ep=""
    exp_dom="$(_prometheus_expected_domain)"
    exp_res="$(_prometheus_expected_cert_resolver "$exp_dom")"
    exp_ep="$(_prometheus_expected_entrypoint "$exp_dom")"
    cur_dom="$(load_env_var "PROMETHEUS_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
    cur_res="$(load_env_var "TRAEFIK_CERT_RESOLVER" "${dir}/.env" 2>/dev/null || printf 'letsencrypt')"
    cur_ep="$(load_env_var "PROMETHEUS_TRAEFIK_ENTRYPOINT" "${dir}/.env" 2>/dev/null || printf 'websecure')"
    [[ "$cur_dom" == "$exp_dom" && "$cur_res" == "$exp_res" && "$cur_ep" == "$exp_ep" ]] || return 1
  else
    ! grep -Fq 'traefik.enable=true' "${dir}/docker-compose.yml" || return 1
  fi

  ! grep -Fq '/var/run:/var/run:ro' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'no-new-privileges:true' "${dir}/docker-compose.yml" || return 1

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'prometheus' || return 1
  fi
  return 0
}

prometheus_status() {
  local dir
  dir="$(prometheus_dir)"
  log_info "Prometheus observability stack is not yet deployed in ${dir}."
}

_configure_remote_write_interactive() {
  local reconf=0
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    reconf=1
  fi

  if [[ "$reconf" -eq 1 ]]; then
    if ! prompt_yes_no \
      "Enable Prometheus remote_write push over Tailscale (currently: ${PROMETHEUS_REMOTE_WRITE_ENABLED:-no}${PROMETHEUS_REMOTE_WRITE_URL:+, url=${PROMETHEUS_REMOTE_WRITE_URL}})?" \
      "Skip to run local-only 3d/2GB retention on the VPS and remove any stale remote_write Basic Auth file."; then
      export PROMETHEUS_REMOTE_WRITE_ENABLED="no"
      export PROMETHEUS_REMOTE_WRITE_USER=""
      export PROMETHEUS_REMOTE_WRITE_PASSWORD=""
      if [[ -f "${ENV_FILE:-}" ]]; then
        set_env_var "PROMETHEUS_REMOTE_WRITE_ENABLED" "no" "$ENV_FILE" || true
      fi
      return 0
    fi
  else
    if ! prompt_yn_or_env \
      "PROMETHEUS_REMOTE_WRITE_ENABLED" \
      "Enable Prometheus remote_write push over Tailscale to your local PC receiver?" \
      "Skip to run local-only 3d/2GB retention on the VPS."; then
      export PROMETHEUS_REMOTE_WRITE_ENABLED="no"
      return 0
    fi
  fi

  local rw_url="${PROMETHEUS_REMOTE_WRITE_URL:-}"
  local prompted_url=0
  while true; do
    if [[ -z "$rw_url" || ( "$reconf" -eq 1 && "$prompted_url" -eq 0 ) ]]; then
      if [[ "$DRY_RUN" == "1" ]] || ! is_interactive; then
        log_skip "PROMETHEUS_REMOTE_WRITE_URL is empty in non-interactive/dry-run mode — skipping remote_write."
        export PROMETHEUS_REMOTE_WRITE_ENABLED="no"
        return 0
      fi

      local prev_url="$rw_url"
      PROMETHEUS_REMOTE_WRITE_URL=""
      rw_url="$(prompt_value_or_env "PROMETHEUS_REMOTE_WRITE_URL" "Local PC Prometheus/VictoriaMetrics remote_write URL (e.g. http://100.x.y.z:9090/api/v1/write; blank to skip)" "$prev_url")"
      prompted_url=1
      rw_url="${rw_url#"${rw_url%%[![:space:]]*}"}"
      rw_url="${rw_url%"${rw_url##*[![:space:]]}"}"
      if [[ -z "$rw_url" ]]; then
        log_skip "No remote_write URL provided — skipping remote_write."
        export PROMETHEUS_REMOTE_WRITE_ENABLED="no"
        return 0
      fi
    fi

    if [[ "$rw_url" =~ ^https?://[^[:space:]]+$ ]]; then
      break
    fi

    log_warn "Invalid PROMETHEUS_REMOTE_WRITE_URL='${rw_url}' (must start with http:// or https://)."
    if [[ "$DRY_RUN" != "1" ]] && is_interactive && prompt_yes_no "Re-enter remote_write URL?" "Skip to disable remote_write."; then
      rw_url=""
      unset PROMETHEUS_REMOTE_WRITE_URL
      continue
    fi
    export PROMETHEUS_REMOTE_WRITE_ENABLED="no"
    return 0
  done

  export PROMETHEUS_REMOTE_WRITE_ENABLED="yes"
  export PROMETHEUS_REMOTE_WRITE_URL="$rw_url"
  if [[ -f "$ENV_FILE" ]]; then
    set_env_var "PROMETHEUS_REMOTE_WRITE_ENABLED" "yes" "$ENV_FILE" || true
    set_env_var "PROMETHEUS_REMOTE_WRITE_URL" "$rw_url" "$ENV_FILE" || true
  fi

  if [[ "$reconf" -eq 1 || -z "${PROMETHEUS_REMOTE_WRITE_USER:-}" || -z "${PROMETHEUS_REMOTE_WRITE_PASSWORD:-}" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    if prompt_yes_no \
      "Configure/keep HTTP Basic Auth for remote_write?" \
      "Skip if your Tailscale receiver does not require Basic Auth."; then
      local prev_user="${PROMETHEUS_REMOTE_WRITE_USER:-}"
      local prev_pass="${PROMETHEUS_REMOTE_WRITE_PASSWORD:-}"
      PROMETHEUS_REMOTE_WRITE_USER=""
      PROMETHEUS_REMOTE_WRITE_PASSWORD=""
      local rw_user="" rw_pass=""
      rw_user="$(prompt_value_or_env "PROMETHEUS_REMOTE_WRITE_USER" "remote_write Basic Auth username" "$prev_user")"
      if [[ -n "$rw_user" ]]; then
        rw_pass="$(prompt_secret_or_env "PROMETHEUS_REMOTE_WRITE_PASSWORD" "remote_write Basic Auth password${prev_pass:+ (Enter to keep existing)}" "$prev_pass")"
        export PROMETHEUS_REMOTE_WRITE_USER="$rw_user"
        export PROMETHEUS_REMOTE_WRITE_PASSWORD="$rw_pass"
        if [[ -f "$ENV_FILE" ]]; then
          set_env_var "PROMETHEUS_REMOTE_WRITE_USER" "$rw_user" "$ENV_FILE" || true
          set_env_var "PROMETHEUS_REMOTE_WRITE_PASSWORD" "$rw_pass" "$ENV_FILE" || true
        fi
      fi
    elif [[ "$reconf" -eq 1 ]]; then
      export PROMETHEUS_REMOTE_WRITE_USER=""
      export PROMETHEUS_REMOTE_WRITE_PASSWORD=""
      if [[ -f "$ENV_FILE" ]]; then
        set_env_var "PROMETHEUS_REMOTE_WRITE_USER" "" "$ENV_FILE" || true
        set_env_var "PROMETHEUS_REMOTE_WRITE_PASSWORD" "" "$ENV_FILE" || true
      fi
    fi
  fi

  return 0
}

prometheus_apply() {
  local bind_ts="${PROMETHEUS_BIND_TAILSCALE_PORT:-false}"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    if prompt_yes_no \
      "Bind Prometheus port 9090 on Tailscale IP (currently: ${bind_ts})?" \
      "Skip (default) to keep Prometheus on internal-net only."; then
      bind_ts="true"
    else
      bind_ts="false"
    fi
    export PROMETHEUS_BIND_TAILSCALE_PORT="$bind_ts"
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "PROMETHEUS_BIND_TAILSCALE_PORT" "$bind_ts" "$ENV_FILE" || true
  fi
  local ts_ip=""
  case "${bind_ts,,}" in
    true|yes|1)
      if ! ts_ip="$(resolve_tailscale_ip)"; then
        log_err "Prometheus Tailscale port binding aborted: valid Tailscale CGNAT IPv4 (100.64.0.0/10) not found. Never binding 9090 to 0.0.0.0."
        mark_apply_hard_error
        return 1
      fi
      export TAILSCALE_IP="$ts_ip"
      bind_ts="true"
      ;;
    *)
      bind_ts="false"
      ;;
  esac

  _configure_remote_write_interactive

  export PROMETHEUS_EXPOSE_TRAEFIK="${PROMETHEUS_EXPOSE_TRAEFIK:-true}"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    if prompt_yes_no \
      "Expose Prometheus UI via Traefik (Tailscale-only) (currently: ${PROMETHEUS_EXPOSE_TRAEFIK})?" \
      "Skip to keep Prometheus UI unexposed via Traefik (internal-net only)."; then
      export PROMETHEUS_EXPOSE_TRAEFIK="true"
    else
      export PROMETHEUS_EXPOSE_TRAEFIK="false"
    fi
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "PROMETHEUS_EXPOSE_TRAEFIK" "$PROMETHEUS_EXPOSE_TRAEFIK" "$ENV_FILE" || true
  fi

  local dir
  dir="$(prometheus_dir)"
  mkdir -p "${dir}/data" || return 1
  chown 65534:65534 "${dir}/data" 2>/dev/null || true

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export PROMETHEUS_DOMAIN
  PROMETHEUS_DOMAIN="$(_prometheus_expected_domain)"
  export TRAEFIK_CERT_RESOLVER
  TRAEFIK_CERT_RESOLVER="$(_prometheus_expected_cert_resolver "$PROMETHEUS_DOMAIN")"
  export PROMETHEUS_TRAEFIK_ENTRYPOINT
  PROMETHEUS_TRAEFIK_ENTRYPOINT="$(_prometheus_expected_entrypoint "$PROMETHEUS_DOMAIN")"

  export PROMETHEUS_IMAGE="${PROMETHEUS_IMAGE:-prom/prometheus:v2.55.1}"
  export PROMETHEUS_MEM_LIMIT="${PROMETHEUS_MEM_LIMIT:-384m}"
  export PROMETHEUS_SWAP_ADD="${PROMETHEUS_SWAP_ADD:-256m}"
  export PROMETHEUS_MEMSWAP_LIMIT
  PROMETHEUS_MEMSWAP_LIMIT="$(calc_memswap_limit "$PROMETHEUS_MEM_LIMIT" "$PROMETHEUS_SWAP_ADD")" || return 1
  export PROMETHEUS_RETENTION_TIME="${PROMETHEUS_RETENTION_TIME:-3d}"
  export PROMETHEUS_RETENTION_SIZE="${PROMETHEUS_RETENTION_SIZE:-2GB}"
  export PROMETHEUS_SCRAPE_INTERVAL="${PROMETHEUS_SCRAPE_INTERVAL:-60s}"
  export PROMETHEUS_SCRAPE_TIMEOUT="${PROMETHEUS_SCRAPE_TIMEOUT:-15s}"
  export PROMETHEUS_EXTERNAL_LABEL_INSTANCE="${PROMETHEUS_EXTERNAL_LABEL_INSTANCE:-vps-debian13}"

  export NODE_EXPORTER_IMAGE="${NODE_EXPORTER_IMAGE:-prom/node-exporter:v1.9.0}"
  export NODE_EXPORTER_MEM_LIMIT="${NODE_EXPORTER_MEM_LIMIT:-64m}"
  export NODE_EXPORTER_SWAP_ADD="${NODE_EXPORTER_SWAP_ADD:-64m}"
  export NODE_EXPORTER_MEMSWAP_LIMIT
  NODE_EXPORTER_MEMSWAP_LIMIT="$(calc_memswap_limit "$NODE_EXPORTER_MEM_LIMIT" "$NODE_EXPORTER_SWAP_ADD")" || return 1

  export CADVISOR_IMAGE="${CADVISOR_IMAGE:-gcr.io/cadvisor/cadvisor:v0.51.0}"
  export CADVISOR_MEM_LIMIT="${CADVISOR_MEM_LIMIT:-128m}"
  export CADVISOR_SWAP_ADD="${CADVISOR_SWAP_ADD:-64m}"
  export CADVISOR_MEMSWAP_LIMIT
  CADVISOR_MEMSWAP_LIMIT="$(calc_memswap_limit "$CADVISOR_MEM_LIMIT" "$CADVISOR_SWAP_ADD")" || return 1

  export POSTGRES_EXPORTER_IMAGE="${POSTGRES_EXPORTER_IMAGE:-prometheuscommunity/postgres-exporter:v0.16.0}"
  export POSTGRES_EXPORTER_MEM_LIMIT="${POSTGRES_EXPORTER_MEM_LIMIT:-64m}"
  export POSTGRES_EXPORTER_SWAP_ADD="${POSTGRES_EXPORTER_SWAP_ADD:-64m}"
  export POSTGRES_EXPORTER_MEMSWAP_LIMIT
  POSTGRES_EXPORTER_MEMSWAP_LIMIT="$(calc_memswap_limit "$POSTGRES_EXPORTER_MEM_LIMIT" "$POSTGRES_EXPORTER_SWAP_ADD")" || return 1
  export POSTGRES_EXPORTER_USER="${POSTGRES_EXPORTER_USER:-postgres_exporter}"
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
  resolve_existing_or_generate_secret "POSTGRES_EXPORTER_PASSWORD" "${SRV_ROOT:-/srv}/data/postgres/.env" "${dir}/.env"

  export REDIS_EXPORTER_IMAGE="${REDIS_EXPORTER_IMAGE:-oliver006/redis_exporter:v1.67.0-alpine}"
  export REDIS_EXPORTER_MEM_LIMIT="${REDIS_EXPORTER_MEM_LIMIT:-64m}"
  export REDIS_EXPORTER_SWAP_ADD="${REDIS_EXPORTER_SWAP_ADD:-64m}"
  export REDIS_EXPORTER_MEMSWAP_LIMIT
  REDIS_EXPORTER_MEMSWAP_LIMIT="$(calc_memswap_limit "$REDIS_EXPORTER_MEM_LIMIT" "$REDIS_EXPORTER_SWAP_ADD")" || return 1

  resolve_existing_or_generate_secret "REDIS_PASSWORD" "${SRV_ROOT:-/srv}/data/redis/.env" "${dir}/.env"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/prometheus.yml" "prometheus" || true
    archive_config_file "${dir}/docker-compose.yml" "prometheus" || true
    archive_config_file "${dir}/.env" "prometheus" || true
  fi

  local rw_password_mount=""
  if [[ "${PROMETHEUS_REMOTE_WRITE_ENABLED:-no}" == "yes" && -n "${PROMETHEUS_REMOTE_WRITE_USER:-}" && -n "${PROMETHEUS_REMOTE_WRITE_PASSWORD:-}" ]]; then
    local tmp_rw_pw=""
    tmp_rw_pw="$(mktemp "${dir}/.remote_write_password.XXXXXX")" || return 1
    chmod 600 "$tmp_rw_pw" || { rm -f "$tmp_rw_pw"; return 1; }
    printf '%s' "${PROMETHEUS_REMOTE_WRITE_PASSWORD}" > "$tmp_rw_pw" || { rm -f "$tmp_rw_pw"; return 1; }
    chown 65534:65534 "$tmp_rw_pw" 2>/dev/null || true
    mv "$tmp_rw_pw" "${dir}/remote_write_password" || { rm -f "$tmp_rw_pw"; return 1; }
    rw_password_mount="true"
  elif [[ -f "${dir}/remote_write_password" ]]; then
    safe_remove_file "${dir}/remote_write_password" "remote_write basic auth disabled" || true
  fi

  local prom_cfg="${dir}/prometheus.yml"
  cat > "$prom_cfg" <<EOF
# Managed by VPS-Onboard — Lean VPS Collector (3d / 2GB local + Tailscale remote_write)
global:
  scrape_interval: ${PROMETHEUS_SCRAPE_INTERVAL}
  scrape_timeout: ${PROMETHEUS_SCRAPE_TIMEOUT}
  evaluation_interval: ${PROMETHEUS_SCRAPE_INTERVAL}
  external_labels:
    instance: "${PROMETHEUS_EXTERNAL_LABEL_INSTANCE}"
    role: "vps-collector"

scrape_configs:
  - job_name: "prometheus"
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: "node_exporter"
    static_configs:
      - targets: ["node_exporter:9100"]

  - job_name: "cadvisor"
    static_configs:
      - targets: ["cadvisor:8080"]

  - job_name: "postgres_exporter"
    static_configs:
      - targets: ["postgres_exporter:9187"]

  - job_name: "redis_exporter"
    static_configs:
      - targets: ["redis_exporter:9121"]

  - job_name: "traefik"
    static_configs:
      - targets: ["traefik:8082"]
EOF

  if [[ "${PROMETHEUS_REMOTE_WRITE_ENABLED:-no}" == "yes" && -n "${PROMETHEUS_REMOTE_WRITE_URL:-}" ]]; then
    cat >> "$prom_cfg" <<EOF

remote_write:
  - url: "${PROMETHEUS_REMOTE_WRITE_URL}"
    queue_config:
      capacity: 2500
      max_shards: 4
      min_shards: 1
      max_samples_per_send: 500
      batch_send_deadline: 30s
EOF
    if [[ "$rw_password_mount" == "true" ]]; then
      cat >> "$prom_cfg" <<EOF
    basic_auth:
      username: "${PROMETHEUS_REMOTE_WRITE_USER}"
      password_file: /etc/prometheus/remote_write_password
EOF
    fi
  fi
  chmod 644 "$prom_cfg"

  local env_keys=(
    VPS_TIMEZONE INTERNAL_NET_NAME
    PROMETHEUS_IMAGE PROMETHEUS_MEM_LIMIT PROMETHEUS_MEMSWAP_LIMIT
    PROMETHEUS_RETENTION_TIME PROMETHEUS_RETENTION_SIZE
    PROMETHEUS_SCRAPE_INTERVAL PROMETHEUS_SCRAPE_TIMEOUT
    NODE_EXPORTER_IMAGE NODE_EXPORTER_MEM_LIMIT NODE_EXPORTER_MEMSWAP_LIMIT
    CADVISOR_IMAGE CADVISOR_MEM_LIMIT CADVISOR_MEMSWAP_LIMIT
    POSTGRES_EXPORTER_IMAGE POSTGRES_EXPORTER_MEM_LIMIT POSTGRES_EXPORTER_MEMSWAP_LIMIT
    POSTGRES_EXPORTER_USER POSTGRES_EXPORTER_PASSWORD
    REDIS_EXPORTER_IMAGE REDIS_EXPORTER_MEM_LIMIT REDIS_EXPORTER_MEMSWAP_LIMIT
    REDIS_PASSWORD
  )
  if [[ "$bind_ts" == "true" ]]; then
    env_keys+=(TAILSCALE_IP)
  fi
  if _prometheus_traefik_enabled; then
    env_keys+=(TRAEFIK_NET_NAME PROMETHEUS_DOMAIN TRAEFIK_CERT_RESOLVER PROMETHEUS_TRAEFIK_ENTRYPOINT)
  fi
  render_env_file "${dir}/.env" "${env_keys[@]}" || return 1
  set_compose_env_var "POSTGRES_EXPORTER_USER" "$POSTGRES_EXPORTER_USER" "${dir}/.env" || return 1
  set_compose_env_var "POSTGRES_EXPORTER_PASSWORD" "$POSTGRES_EXPORTER_PASSWORD" "${dir}/.env" || return 1
  set_compose_env_var "REDIS_PASSWORD" "$REDIS_PASSWORD" "${dir}/.env" || return 1
  if [[ "$bind_ts" == "true" ]]; then
    set_compose_env_var "TAILSCALE_IP" "$TAILSCALE_IP" "${dir}/.env" || return 1
  fi
  if _prometheus_traefik_enabled; then
    set_compose_env_var "PROMETHEUS_DOMAIN" "$PROMETHEUS_DOMAIN" "${dir}/.env" || return 1
    set_compose_env_var "TRAEFIK_CERT_RESOLVER" "$TRAEFIK_CERT_RESOLVER" "${dir}/.env" || return 1
    set_compose_env_var "PROMETHEUS_TRAEFIK_ENTRYPOINT" "$PROMETHEUS_TRAEFIK_ENTRYPOINT" "${dir}/.env" || return 1
  fi
  if [[ "$bind_ts" != "true" && "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    remove_env_var "TAILSCALE_IP" "${dir}/.env" || true
  fi

  local compose_file="${dir}/docker-compose.yml"
  cat > "$compose_file" <<'EOF'
services:
  prometheus:
    image: ${PROMETHEUS_IMAGE}
    container_name: prometheus
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--config.file=/etc/prometheus/prometheus.yml"
      - "--storage.tsdb.path=/prometheus"
      - "--storage.tsdb.retention.time=${PROMETHEUS_RETENTION_TIME}"
      - "--storage.tsdb.retention.size=${PROMETHEUS_RETENTION_SIZE}"
      - "--storage.tsdb.wal-compression"
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - ./data:/prometheus
EOF

  if [[ "$rw_password_mount" == "true" ]]; then
    printf '      - ./remote_write_password:/etc/prometheus/remote_write_password:ro\n' >> "$compose_file"
  fi

  if [[ "$bind_ts" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
    ports:
      - "${TAILSCALE_IP}:9090:9090"
EOF
  fi

  cat >> "$compose_file" <<'EOF'
    networks:
      - internal-net
EOF
  if _prometheus_traefik_enabled; then
    printf '      - traefik-net\n' >> "$compose_file"
  fi
  cat >> "$compose_file" <<'EOF'
    mem_limit: ${PROMETHEUS_MEM_LIMIT}
    memswap_limit: ${PROMETHEUS_MEMSWAP_LIMIT}
EOF
  if _prometheus_traefik_enabled; then
    cat >> "$compose_file" <<'EOF'
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.prometheus.rule=Host(`${PROMETHEUS_DOMAIN}`)"
      - "traefik.http.routers.prometheus.entrypoints=${PROMETHEUS_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.prometheus.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.prometheus.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.prometheus.loadbalancer.server.port=9090"
EOF
  fi
  cat >> "$compose_file" <<'EOF'

  node_exporter:
    image: ${NODE_EXPORTER_IMAGE}
    container_name: node_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--path.rootfs=/host"
    pid: host
    volumes:
      - /:/host:ro,rslave
    networks:
      - internal-net
    mem_limit: ${NODE_EXPORTER_MEM_LIMIT}
    memswap_limit: ${NODE_EXPORTER_MEMSWAP_LIMIT}

  cadvisor:
    image: ${CADVISOR_IMAGE}
    container_name: cadvisor
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--housekeeping_interval=60s"
      - "--docker_only=true"
      - "--disable_metrics=percpu,sched,tcp,udp,disk,diskIO,hugetlb,referenced_memory,cpu_topology,resctrl"
    volumes:
      - /:/rootfs:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - /sys:/sys:ro
      - /var/lib/docker/:/var/lib/docker:ro
    networks:
      - internal-net
    mem_limit: ${CADVISOR_MEM_LIMIT}
    memswap_limit: ${CADVISOR_MEMSWAP_LIMIT}

  postgres_exporter:
    image: ${POSTGRES_EXPORTER_IMAGE}
    container_name: postgres_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
      DATA_SOURCE_URI: postgres:5432/postgres?sslmode=disable
      DATA_SOURCE_USER: ${POSTGRES_EXPORTER_USER}
      DATA_SOURCE_PASS: ${POSTGRES_EXPORTER_PASSWORD}
    networks:
      - internal-net
    mem_limit: ${POSTGRES_EXPORTER_MEM_LIMIT}
    memswap_limit: ${POSTGRES_EXPORTER_MEMSWAP_LIMIT}

  redis_exporter:
    image: ${REDIS_EXPORTER_IMAGE}
    container_name: redis_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
      REDIS_ADDR: redis://redis:6379
      REDIS_PASSWORD: ${REDIS_PASSWORD}
    networks:
      - internal-net
    mem_limit: ${REDIS_EXPORTER_MEM_LIMIT}
    memswap_limit: ${REDIS_EXPORTER_MEMSWAP_LIMIT}

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  if _prometheus_traefik_enabled; then
    cat >> "$compose_file" <<'EOF'
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
EOF
  fi
  chmod 644 "$compose_file"

  # Idempotently provision/reconcile pg_monitor role & password if postgres container is already running
  if cmd_exists docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'postgres'; then
    local pg_super="${POSTGRES_SUPERUSER:-}"
    if [[ -z "$pg_super" && -f "${SRV_ROOT:-/srv}/data/postgres/.env" ]]; then
      pg_super="$(load_env_var "POSTGRES_SUPERUSER" "${SRV_ROOT:-/srv}/data/postgres/.env" 2>/dev/null || true)"
    fi
    pg_super="${pg_super:-postgres}"
    local pg_exp_pw_sql="${POSTGRES_EXPORTER_PASSWORD//\'/\'\'}"
    docker exec -i postgres psql -v ON_ERROR_STOP=1 -U "${pg_super}" -d postgres <<-EOSQL >/dev/null 2>&1 || log_warn "Could not auto-provision pg_monitor role on running postgres."
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${POSTGRES_EXPORTER_USER}') THEN
    CREATE ROLE ${POSTGRES_EXPORTER_USER} LOGIN PASSWORD '${pg_exp_pw_sql}';
  ELSE
    ALTER ROLE ${POSTGRES_EXPORTER_USER} LOGIN PASSWORD '${pg_exp_pw_sql}';
  END IF;
END
\$\$;
GRANT pg_monitor TO ${POSTGRES_EXPORTER_USER};
EOSQL
  fi

  compose_up_stack "$dir" "Prometheus Observability" || return 1
  if _prometheus_traefik_enabled; then
    if [[ "$PROMETHEUS_TRAEFIK_ENTRYPOINT" == "prometheus" ]]; then
      log_info "Prometheus UI (Tailscale-only): https://${PROMETHEUS_DOMAIN}:8445/"
    else
      log_info "Prometheus UI (Tailscale-only): https://${PROMETHEUS_DOMAIN}/"
    fi
  fi
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "prometheus" || true
    cleanup_stale_temp_files "$dir" || true
  fi
  return 0
}

run_block_prometheus_observability() {
  log_section "Phase 3 Block 4: Prometheus + Exporters Observability"

  run_check_or_prompt_env \
    "ENABLE_PROMETHEUS" \
    "Prometheus + Exporters ($(prometheus_dir))" \
    prometheus_check \
    prometheus_status \
    "Deploy lean Prometheus + exporters (3d/2GB local + optional Tailscale remote_write)?" \
    "Skip if observability is managed externally." \
    prometheus_apply
}
