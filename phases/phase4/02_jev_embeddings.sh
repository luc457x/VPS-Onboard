#!/usr/bin/env bash
# Phase 4 Block 2: JEV Local Embeddings (/srv/data/jev)
# - Durable OpenAI-compatible /v1/embeddings service contract over internal-net ONLY
# - 100% .env-driven (zero hardcoded image, model ID, dimension, port, thread count, or memory limits)
# - Zero published host ports, zero Traefik labels, no CPU cap
# - Persistent ./models cache (excluded from Phase 5 R2 backups while docker-compose.yml is included)

jev_dir() {
  printf '%s/data/jev\n' "${SRV_ROOT:-/srv}"
}

jev_check() {
  local dir
  dir="$(jev_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'jev_embeddings' || return 1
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

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME \
    JEV_IMAGE JEV_MODEL_ID JEV_EMBEDDING_DIM JEV_PORT JEV_THREADS \
    JEV_MEM_LIMIT JEV_MEMSWAP_LIMIT || return 1

  cat > "${dir}/docker-compose.yml" <<'EOF'
services:
  jev_embeddings:
    image: ${JEV_IMAGE}
    container_name: jev_embeddings
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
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

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "JEV Embeddings" || return 1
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
