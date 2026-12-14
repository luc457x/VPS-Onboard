#!/usr/bin/env bash
# Phase 3 Block 3: Pi-hole DNS (/srv/infra/pihole)
# - Strict Tailscale IP Guard: validates TAILSCALE_IP against RFC 6598 CGNAT (100.64.0.0/10)
#   and aborts with error if missing/invalid — never binds DNS port 53 to 0.0.0.0.
# - Preconfigures Pi-hole v6 DNS hardening (DNSSEC, domainNeeded, bogusPriv, rate limits)
#   and Tailscale MagicDNS reverse-lookup forwarding (100.64.0.0/10 -> 100.100.100.100) so
#   tailnet clients appear by hostname for per-device Groups/rules.
# - Publishes Web UI exclusively via Traefik with tailscale-only@file & sec-headers@file.

pihole_dir() {
  printf '%s/infra/pihole\n' "${SRV_ROOT:-/srv}"
}

_pihole_expected_domain() {
  resolve_service_domain "${PIHOLE_DOMAIN:-}" "pihole"
}

_pihole_expected_cert_resolver() {
  local dom="$1"
  resolve_traefik_cert_resolver "$dom"
}

_pihole_expected_entrypoint() {
  local dom="$1"
  local dmode="${TRAEFIK_DOMAIN_MODE:-}"
  if [[ "${dmode,,}" == "tailscale" ]] || is_tailscale_dns_domain "$dom"; then
    printf 'pihole\n'
  else
    printf 'websecure\n'
  fi
}

_pihole_apex_split_dns_host() {
  [[ -n "${TRAEFIK_APEX_EXTERNAL_REDIRECT_URL:-}" ]] || return 1
  ! is_placeholder_domain "${BASE_DOMAIN:-}" || return 1
  ! is_tailscale_dns_domain "${BASE_DOMAIN:-}" || return 1
  printf '%s\n' "${BASE_DOMAIN%.}"
}

_pihole_expected_rev_servers() {
  local raw="${PIHOLE_REV_SERVERS:-}"
  if [[ "${raw,,}" == "none" ]]; then
    return 0
  fi
  if [[ -n "$raw" ]]; then
    printf '%s\n' "$raw"
    return 0
  fi

  local ts_fqdn="" ts_tailnet=""
  ts_fqdn="$(resolve_tailscale_dns_name 2>/dev/null || true)"
  if [[ -n "$ts_fqdn" && "$ts_fqdn" == *.*.*.* ]]; then
    ts_tailnet="${ts_fqdn#*.}"
    if is_tailscale_dns_domain "$ts_tailnet"; then
      printf 'true,100.64.0.0/10,100.100.100.100,%s\n' "$ts_tailnet"
      return 0
    fi
  fi
  printf 'true,100.64.0.0/10,100.100.100.100\n'
}

pihole_check() {
  local dir
  dir="$(pihole_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  grep -Fq 'FTLCONF_dns_listeningMode' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'FTLCONF_dns_dnssec' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'FTLCONF_dns_domainNeeded' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'FTLCONF_dns_bogusPriv' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'FTLCONF_dns_rateLimit_count' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'FTLCONF_dns_rateLimit_interval' "${dir}/docker-compose.yml" || return 1
  grep -Fq 'pihole-root-redirect' "${dir}/docker-compose.yml" || return 1
  ! grep -Eq '^[[:space:]]*-[[:space:]]*internal-net' "${dir}/docker-compose.yml" || return 1
  [[ -f "${dir}/.env" ]] || return 1

  local exp_dom="" exp_res="" exp_ep="" cur_dom="" cur_res="" cur_ep=""
  exp_dom="$(_pihole_expected_domain)"
  exp_res="$(_pihole_expected_cert_resolver "$exp_dom")"
  exp_ep="$(_pihole_expected_entrypoint "$exp_dom")"

  cur_dom="$(load_env_var "PIHOLE_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
  cur_res="$(load_env_var "TRAEFIK_CERT_RESOLVER" "${dir}/.env" 2>/dev/null || printf 'letsencrypt')"
  cur_ep="$(load_env_var "PIHOLE_TRAEFIK_ENTRYPOINT" "${dir}/.env" 2>/dev/null || printf 'websecure')"

  [[ "$cur_dom" == "$exp_dom" ]] || return 1
  [[ "$cur_res" == "$exp_res" ]] || return 1
  [[ "$cur_ep" == "$exp_ep" ]] || return 1

  local exp_split="" cur_split=""
  exp_split="$(_pihole_apex_split_dns_host 2>/dev/null || true)"
  cur_split="$(load_env_var "PIHOLE_APEX_SPLIT_HOST" "${dir}/.env" 2>/dev/null || true)"
  [[ "$cur_split" == "$exp_split" ]] || return 1
  if [[ -n "$exp_split" ]]; then
    grep -Fq 'FTLCONF_dns_hosts:' "${dir}/docker-compose.yml" || return 1
  fi

  local exp_rev="" cur_rev=""
  exp_rev="$(_pihole_expected_rev_servers 2>/dev/null || true)"
  cur_rev="$(load_env_var "PIHOLE_REV_SERVERS" "${dir}/.env" 2>/dev/null || true)"
  [[ "$cur_rev" == "$exp_rev" ]] || return 1
  if [[ -n "$exp_rev" ]]; then
    grep -Fq 'FTLCONF_dns_revServers:' "${dir}/docker-compose.yml" || return 1
  else
    ! grep -Fq 'FTLCONF_dns_revServers:' "${dir}/docker-compose.yml" || return 1
  fi

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'pihole' || return 1
  fi
  return 0
}

pihole_status() {
  local dir
  dir="$(pihole_dir)"
  if [[ -f "${dir}/docker-compose.yml" && -f "${dir}/.env" ]]; then
    local cur_dom="" exp_dom=""
    cur_dom="$(load_env_var "PIHOLE_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
    exp_dom="$(_pihole_expected_domain)"
    if [[ "$cur_dom" != "$exp_dom" ]]; then
      log_info "Pi-hole domain/TLS settings in ${dir}/.env need update ('${cur_dom:-unset}' -> '${exp_dom}')."
      return 0
    fi
  fi
  log_info "Pi-hole DNS stack is not yet deployed in ${dir}."
}

pihole_apply() {
  local ts_ip=""
  if ! ts_ip="$(resolve_tailscale_ip)"; then
    log_err "Pi-hole aborted: valid Tailscale CGNAT IPv4 (100.64.0.0/10) not found. Never binding DNS port 53 to 0.0.0.0."
    mark_apply_hard_error
    return 1
  fi

  local dir
  dir="$(pihole_dir)"
  mkdir -p "${dir}/etc-pihole" "${dir}/etc-dnsmasq.d" || return 1

  export TAILSCALE_IP="$ts_ip"
  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"
  export PIHOLE_IMAGE="${PIHOLE_IMAGE:-pihole/pihole:2026.11.0}"
  export PIHOLE_MEM_LIMIT="${PIHOLE_MEM_LIMIT:-384m}"
  export PIHOLE_SWAP_ADD="${PIHOLE_SWAP_ADD:-128m}"
  export PIHOLE_MEMSWAP_LIMIT
  PIHOLE_MEMSWAP_LIMIT="$(calc_memswap_limit "$PIHOLE_MEM_LIMIT" "$PIHOLE_SWAP_ADD")" || return 1

  export PIHOLE_DOMAIN
  PIHOLE_DOMAIN="$(_pihole_expected_domain)"
  export TRAEFIK_CERT_RESOLVER
  TRAEFIK_CERT_RESOLVER="$(_pihole_expected_cert_resolver "$PIHOLE_DOMAIN")"
  export PIHOLE_TRAEFIK_ENTRYPOINT
  PIHOLE_TRAEFIK_ENTRYPOINT="$(_pihole_expected_entrypoint "$PIHOLE_DOMAIN")"
  resolve_existing_or_generate_secret "PIHOLE_WEBPASSWORD" "${dir}/.env"
  export PIHOLE_UPSTREAM_DNS_1="${PIHOLE_UPSTREAM_DNS_1:-1.1.1.1}"
  export PIHOLE_UPSTREAM_DNS_2="${PIHOLE_UPSTREAM_DNS_2:-9.9.9.9}"
  export PIHOLE_DNSSEC="${PIHOLE_DNSSEC:-true}"
  export PIHOLE_DOMAIN_NEEDED="${PIHOLE_DOMAIN_NEEDED:-true}"
  export PIHOLE_BOGUS_PRIV="${PIHOLE_BOGUS_PRIV:-true}"
  export PIHOLE_RATE_LIMIT_COUNT="${PIHOLE_RATE_LIMIT_COUNT:-2000}"
  export PIHOLE_RATE_LIMIT_INTERVAL="${PIHOLE_RATE_LIMIT_INTERVAL:-60}"
  local resolved_rev_servers=""
  resolved_rev_servers="$(_pihole_expected_rev_servers 2>/dev/null || true)"
  export PIHOLE_APEX_SPLIT_HOST=""
  PIHOLE_APEX_SPLIT_HOST="$(_pihole_apex_split_dns_host 2>/dev/null || true)"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local in_val=""
    printf 'Pi-hole primary upstream DNS [%s]: ' "$PIHOLE_UPSTREAM_DNS_1"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export PIHOLE_UPSTREAM_DNS_1="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "PIHOLE_UPSTREAM_DNS_1" "$PIHOLE_UPSTREAM_DNS_1" "$ENV_FILE" || true
    fi
    printf 'Pi-hole secondary upstream DNS [%s]: ' "$PIHOLE_UPSTREAM_DNS_2"
    if IFS= read -r in_val && [[ -n "$in_val" ]]; then
      export PIHOLE_UPSTREAM_DNS_2="$in_val"
      [[ -f "${ENV_FILE:-}" ]] && set_env_var "PIHOLE_UPSTREAM_DNS_2" "$PIHOLE_UPSTREAM_DNS_2" "$ENV_FILE" || true
    fi
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/docker-compose.yml" "pihole" || true
    archive_config_file "${dir}/.env" "pihole" || true
  fi

  render_env_file "${dir}/.env" \
    TAILSCALE_IP VPS_TIMEZONE TRAEFIK_NET_NAME \
    PIHOLE_IMAGE PIHOLE_MEM_LIMIT PIHOLE_MEMSWAP_LIMIT \
    PIHOLE_DOMAIN TRAEFIK_CERT_RESOLVER PIHOLE_TRAEFIK_ENTRYPOINT \
    PIHOLE_WEBPASSWORD PIHOLE_UPSTREAM_DNS_1 PIHOLE_UPSTREAM_DNS_2 \
    PIHOLE_DNSSEC PIHOLE_DOMAIN_NEEDED PIHOLE_BOGUS_PRIV \
    PIHOLE_RATE_LIMIT_COUNT PIHOLE_RATE_LIMIT_INTERVAL \
    PIHOLE_APEX_SPLIT_HOST || return 1

  set_compose_env_var "TAILSCALE_IP" "$TAILSCALE_IP" "${dir}/.env" || return 1
  set_compose_env_var "PIHOLE_DOMAIN" "$PIHOLE_DOMAIN" "${dir}/.env" || return 1
  set_compose_env_var "TRAEFIK_CERT_RESOLVER" "$TRAEFIK_CERT_RESOLVER" "${dir}/.env" || return 1
  set_compose_env_var "PIHOLE_TRAEFIK_ENTRYPOINT" "$PIHOLE_TRAEFIK_ENTRYPOINT" "${dir}/.env" || return 1
  set_compose_env_var "PIHOLE_WEBPASSWORD" "$PIHOLE_WEBPASSWORD" "${dir}/.env" || return 1
  set_compose_env_var "PIHOLE_REV_SERVERS" "$resolved_rev_servers" "${dir}/.env" || return 1
  set_compose_env_var "PIHOLE_APEX_SPLIT_HOST" "$PIHOLE_APEX_SPLIT_HOST" "${dir}/.env" || return 1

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
      FTLCONF_webserver_api_password: ${PIHOLE_WEBPASSWORD}
      FTLCONF_dns_upstreams: "${PIHOLE_UPSTREAM_DNS_1};${PIHOLE_UPSTREAM_DNS_2}"
      FTLCONF_dns_listeningMode: ALL
      FTLCONF_dns_dnssec: "${PIHOLE_DNSSEC}"
      FTLCONF_dns_domainNeeded: "${PIHOLE_DOMAIN_NEEDED}"
      FTLCONF_dns_bogusPriv: "${PIHOLE_BOGUS_PRIV}"
      FTLCONF_dns_rateLimit_count: "${PIHOLE_RATE_LIMIT_COUNT}"
      FTLCONF_dns_rateLimit_interval: "${PIHOLE_RATE_LIMIT_INTERVAL}"
EOF
  if [[ -n "$resolved_rev_servers" ]]; then
    printf '      FTLCONF_dns_revServers: "${PIHOLE_REV_SERVERS}"\n' >> "${dir}/docker-compose.yml"
  fi
  if [[ -n "$PIHOLE_APEX_SPLIT_HOST" ]]; then
    printf '      FTLCONF_dns_hosts: "${TAILSCALE_IP} ${PIHOLE_APEX_SPLIT_HOST}"\n' >> "${dir}/docker-compose.yml"
  fi
  cat >> "${dir}/docker-compose.yml" <<'EOF'
    volumes:
      - ./etc-pihole:/etc/pihole
      - ./etc-dnsmasq.d:/etc/dnsmasq.d
    networks:
      - traefik-net
    mem_limit: ${PIHOLE_MEM_LIMIT}
    memswap_limit: ${PIHOLE_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.regex=^(https?://[^/]+)/?$"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.replacement=$${1}/admin/"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.permanent=false"
      - "traefik.http.routers.pihole.rule=Host(`${PIHOLE_DOMAIN}`)"
      - "traefik.http.routers.pihole.entrypoints=${PIHOLE_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.pihole.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.pihole.middlewares=tailscale-only@file,sec-headers@file,pihole-root-redirect@docker"
      - "traefik.http.services.pihole.loadbalancer.server.port=80"

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
EOF
  chmod 644 "${dir}/docker-compose.yml"

  compose_up_stack "$dir" "Pi-hole DNS" || return 1
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "pihole" || true
    cleanup_stale_temp_files "$dir" || true
  fi
  if [[ "$PIHOLE_TRAEFIK_ENTRYPOINT" == "pihole" ]]; then
    log_info "Pi-hole Web UI (Tailscale-only): https://${PIHOLE_DOMAIN}:8443/ (redirects to /admin/)"
  else
    log_info "Pi-hole Web UI (Tailscale-only): https://${PIHOLE_DOMAIN}/ (redirects to /admin/)"
  fi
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
