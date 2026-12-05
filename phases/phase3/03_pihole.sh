#!/usr/bin/env bash
# Phase 3 Block 3: Pi-hole DNS (/srv/infra/pihole)
# - Strict Tailscale IP Guard: validates TAILSCALE_IP against RFC 6598 CGNAT (100.64.0.0/10)
#   and aborts with error if missing/invalid — never binds DNS port 53 to 0.0.0.0.
# - Publishes Web UI exclusively via Traefik with tailscale-only@file & sec-headers@file.

pihole_dir() {
  printf '%s/infra/pihole\n' "${SRV_ROOT:-/srv}"
}

pihole_check() {
  local dir
  dir="$(pihole_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'pihole' || return 1
  fi
  return 0
}

pihole_status() {
  local dir
  dir="$(pihole_dir)"
  log_info "Pi-hole DNS stack is not yet deployed in ${dir}."
}

pihole_apply() {
  local ts_ip=""
  if ! ts_ip="$(resolve_tailscale_ip)"; then
    log_err "Pi-hole aborted: valid Tailscale CGNAT IPv4 (100.64.0.0/10) not found. Never binding DNS port 53 to 0.0.0.0."
    COUNT_ERR=$((COUNT_ERR + 1))
    return 1
  fi

  local dir
  dir="$(pihole_dir)"
  mkdir -p "${dir}/etc-pihole" "${dir}/etc-dnsmasq.d" || return 1

  export TAILSCALE_IP="$ts_ip"
  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export PIHOLE_IMAGE="${PIHOLE_IMAGE:-pihole/pihole:latest}"
  export PIHOLE_MEM_LIMIT="${PIHOLE_MEM_LIMIT:-384m}"
  export PIHOLE_SWAP_ADD="${PIHOLE_SWAP_ADD:-128m}"
  export PIHOLE_MEMSWAP_LIMIT
  PIHOLE_MEMSWAP_LIMIT="$(calc_memswap_limit "$PIHOLE_MEM_LIMIT" "$PIHOLE_SWAP_ADD")" || return 1

  export PIHOLE_DOMAIN="${PIHOLE_DOMAIN:-pihole.${BASE_DOMAIN:-example.com}}"
  export PIHOLE_WEBPASSWORD="${PIHOLE_WEBPASSWORD:-$(generate_secret_hex24)}"
  export PIHOLE_UPSTREAM_DNS_1="${PIHOLE_UPSTREAM_DNS_1:-1.1.1.1}"
  export PIHOLE_UPSTREAM_DNS_2="${PIHOLE_UPSTREAM_DNS_2:-9.9.9.9}"

  render_env_file "${dir}/.env" \
    TAILSCALE_IP VPS_TIMEZONE TRAEFIK_NET_NAME INTERNAL_NET_NAME \
    PIHOLE_IMAGE PIHOLE_MEM_LIMIT PIHOLE_MEMSWAP_LIMIT \
    PIHOLE_DOMAIN PIHOLE_WEBPASSWORD PIHOLE_UPSTREAM_DNS_1 PIHOLE_UPSTREAM_DNS_2 || return 1

  cat > "${dir}/docker-compose.yml" <<'EOF'
services:
  pihole:
    image: ${PIHOLE_IMAGE}
    container_name: pihole
    restart: unless-stopped
    ports:
      - "${TAILSCALE_IP}:53:53/tcp"
      - "${TAILSCALE_IP}:53:53/udp"
    environment:
      TZ: ${VPS_TIMEZONE}
      WEBPASSWORD: ${PIHOLE_WEBPASSWORD}
      PIHOLE_DNS_: "${PIHOLE_UPSTREAM_DNS_1};${PIHOLE_UPSTREAM_DNS_2}"
      DNSMASQ_LISTENING: all
    volumes:
      - ./etc-pihole:/etc/pihole
      - ./etc-dnsmasq.d:/etc/dnsmasq.d
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${PIHOLE_MEM_LIMIT}
    memswap_limit: ${PIHOLE_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.pihole.rule=Host(`${PIHOLE_DOMAIN}`)"
      - "traefik.http.routers.pihole.entrypoints=websecure"
      - "traefik.http.routers.pihole.tls.certresolver=letsencrypt"
      - "traefik.http.routers.pihole.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.pihole.loadbalancer.server.port=80"

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "Pi-hole DNS" || return 1
  return 0
}

run_block_pihole() {
  log_section "Phase 3 Block 3: Pi-hole DNS"

  run_check_or_prompt_env \
    "ENABLE_PIHOLE" \
    "Pi-hole DNS ($(pihole_dir))" \
    pihole_check \
    pihole_status \
    "Deploy Pi-hole DNS bound strictly to Tailscale IP port 53?" \
    "Skip if DNS is managed externally." \
    pihole_apply
}
