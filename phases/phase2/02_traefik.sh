#!/usr/bin/env bash
# Block 6 / Phase 2 (Block 4): Traefik ("Do Not Touch If Already Configured")
# - Multi-signal detection: container (running/stopped), systemd unit, config files/dirs,
#   or active listeners on ports 80/443 (`ss -tulpn`).
# - If detected, prints `[OK] Traefik already detected — leaving existing configuration untouched.`
# - If not detected, prompts [y/N] to scaffold standalone Traefik v3 in /srv/traefik
#   (`conf/traefik.yml`, `dynamic/`, `acme/acme.json` chmod 600, `.env` chmod 600, `docker-compose.yml`),
#   asks for custom domain vs. auto-fetched Tailscale MagicDNS + valid HTTPS cert mode
#   (Cloudflare DNS-01, HTTP-01, or native Tailscale TLS), then prompts [y/N] before running `docker compose up -d`.

TRAEFIK_DIR="${TRAEFIK_DIR:-/srv/traefik}"
TRAEFIK_ENV_FILE="${TRAEFIK_ENV_FILE:-${TRAEFIK_DIR}/.env}"
TRAEFIK_SKIP_DEFAULT_PATHS="${TRAEFIK_SKIP_DEFAULT_PATHS:-0}"
TRAEFIK_DETECTED_REASON=""

_traefik_persist_master_var() {
  local key="$1"
  local value="$2"
  printf -v "$key" '%s' "$value"
  export "$key"
  if [[ "$DRY_RUN" != "1" && -f "${ENV_FILE:-}" ]]; then
    set_env_var "$key" "$value" "$ENV_FILE" || true
  fi
}

traefik_effective_acme_mode() {
  local mode="${TRAEFIK_ACME_MODE:-}"
  mode="${mode,,}"
  case "$mode" in
    dns01|http01|tailscale)
      printf '%s\n' "$mode"
      return 0
      ;;
  esac

  local dmode="${TRAEFIK_DOMAIN_MODE:-}"
  dmode="${dmode,,}"
  if [[ "$dmode" == "tailscale" ]] || is_tailscale_dns_domain "${BASE_DOMAIN:-}"; then
    printf 'tailscale\n'
  else
    printf 'http01\n'
  fi
}

traefik_is_tailscale_mode() {
  local dmode="${TRAEFIK_DOMAIN_MODE:-}"
  dmode="${dmode,,}"
  local amode=""
  amode="$(traefik_effective_acme_mode)"
  [[ "$dmode" == "tailscale" || "$amode" == "tailscale" ]] || is_tailscale_dns_domain "${BASE_DOMAIN:-}"
}

traefik_configure_domain_and_tls() {
  local domain_mode="${TRAEFIK_DOMAIN_MODE:-ask}"
  domain_mode="${domain_mode,,}"

  if [[ -z "$domain_mode" || "$domain_mode" == "ask" ]]; then
    if ! is_placeholder_domain "${BASE_DOMAIN:-}"; then
      if is_tailscale_dns_domain "$BASE_DOMAIN"; then
        domain_mode="tailscale"
      else
        domain_mode="custom"
      fi
    elif is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      local detected_ts_dns=""
      detected_ts_dns="$(resolve_tailscale_dns_name 2>/dev/null || true)"
      local ts_option="Tailscale MagicDNS hostname (auto-fetch from tailscale)"
      if [[ -n "$detected_ts_dns" ]]; then
        ts_option="Tailscale MagicDNS hostname (auto-fetched: ${detected_ts_dns})"
      fi

      local choice=""
      choice="$(prompt_choice \
        "Select domain mode for Traefik and internal web UIs (Traefik, Pi-hole, Windmill, OpenBot):
  1) Custom domain I own (e.g. mydomain.com -> pihole.mydomain.com, windmill.mydomain.com)
  2) ${ts_option}
  3) Skip (keep current .env domain settings)" \
        "Choose domain mode [1/2/3]" \
        "Custom domain supports Cloudflare DNS-01 valid HTTPS certs; Tailscale MagicDNS uses native Tailscale HTTPS certs.")"
      choice="${choice,,}"
      case "$choice" in
        1|custom) domain_mode="custom" ;;
        2|tailscale) domain_mode="tailscale" ;;
        *) domain_mode="skip" ;;
      esac
    else
      domain_mode="skip"
    fi
  fi

  case "$domain_mode" in
    custom)
      local base="${BASE_DOMAIN:-}"
      if is_placeholder_domain "$base"; then
        if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
          log_err "BASE_DOMAIN is unset or still placeholder 'example.com' in custom domain mode."
          return 1
        fi
        local input=""
        printf 'Enter your root domain (e.g. mydomain.com): ' >&2
        if ! IFS= read -r input; then
          printf '\n' >&2
          return 1
        fi
        input="${input#"${input%%[![:space:]]*}"}"
        input="${input%"${input##*[![:space:]]}"}"
        input="${input#https://}"
        input="${input#http://}"
        input="${input%%/*}"
        input="${input%.}"
        if ! is_valid_domain "$input" || is_placeholder_domain "$input"; then
          log_err "Invalid custom domain '${input}' (must be a valid RFC 1123 domain you own, not example.com)."
          return 1
        fi
        base="$input"
      fi

      _traefik_persist_master_var "TRAEFIK_DOMAIN_MODE" "custom"
      _traefik_persist_master_var "BASE_DOMAIN" "$base"

      local pair="" var="" prefix=""
      for pair in \
        "TRAEFIK_DASHBOARD_DOMAIN:traefik" \
        "PIHOLE_DOMAIN:pihole" \
        "WINDMILL_DOMAIN:windmill" \
        "OPENBOT_DOMAIN:openbot"; do
        var="${pair%%:*}"
        prefix="${pair#*:}"
        if is_placeholder_domain "${!var:-}"; then
          _traefik_persist_master_var "$var" "${prefix}.${base}"
        fi
      done

      local acme_email="${TRAEFIK_ACME_EMAIL:-}"
      if [[ -z "$acme_email" || "$acme_email" == "admin@example.com" ]]; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          TRAEFIK_ACME_EMAIL=""
          acme_email="$(prompt_value_or_env TRAEFIK_ACME_EMAIL "Let's Encrypt ACME email (for TLS certificate notices)" "")"
          acme_email="${acme_email#"${acme_email%%[![:space:]]*}"}"
          acme_email="${acme_email%"${acme_email##*[![:space:]]}"}"
          if [[ -n "$acme_email" ]]; then
            _traefik_persist_master_var "TRAEFIK_ACME_EMAIL" "$acme_email"
          fi
        fi
      fi

      local acme_mode="${TRAEFIK_ACME_MODE:-ask}"
      acme_mode="${acme_mode,,}"
      if [[ -z "$acme_mode" || "$acme_mode" == "ask" || "$acme_mode" == "tailscale" ]]; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          local tls_choice=""
          tls_choice="$(prompt_choice \
            "Select HTTPS certificate (ACME) mode for *.${base}:
  1) Cloudflare DNS-01 (Recommended — valid trusted HTTPS certs for Tailscale-only subdomains)
  2) Standard HTTP-01 (requires public DNS A records pointing to this VPS on port 80)" \
            "Choose ACME mode [1/2]" \
            "DNS-01 lets Let's Encrypt issue valid certs even when A records point to private Tailscale IPs.")"
          tls_choice="${tls_choice,,}"
          case "$tls_choice" in
            1|dns01|dns-01|cloudflare) acme_mode="dns01" ;;
            *) acme_mode="http01" ;;
          esac
        else
          acme_mode="http01"
        fi
      fi

      _traefik_persist_master_var "TRAEFIK_ACME_MODE" "$acme_mode"
      _traefik_persist_master_var "TRAEFIK_CERT_RESOLVER" "letsencrypt"

      if [[ "$acme_mode" == "dns01" ]]; then
        if [[ -z "${CF_DNS_API_TOKEN:-}" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          local cf_token=""
          cf_token="$(prompt_secret_or_env CF_DNS_API_TOKEN "Cloudflare DNS API Token (Zone:DNS:Edit)" "")"
          if [[ -n "$cf_token" ]]; then
            _traefik_persist_master_var "CF_DNS_API_TOKEN" "$cf_token"
          fi
        fi
        local ts_ip_hint=""
        ts_ip_hint="$(resolve_tailscale_ip 2>/dev/null || printf '<VPS_TAILSCALE_IP>')"
        log_info "Cloudflare DNS-01 enabled: point A records for traefik.${base}, pihole.${base}, windmill.${base} to ${ts_ip_hint} for Tailscale-only access with valid HTTPS certs."
      else
        log_info "HTTP-01 enabled: note that Tailscale-only A records require DNS-01 for valid Let's Encrypt certs (switch anytime via --only traefik-hardening)."
      fi
      ;;

    tailscale)
      local ts_dns=""
      if is_tailscale_dns_domain "${BASE_DOMAIN:-}"; then
        ts_dns="${BASE_DOMAIN%.}"
      else
        ts_dns="$(resolve_tailscale_dns_name 2>/dev/null || true)"
      fi

      if [[ -z "$ts_dns" ]]; then
        log_err "Could not fetch Tailscale MagicDNS hostname from 'tailscale status --json'. Ensure Tailscale is connected and MagicDNS is enabled."
        return 1
      fi

      _traefik_persist_master_var "TRAEFIK_DOMAIN_MODE" "tailscale"
      _traefik_persist_master_var "BASE_DOMAIN" "$ts_dns"
      _traefik_persist_master_var "TRAEFIK_ACME_MODE" "tailscale"
      _traefik_persist_master_var "TRAEFIK_CERT_RESOLVER" "tailscale"

      local var=""
      for var in TRAEFIK_DASHBOARD_DOMAIN PIHOLE_DOMAIN WINDMILL_DOMAIN OPENBOT_DOMAIN; do
        if is_placeholder_domain "${!var:-}"; then
          _traefik_persist_master_var "$var" "$ts_dns"
        fi
      done

      log_ok "Using Tailscale MagicDNS hostname: ${ts_dns} (native Tailscale HTTPS certificates)."
      log_info "Ensure 'HTTPS Certificates' is enabled in Tailscale Admin Console (DNS -> HTTPS Certificates)."
      log_info "Tailscale Web UI URLs: Windmill=https://${ts_dns}/  Pi-hole=https://${ts_dns}:8443/admin  Traefik=https://${ts_dns}:8444/dashboard/"
      ;;

    skip|*)
      export TRAEFIK_CERT_RESOLVER="$(resolve_traefik_cert_resolver "${BASE_DOMAIN:-}")"
      ;;
  esac

  return 0
}

ensure_traefik_env_file() {
  local target="${1:-$TRAEFIK_ENV_FILE}"
  local parent_dir
  parent_dir="$(dirname "$target")"
  mkdir -p "$parent_dir" || return 1

  local acme_mode=""
  acme_mode="$(traefik_effective_acme_mode)"

  local acme_email=""
  if [[ -n "${TRAEFIK_ACME_EMAIL:-}" && "${TRAEFIK_ACME_EMAIL}" != "admin@example.com" ]]; then
    acme_email="${TRAEFIK_ACME_EMAIL}"
  fi

  local dashboard_domain=""
  dashboard_domain="$(resolve_service_domain "${TRAEFIK_DASHBOARD_DOMAIN:-}" "traefik")"
  local cert_resolver=""
  cert_resolver="$(resolve_traefik_cert_resolver "$dashboard_domain")"
  local dashboard_ep="websecure"
  if traefik_is_tailscale_mode; then
    dashboard_ep="traefik-ui"
  fi

  local ts_ip=""
  if traefik_is_tailscale_mode; then
    ts_ip="$(resolve_tailscale_ip 2>/dev/null || true)"
  fi

  if [[ ! -f "$target" ]]; then
    cat > "$target" <<EOF
# Traefik environment variables (keep permissions at 600).
# Set ACME_EMAIL before requesting Let's Encrypt certificates (not needed in tailscale mode).
ACME_EMAIL=${acme_email}
TRAEFIK_DASHBOARD_DOMAIN=${dashboard_domain}
TRAEFIK_CERT_RESOLVER=${cert_resolver}
TRAEFIK_DASHBOARD_ENTRYPOINT=${dashboard_ep}
EOF
    if [[ "$acme_mode" == "dns01" ]]; then
      printf 'CF_DNS_API_TOKEN=%s\n' "${CF_DNS_API_TOKEN:-}" >> "$target"
    fi
    if [[ -n "$ts_ip" ]]; then
      printf 'TAILSCALE_IP=%s\n' "$ts_ip" >> "$target"
    fi
    chmod 600 "$target" || return 1
    log_ok "Created Traefik env file at $target (chmod 600)."
    return 0
  fi

  local perms=""
  perms="$(stat -c '%a' "$target" 2>/dev/null || true)"
  if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
    log_warn "Existing Traefik env file $target has permissions $perms (recommended: 600)."
  fi

  if [[ -n "$acme_email" ]]; then
    set_env_var "ACME_EMAIL" "$acme_email" "$target" || return 1
  fi
  if [[ -n "$dashboard_domain" ]]; then
    set_env_var "TRAEFIK_DASHBOARD_DOMAIN" "$dashboard_domain" "$target" || return 1
  fi
  set_env_var "TRAEFIK_CERT_RESOLVER" "$cert_resolver" "$target" || return 1
  set_env_var "TRAEFIK_DASHBOARD_ENTRYPOINT" "$dashboard_ep" "$target" || return 1

  if [[ "$acme_mode" == "dns01" ]]; then
    if [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
      set_env_var "CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN}" "$target" || return 1
    elif ! grep -Eq '^[[:space:]]*CF_DNS_API_TOKEN=' "$target"; then
      set_env_var "CF_DNS_API_TOKEN" "" "$target" || return 1
    fi
  fi
  if [[ -n "$ts_ip" ]]; then
    set_env_var "TAILSCALE_IP" "$ts_ip" "$target" || return 1
  fi
  return 0
}

traefik_write_static_config() {
  local static_cfg="$1"
  local traefik_net="${TRAEFIK_NET_NAME:-traefik-net}"
  local acme_mode=""
  acme_mode="$(traefik_effective_acme_mode)"

  local acme_email=""
  if [[ -n "${TRAEFIK_ACME_EMAIL:-}" && "${TRAEFIK_ACME_EMAIL}" != "admin@example.com" ]]; then
    acme_email="${TRAEFIK_ACME_EMAIL}"
  elif [[ -f "$TRAEFIK_ENV_FILE" ]]; then
    acme_email="$(load_env_var "ACME_EMAIL" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
  fi

  mkdir -p "$(dirname "$static_cfg")" || return 1

  cat > "$static_cfg" <<EOF
# Managed by VPS-Onboard — Traefik v3 static configuration (${acme_mode})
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
EOF

  if traefik_is_tailscale_mode; then
    cat >> "$static_cfg" <<'EOF'
  pihole:
    address: ":8443"
  traefik-ui:
    address: ":8444"
  openbot:
    address: ":8445"
EOF
  fi

  cat >> "$static_cfg" <<EOF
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
EOF

  case "$acme_mode" in
    tailscale)
      cat >> "$static_cfg" <<'EOF'
  tailscale:
    tailscale: {}
EOF
      ;;
    dns01)
      cat >> "$static_cfg" <<'EOF'
  letsencrypt:
    acme:
EOF
      if [[ -n "$acme_email" ]]; then
        printf '      email: "%s"\n' "$acme_email" >> "$static_cfg"
      fi
      cat >> "$static_cfg" <<'EOF'
      storage: /acme/acme.json
      dnsChallenge:
        provider: cloudflare
        resolvers:
          - "1.1.1.1:53"
          - "1.0.0.1:53"
EOF
      ;;
    *)
      cat >> "$static_cfg" <<'EOF'
  letsencrypt:
    acme:
EOF
      if [[ -n "$acme_email" ]]; then
        printf '      email: "%s"\n' "$acme_email" >> "$static_cfg"
      fi
      cat >> "$static_cfg" <<'EOF'
      storage: /acme/acme.json
      httpChallenge:
        entryPoint: web
EOF
      ;;
  esac

  chmod 644 "$static_cfg" || return 1
}

traefik_write_compose_file() {
  local compose_file="$1"
  local traefik_image="${TRAEFIK_IMAGE:-traefik:v3.6}"
  local traefik_net="${TRAEFIK_NET_NAME:-traefik-net}"
  local internal_net="${INTERNAL_NET_NAME:-internal-net}"
  local traefik_mem="${TRAEFIK_MEM_LIMIT:-256m}"
  local traefik_swap="${TRAEFIK_SWAP_ADD:-256m}"
  local traefik_memswap=""
  traefik_memswap="$(calc_memswap_limit "$traefik_mem" "$traefik_swap" 2>/dev/null || printf '512m')"
  local traefik_tz="${VPS_TIMEZONE:-UTC}"

  local ts_mode=0
  local ts_bind_ref=""
  if traefik_is_tailscale_mode; then
    ts_mode=1
    if resolve_tailscale_ip >/dev/null 2>&1; then
      ts_bind_ref="\${TAILSCALE_IP}"
    else
      log_warn "Tailscale IPv4 not resolved; binding Tailscale HTTPS entrypoints (8443/8444/8445) to 127.0.0.1."
      ts_bind_ref="127.0.0.1"
    fi
  fi

  cat > "$compose_file" <<EOF
# Managed by VPS-Onboard — Traefik v3 Compose
services:
  traefik:
    image: ${traefik_image}
    container_name: traefik
    restart: unless-stopped
    env_file:
      - .env
    environment:
      TZ: ${traefik_tz}
    ports:
      - "80:80"
      - "443:443"
EOF

  if [[ "$ts_mode" -eq 1 ]]; then
    cat >> "$compose_file" <<EOF
      - "${ts_bind_ref}:8443:8443"
      - "${ts_bind_ref}:8444:8444"
      - "${ts_bind_ref}:8445:8445"
EOF
  fi

  cat >> "$compose_file" <<'EOF'
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./conf/traefik.yml:/etc/traefik/traefik.yml:ro
      - ./dynamic:/etc/traefik/dynamic:ro
      - ./acme/acme.json:/acme/acme.json
EOF

  if [[ "$ts_mode" -eq 1 ]]; then
    cat >> "$compose_file" <<'EOF'
      - /var/run/tailscale:/var/run/tailscale:ro
EOF
  fi

  cat >> "$compose_file" <<EOF
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${traefik_mem}
    memswap_limit: ${traefik_memswap}
EOF

  local dashboard_domain=""
  dashboard_domain="$(resolve_service_domain "${TRAEFIK_DASHBOARD_DOMAIN:-}" "traefik")"
  if [[ -n "$dashboard_domain" ]]; then
    cat >> "$compose_file" <<EOF
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${traefik_net}"
EOF
    cat >> "$compose_file" <<'EOF'
      - "traefik.http.routers.traefik-dashboard.rule=Host(`${TRAEFIK_DASHBOARD_DOMAIN}`)"
      - "traefik.http.routers.traefik-dashboard.entrypoints=${TRAEFIK_DASHBOARD_ENTRYPOINT:-websecure}"
      - "traefik.http.routers.traefik-dashboard.tls.certresolver=${TRAEFIK_CERT_RESOLVER:-letsencrypt}"
      - "traefik.http.routers.traefik-dashboard.service=api@internal"
      - "traefik.http.routers.traefik-dashboard.middlewares=tailscale-only@file,sec-headers@file"
EOF
  fi

  cat >> "$compose_file" <<EOF

networks:
  traefik-net:
    external: true
    name: ${traefik_net}
  internal-net:
    external: true
    name: ${internal_net}
EOF
  chmod 644 "$compose_file" || return 1
}

traefik_detect() {
  TRAEFIK_DETECTED_REASON=""

  # 1. Running or stopped Traefik container
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    local match=""
    match="$(docker ps -a --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -i 'traefik' | head -n 1 || true)"
    if [[ -n "$match" ]]; then
      TRAEFIK_DETECTED_REASON="Docker container ($match)"
      return 0
    fi
  fi

  # 2. Systemd traefik.service
  if has_systemd; then
    if systemctl is-active --quiet traefik 2>/dev/null \
      || systemctl is-enabled --quiet traefik 2>/dev/null \
      || systemctl list-unit-files traefik.service 2>/dev/null | grep -q '^traefik\.service'; then
      TRAEFIK_DETECTED_REASON="systemd unit (traefik.service)"
      return 0
    fi
  fi

  # 3. Existing Traefik directories or Compose/config files
  local search_dirs=("$TRAEFIK_DIR")
  if [[ "$TRAEFIK_SKIP_DEFAULT_PATHS" != "1" ]]; then
    search_dirs+=("/srv/traefik" "/srv/infra/traefik")
  fi

  local dir candidate
  for dir in "${search_dirs[@]}"; do
    for candidate in \
      "${dir}/docker-compose.yml" \
      "${dir}/compose.yml" \
      "${dir}/compose.yaml" \
      "${dir}/conf/traefik.yml" \
      "${dir}/conf/traefik.yaml" \
      "${dir}/traefik.yml" \
      "${dir}/traefik.yaml" \
      "${dir}/traefik.toml"; do
      if [[ -f "$candidate" ]]; then
        TRAEFIK_DETECTED_REASON="existing config ($candidate)"
        return 0
      fi
    done
  done

  for candidate in /etc/traefik/traefik.yml /etc/traefik/traefik.yaml /etc/traefik/traefik.toml; do
    if [[ -f "$candidate" ]]; then
      TRAEFIK_DETECTED_REASON="existing config ($candidate)"
      return 0
    fi
  done

  # 4. Active listeners on ports 80 or 443
  if cmd_exists ss; then
    local port_match=""
    port_match="$(ss -tulpn 2>/dev/null | grep -E ':(80|443)\b' | head -n 1 || true)"
    if [[ -n "$port_match" ]]; then
      TRAEFIK_DETECTED_REASON="active listener on port 80/443 ($port_match)"
      return 0
    fi
  fi

  return 1
}

traefik_show_status() {
  log_info "No existing Traefik container, systemd unit, config, or port 80/443 listener detected."
}

traefik_apply() {
  traefik_configure_domain_and_tls || return 1

  mkdir -p "${TRAEFIK_DIR}/conf" "${TRAEFIK_DIR}/dynamic" "${TRAEFIK_DIR}/acme" || return 1

  if [[ ! -f "${TRAEFIK_DIR}/acme/acme.json" ]]; then
    : > "${TRAEFIK_DIR}/acme/acme.json" || return 1
    chmod 600 "${TRAEFIK_DIR}/acme/acme.json" || return 1
  fi

  ensure_traefik_env_file "$TRAEFIK_ENV_FILE" || return 1
  traefik_write_static_config "${TRAEFIK_DIR}/conf/traefik.yml" || return 1
  traefik_write_compose_file "${TRAEFIK_DIR}/docker-compose.yml" || return 1

  log_info "Traefik v3 base scaffold created in ${TRAEFIK_DIR}."

  local acme_mode=""
  acme_mode="$(traefik_effective_acme_mode)"
  if [[ "$acme_mode" != "tailscale" ]]; then
    local acme_email=""
    acme_email="$(load_env_var "ACME_EMAIL" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
    if [[ -z "$acme_email" ]]; then
      log_warn "ACME_EMAIL is currently empty in ${TRAEFIK_ENV_FILE}. Set it before requesting Let's Encrypt certificates."
    fi
  fi

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    if prompt_yes_no \
      "Start Traefik now with 'docker compose -f ${TRAEFIK_DIR}/docker-compose.yml up -d'?" \
      "Skip so you can review ${TRAEFIK_ENV_FILE} and ${TRAEFIK_DIR}/conf/traefik.yml first."; then
      docker compose -f "${TRAEFIK_DIR}/docker-compose.yml" up -d || return 1
      log_ok "Traefik started."
    else
      log_skip "Traefik startup deferred. Start later with: docker compose -f ${TRAEFIK_DIR}/docker-compose.yml up -d"
    fi
  else
    log_info "Start Traefik later (once Docker is running) with: docker compose -f ${TRAEFIK_DIR}/docker-compose.yml up -d"
  fi
  return 0
}

run_block_traefik() {
  log_section "Traefik Reverse Proxy"

  if traefik_detect; then
    log_ok "Traefik already detected — leaving existing configuration untouched."
    log_info "Detected via: ${TRAEFIK_DETECTED_REASON}"
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  traefik_show_status

  if ! prompt_yes_no \
    "Scaffold standalone Traefik v3 stack in ${TRAEFIK_DIR} (connected to traefik-net)?" \
    "Skip if you plan to deploy Traefik later, via Portainer/GitOps, or use another reverse proxy."; then
    log_skip "Traefik base scaffold"
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  log_run "Scaffolding Traefik v3 stack in ${TRAEFIK_DIR}"
  if run_with_retry "Traefik base scaffold" traefik_apply; then
    log_ok "Traefik base configuration prepared."
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    log_warn "Traefik base configuration failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}
