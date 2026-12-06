#!/usr/bin/env bash
# Phase 4 Block 2: JEV Local Embeddings (/srv/data/jev)
# - Durable OpenAI-compatible /v1/embeddings service contract over internal-net ONLY
# - 100% .env-driven (zero hardcoded image, model ID, dimension, port, thread count, or memory limits)
# - Zero published host ports, zero Traefik labels, no CPU cap
# - Persistent ./models cache (excluded from Phase 5 R2 backups while docker-compose.yml is included)

jev_dir() {
  printf '%s/data/jev\n' "${SRV_ROOT:-/srv}"
}

_jev_is_legacy_broken_image() {
  local img="${1:-}"
  [[ "$img" == *:cpu-1.5 || "$img" == *:cpu-1.6 ]]
}

_jev_resolve_migrated_image() {
  local cur_img="${1:-}"
  if _jev_is_legacy_broken_image "$cur_img" && [[ -f "${ENV_EXAMPLE_FILE:-}" ]]; then
    local example_img=""
    example_img="$(load_env_var "JEV_IMAGE" "$ENV_EXAMPLE_FILE" 2>/dev/null || true)"
    if [[ -n "$example_img" && "$example_img" != "$cur_img" && "${cur_img%:*}" == "${example_img%:*}" ]]; then
      printf '%s\n' "$example_img"
      return 0
    fi
  fi
  printf '%s\n' "$cur_img"
}

_jev_container_is_healthy_or_running() {
  local name="$1"
  local state="" health=""
  state="$(docker inspect --format '{{.State.Status}}' "$name" 2>/dev/null || true)"
  [[ "$state" == "running" ]] || return 1
  health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$name" 2>/dev/null || true)"
  [[ "$health" != "unhealthy" ]] || return 1
  return 0
}

jev_check() {
  local dir
  dir="$(jev_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  grep -Fq '/health' "${dir}/docker-compose.yml" || return 1

  local cur_img=""
  cur_img="$(load_env_var "JEV_IMAGE" "${dir}/.env" 2>/dev/null || true)"
  if _jev_is_legacy_broken_image "$cur_img"; then
    return 1
  fi

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    _jev_container_is_healthy_or_running "jev_embeddings" || return 1
  fi
  return 0
}

jev_status() {
  local dir
  dir="$(jev_dir)"
  log_info "JEV Local Embeddings stack is not yet deployed in ${dir}."
}

jev_apply() {
  local dir
  dir="$(jev_dir)"
  mkdir -p "${dir}/models" || return 1

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"

  require_env_vars \
    JEV_IMAGE JEV_MODEL_ID JEV_EMBEDDING_DIM JEV_PORT \
    JEV_THREADS JEV_MEM_LIMIT JEV_SWAP_ADD || return 1

  local old_model=""
  if [[ -f "${dir}/.env" ]]; then
    old_model="$(load_env_var "JEV_MODEL_ID" "${dir}/.env" 2>/dev/null || true)"
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'JEV embedding model ID [%s]: ' "$JEV_MODEL_ID"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export JEV_MODEL_ID="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "JEV_MODEL_ID" "$JEV_MODEL_ID" "$ENV_FILE" || true
    fi
    printf 'JEV embedding dimension [%s]: ' "$JEV_EMBEDDING_DIM"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export JEV_EMBEDDING_DIM="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "JEV_EMBEDDING_DIM" "$JEV_EMBEDDING_DIM" "$ENV_FILE" || true
    fi
    printf 'JEV CPU threads (OMP_NUM_THREADS) [%s]: ' "$JEV_THREADS"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export JEV_THREADS="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "JEV_THREADS" "$JEV_THREADS" "$ENV_FILE" || true
    fi
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/docker-compose.yml" "jev" || true
    archive_config_file "${dir}/.env" "jev" || true
  fi

  if [[ ! "${JEV_EMBEDDING_DIM}" =~ ^[1-9][0-9]*$ ]]; then
    log_err "Invalid JEV_EMBEDDING_DIM='${JEV_EMBEDDING_DIM}' (must be a positive integer)."
    return 1
  fi
  if [[ ! "${JEV_PORT}" =~ ^[1-9][0-9]*$ ]]; then
    log_err "Invalid JEV_PORT='${JEV_PORT}' (must be a positive integer)."
    return 1
  fi

  export JEV_MEMSWAP_LIMIT
  JEV_MEMSWAP_LIMIT="$(calc_memswap_limit "$JEV_MEM_LIMIT" "$JEV_SWAP_ADD")" || return 1

  local migrated_img=""
  migrated_img="$(_jev_resolve_migrated_image "$JEV_IMAGE")"
  if [[ -n "$migrated_img" && "$migrated_img" != "$JEV_IMAGE" ]]; then
    log_warn "JEV_IMAGE '${JEV_IMAGE}' is affected by the hf-hub 0.3.2 relative redirect bug; upgrading to '${migrated_img}'."
    export JEV_IMAGE="$migrated_img"
    if [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]]; then
      local master_img=""
      master_img="$(load_env_var "JEV_IMAGE" "$ENV_FILE" 2>/dev/null || true)"
      if _jev_is_legacy_broken_image "$master_img"; then
        set_env_var "JEV_IMAGE" "$JEV_IMAGE" "$ENV_FILE" || true
      fi
    fi
  fi

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME \
    JEV_IMAGE JEV_MODEL_ID JEV_EMBEDDING_DIM JEV_PORT JEV_THREADS \
    JEV_MEM_LIMIT JEV_MEMSWAP_LIMIT || return 1

  set_env_var "JEV_IMAGE" "$JEV_IMAGE" "${dir}/.env" || return 1

  cat > "${dir}/docker-compose.yml" <<'EOF'
services:
  jev_embeddings:
    image: ${JEV_IMAGE}
    container_name: jev_embeddings
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      HOSTNAME: 0.0.0.0
      MODEL_ID: ${JEV_MODEL_ID}
      EMBEDDING_DIM: ${JEV_EMBEDDING_DIM}
      PORT: "${JEV_PORT}"
      OMP_NUM_THREADS: ${JEV_THREADS}
    volumes:
      - ./models:/data
    networks:
      - internal-net
    mem_limit: ${JEV_MEM_LIMIT}
    memswap_limit: ${JEV_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:${JEV_PORT}/health >/dev/null"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 90s

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "JEV Embeddings" || return 1
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "jev" || true
    cleanup_stale_temp_files "$dir" || true
    if [[ -n "$old_model" && "$old_model" != "$JEV_MODEL_ID" && -d "${dir}/models" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      if prompt_yes_no \
        "JEV_MODEL_ID changed (${old_model} -> ${JEV_MODEL_ID}). Clear old cached model files in ${dir}/models?" \
        "Skip (default) to keep cached weights on disk."; then
        find "${dir}/models" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
        log_ok "Cleared old cached model files in ${dir}/models."
      fi
    fi
  fi
  wait_for_container_health "jev_embeddings" 120 || true
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    if ! _jev_container_is_healthy_or_running "jev_embeddings"; then
      log_warn "jev_embeddings is not running cleanly — inspect logs with: docker logs jev_embeddings --tail 50"
    fi
  fi
  return 0
}

run_block_jev_embeddings() {
  log_section "Phase 4 Block 2: JEV Local Embeddings"

  run_check_or_prompt_env \
    "ENABLE_JEV" \
    "JEV Local Embeddings ($(jev_dir))" \
    jev_check \
    jev_status \
    "Deploy JEV local embeddings engine on internal-net?" \
    "Skip if using external embeddings APIs." \
    jev_apply
}
