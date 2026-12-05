#!/usr/bin/env bash
# Phase 2.5 / Block 3: Non-destructive Traefik Hardening & Optional DNS-01 ACME
# - Deploys /srv/traefik/dynamic/middlewares.yml (tailscale-only@file + sec-headers@file)
# - If TRAEFIK_ACME_MODE=dns01 and traefik.yml is managed by VPS-Onboard, backs up to
#   traefik.yml.bak and switches httpChallenge to Cloudflare dnsChallenge.
# - Leaves externally managed traefik.yml untouched.

traefik_hardening_check() {
  local mw_file="${TRAEFIK_DIR}/dynamic/middlewares.yml"
  [[ -f "$mw_file" ]] || return 1
  grep -Fq 'tailscale-only:' "$mw_file" || return 1
  grep -Fq '100.64.0.0/10' "$mw_file" || return 1
  grep -Fq 'sec-headers:' "$mw_file" || return 1

  if [[ "${TRAEFIK_ACME_MODE:-http01}" == "dns01" ]]; then
    local static_cfg="${TRAEFIK_DIR}/conf/traefik.yml"
    if [[ -f "$static_cfg" ]] && grep -Eq '^# Base Traefik v3 static configuration|^# Managed by VPS-Onboard' "$static_cfg"; then
      grep -Fq 'dnsChallenge:' "$static_cfg" || return 1
    fi
  fi
  return 0
}

traefik_hardening_status() {
  log_info "Traefik dynamic hardening middlewares (${TRAEFIK_DIR}/dynamic/middlewares.yml) not yet deployed."
}

traefik_hardening_apply() {
  mkdir -p "${TRAEFIK_DIR}/dynamic" || return 1
  local mw_file="${TRAEFIK_DIR}/dynamic/middlewares.yml"

  cat > "$mw_file" <<'EOF'
# Managed by VPS-Onboard — Traefik dynamic security middlewares
http:
  middlewares:
    tailscale-only:
      ipAllowList:
        sourceRange:
          - "100.64.0.0/10"
          - "127.0.0.1/32"

    sec-headers:
      headers:
        stsSeconds: 31536000
        stsIncludeSubdomains: true
        stsPreload: true
        forceSTSHeader: true
        frameDeny: true
        contentTypeNosniff: true
        referrerPolicy: "strict-origin-when-cross-origin"
EOF
  chmod 644 "$mw_file"

  if [[ "${TRAEFIK_ACME_MODE:-http01}" == "dns01" ]]; then
    local static_cfg="${TRAEFIK_DIR}/conf/traefik.yml"
    if [[ -f "$static_cfg" ]]; then
      if grep -Eq '^# Base Traefik v3 static configuration|^# Managed by VPS-Onboard' "$static_cfg"; then
        cp -a "$static_cfg" "${static_cfg}.bak" || return 1
        local traefik_net="${TRAEFIK_NET_NAME:-traefik-net}"
        cat > "$static_cfg" <<EOF
# Managed by VPS-Onboard — Traefik v3 static configuration (DNS-01 Cloudflare)
api:
  dashboard: true
  insecure: false

entryPoints:
  web:
    address: ":80"
    http:
      redirections:
        entryPoint:
          to: websecure
          scheme: https
  websecure:
    address: ":443"
  metrics:
    address: ":8082"

metrics:
  prometheus:
    entryPoint: metrics
    addEntryPointsLabels: true
    addServicesLabels: true

providers:
  docker:
    exposedByDefault: false
    network: ${traefik_net}
  file:
    directory: /etc/traefik/dynamic
    watch: true

certificatesResolvers:
  letsencrypt:
    acme:
      storage: /acme/acme.json
      dnsChallenge:
        provider: cloudflare
        resolvers:
          - "1.1.1.1:53"
          - "1.0.0.1:53"
EOF
        chmod 644 "$static_cfg"
      else
        log_warn "External/custom ${static_cfg} detected — leaving static config untouched for DNS-01."
      fi
    fi

    if [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
      set_env_var "CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN}" "$TRAEFIK_ENV_FILE" || return 1
    elif [[ -f "$TRAEFIK_ENV_FILE" ]] && ! grep -Eq '^[[:space:]]*CF_DNS_API_TOKEN=' "$TRAEFIK_ENV_FILE"; then
      set_env_var "CF_DNS_API_TOKEN" "" "$TRAEFIK_ENV_FILE" || return 1
    fi
  fi

  return 0
}

run_block_traefik_hardening() {
  log_section "Phase 2.5: Traefik Hardening & Middleware"

  if [[ ! -d "$TRAEFIK_DIR" ]]; then
    log_skip "Traefik hardening — ${TRAEFIK_DIR} does not exist yet."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  run_check_or_prompt_env \
    "ENABLE_TRAEFIK_HARDENING" \
    "Traefik dynamic middlewares (${TRAEFIK_DIR}/dynamic/middlewares.yml)" \
    traefik_hardening_check \
    traefik_hardening_status \
    "Deploy Traefik hardening middlewares (tailscale-only@file, sec-headers@file) in ${TRAEFIK_DIR}?" \
    "Skip if you manage Traefik dynamic middlewares externally." \
    traefik_hardening_apply
}
