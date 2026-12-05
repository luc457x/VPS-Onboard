#!/usr/bin/env bash
# Phase 4 Block 3: OpenBot (/srv/openbot)
# - Runs ghcr.io/nightly-labs/openbot:latest with custom seccomp.json + no-new-privileges:true
# - Configures shm_size (1g), stop_grace_period (60s), and binds both /data
#   (/srv/openbot/workspace/data) and /workspace (/srv/openbot/workspace) inside
#   the isolated openbot.img ext4 loop disk (owned by UID:GID 1000:1000)
# - Single container capped at 4 GB max RAM + 2 GB max swap (memswap_limit: 6144m), uncapped CPU by default
# - Connects to postgres, redis logical DB /1, and jev_embeddings over internal-net

openbot_dir() {
  printf '%s/openbot\n' "${SRV_ROOT:-/srv}"
}

_openbot_expected_domain() {
  resolve_service_domain "${OPENBOT_DOMAIN:-}" "openbot"
}

_openbot_expected_cert_resolver() {
  local dom="$1"
  resolve_traefik_cert_resolver "$dom"
}

_openbot_expected_entrypoint() {
  local dom="$1"
  local dmode="${TRAEFIK_DOMAIN_MODE:-}"
  if [[ "${dmode,,}" == "tailscale" ]] || is_tailscale_dns_domain "$dom"; then
    printf 'openbot\n'
  else
    printf 'websecure\n'
  fi
}

openbot_check() {
  local dir
  dir="$(openbot_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  [[ -s "${dir}/seccomp.json" ]] || return 1
  if [[ "${OPENBOT_EXPOSE_TRAEFIK:-false}" == "true" ]]; then
    local exp_dom="" exp_res="" exp_ep="" cur_dom="" cur_res="" cur_ep=""
    exp_dom="$(_openbot_expected_domain)"
    exp_res="$(_openbot_expected_cert_resolver "$exp_dom")"
    exp_ep="$(_openbot_expected_entrypoint "$exp_dom")"
    cur_dom="$(load_env_var "OPENBOT_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
    cur_res="$(load_env_var "TRAEFIK_CERT_RESOLVER" "${dir}/.env" 2>/dev/null || printf 'letsencrypt')"
    cur_ep="$(load_env_var "OPENBOT_TRAEFIK_ENTRYPOINT" "${dir}/.env" 2>/dev/null || printf 'websecure')"
    [[ "$cur_dom" == "$exp_dom" && "$cur_res" == "$exp_res" && "$cur_ep" == "$exp_ep" ]] || return 1
  fi
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot' || return 1
  fi
  return 0
}

openbot_status() {
  local dir
  dir="$(openbot_dir)"
  if [[ ! -s "${dir}/seccomp.json" ]]; then
    log_info "OpenBot seccomp profile (${dir}/seccomp.json) is not yet downloaded."
  fi
  log_info "OpenBot stack is not yet deployed in ${dir}."
}

openbot_fetch_seccomp() {
  local dir="$1"
  local seccomp_file="${dir}/seccomp.json"

  if [[ -s "$seccomp_file" ]]; then
    log_ok "OpenBot seccomp profile already present at ${seccomp_file}."
    return 0
  fi

  if (! cmd_exists curl && ! cmd_exists wget) || ([[ "$OPENBOT_SECCOMP_URL" == https://* ]] && [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]); then
    log_info "Installing curl and ca-certificates to fetch OpenBot seccomp profile..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates || return 1
  fi

  local tmp_file=""
  tmp_file="$(mktemp "${dir}/.seccomp.json.XXXXXX")" || return 1

  log_info "Downloading OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL}..."
  if cmd_exists curl; then
    if ! curl -fsSL --max-time 30 "$OPENBOT_SECCOMP_URL" -o "$tmp_file"; then
      rm -f "$tmp_file"
      log_err "Failed to download OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL}."
      return 1
    fi
  else
    if ! wget -qO "$tmp_file" --timeout=30 "$OPENBOT_SECCOMP_URL"; then
      rm -f "$tmp_file"
      log_err "Failed to download OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL}."
      return 1
    fi
  fi

  local valid_json=0
  if [[ -s "$tmp_file" ]]; then
    if cmd_exists python3; then
      python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$tmp_file" >/dev/null 2>&1 && valid_json=1
    elif cmd_exists jq; then
      jq empty "$tmp_file" >/dev/null 2>&1 && valid_json=1
    else
      local first_char=""
      first_char="$(sed -n '/[^[:space:]]/{s/^[[:space:]]*//;p;q;}' "$tmp_file" | cut -c1)"
      [[ "$first_char" == "{" ]] && valid_json=1
    fi
  fi

  if [[ "$valid_json" -ne 1 ]]; then
    rm -f "$tmp_file"
    log_err "Downloaded OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL} is empty or invalid JSON."
    return 1
  fi

  chmod 644 "$tmp_file" || { rm -f "$tmp_file"; return 1; }
  mv "$tmp_file" "$seccomp_file" || { rm -f "$tmp_file"; return 1; }
  log_ok "Downloaded OpenBot seccomp profile to ${seccomp_file}."
  return 0
}

openbot_apply() {
  local dir srv_root default_image
  dir="$(openbot_dir)"
  srv_root="${SRV_ROOT:-/srv}"
  default_image="ghcr.io/nightly-labs/openbot:latest"
  export OPENBOT_UID="${OPENBOT_UID:-1000}"
  export OPENBOT_GID="${OPENBOT_GID:-1000}"
  mkdir -p "${dir}/workspace" "${dir}/workspace/data" || return 1
  if [[ "$(id -u)" -eq 0 ]]; then
    if [[ "$(stat -c '%u:%g' "${dir}/workspace/data" 2>/dev/null || true)" == "0:0" ]]; then
      chown -R "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/data" || return 1
    fi
    chown "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace" "${dir}/workspace/data" || return 1
  fi

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"

  export OPENBOT_IMAGE="${OPENBOT_IMAGE:-${default_image}}"
  if [[ "$OPENBOT_IMAGE" == "openbot:latest" ]] && ! (cmd_exists docker && docker image inspect openbot:latest >/dev/null 2>&1); then
    log_warn "OPENBOT_IMAGE is set to legacy placeholder 'openbot:latest' (not found locally); updating to ${default_image}."
    export OPENBOT_IMAGE="$default_image"
    if [[ -f "${ENV_FILE:-}" ]] && grep -Eq '^[[:space:]]*OPENBOT_IMAGE=openbot:latest([[:space:]]|$)' "$ENV_FILE"; then
      set_env_var "OPENBOT_IMAGE" "$default_image" "$ENV_FILE" || true
    fi
  fi

  export OPENBOT_SECCOMP_URL="${OPENBOT_SECCOMP_URL:-https://raw.githubusercontent.com/nightly-labs/openbot/main/docker/seccomp.json}"
  export OPENBOT_SHM_SIZE="${OPENBOT_SHM_SIZE:-1g}"
  export OPENBOT_STOP_GRACE_PERIOD="${OPENBOT_STOP_GRACE_PERIOD:-60s}"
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
  export OPENBOT_DOMAIN
  OPENBOT_DOMAIN="$(_openbot_expected_domain)"
  export TRAEFIK_CERT_RESOLVER
  TRAEFIK_CERT_RESOLVER="$(_openbot_expected_cert_resolver "$OPENBOT_DOMAIN")"
  export OPENBOT_TRAEFIK_ENTRYPOINT
  OPENBOT_TRAEFIK_ENTRYPOINT="$(_openbot_expected_entrypoint "$OPENBOT_DOMAIN")"

  openbot_fetch_seccomp "$dir" || return 1

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME TRAEFIK_NET_NAME \
    OPENBOT_IMAGE OPENBOT_SECCOMP_URL OPENBOT_SHM_SIZE OPENBOT_STOP_GRACE_PERIOD \
    OPENBOT_GIT_NAME OPENBOT_GIT_EMAIL \
    APP_DB_NAME APP_DB_USER APP_DB_PASSWORD REDIS_PASSWORD \
    JEV_PORT JEV_MODEL_ID JEV_EMBEDDING_DIM \
    OPENBOT_MEM_LIMIT OPENBOT_MEMSWAP_LIMIT OPENBOT_CPUS \
    OPENBOT_DOMAIN TRAEFIK_CERT_RESOLVER OPENBOT_TRAEFIK_ENTRYPOINT || return 1

  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    set_env_var "OPENBOT_DOMAIN" "$OPENBOT_DOMAIN" "${dir}/.env" || return 1
    set_env_var "TRAEFIK_CERT_RESOLVER" "$TRAEFIK_CERT_RESOLVER" "${dir}/.env" || return 1
    set_env_var "OPENBOT_TRAEFIK_ENTRYPOINT" "$OPENBOT_TRAEFIK_ENTRYPOINT" "${dir}/.env" || return 1
  fi

  if [[ -f "${dir}/.env" && "$OPENBOT_IMAGE" != "openbot:latest" ]] && grep -Eq '^[[:space:]]*OPENBOT_IMAGE=openbot:latest([[:space:]]|$)' "${dir}/.env"; then
    set_env_var "OPENBOT_IMAGE" "$OPENBOT_IMAGE" "${dir}/.env" || return 1
  fi

  local compose_file="${dir}/docker-compose.yml"
  cat > "$compose_file" <<EOF
services:
  openbot:
    image: \${OPENBOT_IMAGE}
    container_name: openbot
    restart: unless-stopped
    security_opt:
      - seccomp=${srv_root}/openbot/seccomp.json
      - no-new-privileges:true
    shm_size: \${OPENBOT_SHM_SIZE}
    stop_grace_period: \${OPENBOT_STOP_GRACE_PERIOD}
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
      - ${srv_root}/openbot/workspace/data:/data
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
      - "traefik.http.routers.openbot.entrypoints=${OPENBOT_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.openbot.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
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

  if cmd_exists docker && docker info >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot'; then
    if is_interactive && [[ -t 0 && -t 1 ]]; then
      if prompt_yes_no "Run interactive 'openbot login' inside the openbot container now?" "You can run it later anytime with: docker exec -it openbot openbot login"; then
        run_with_retry "OpenBot login" docker exec -it openbot openbot login || \
          log_warn "OpenBot login was not completed. Run manually later: docker exec -it openbot openbot login"
      fi
    else
      log_info "Complete OpenBot authentication with: docker exec -it openbot openbot login"
    fi
  else
    log_info "After starting OpenBot, authenticate with: docker exec -it openbot openbot login"
  fi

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
