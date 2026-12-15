#!/usr/bin/env bash
# Phase 2.5 / Block 3: Non-destructive Traefik Hardening, Domain & Valid HTTPS TLS
# - Deploys /srv/traefik/dynamic/middlewares.yml (tailscale-only@file + sec-headers@file)
# - On VPS-Onboard-managed Traefik stacks:
#   * Allows interactive configuration/upgrade of domain (custom vs. Tailscale MagicDNS)
#     and valid HTTPS certificate mode (Cloudflare DNS-01, HTTP-01, or native Tailscale TLS)
#   * Archives traefik.yml and managed docker-compose.yml under /srv/infra/.reconfig-archives/traefik/ prior to updates
#   * Reloads the running Traefik container so static config & .env changes take effect
# - Leaves externally managed traefik.yml and docker-compose.yml untouched.

_traefik_is_managed_static() {
  local cfg="$1"
  [[ -f "$cfg" ]] && grep -Eq '^# Base Traefik v3 static configuration|^# Managed by VPS-Onboard' "$cfg"
}

_traefik_is_managed_compose() {
  local compose_file="$1"
  [[ -f "$compose_file" ]] || return 1
  if grep -Eq '^# Managed by VPS-Onboard' "$compose_file"; then
    return 0
  fi
  grep -Fq 'container_name: traefik' "$compose_file" \
    && grep -Fq './conf/traefik.yml:/etc/traefik/traefik.yml:ro' "$compose_file"
}

_traefik_apex_redirect_enabled() {
  [[ -n "${TRAEFIK_APEX_EXTERNAL_REDIRECT_URL:-}" ]] || return 1
  ! is_placeholder_domain "${BASE_DOMAIN:-}" || return 1
  ! is_tailscale_dns_domain "${BASE_DOMAIN:-}" || return 1
  return 0
}

traefik_hardening_check() {
  local mw_file="${TRAEFIK_DIR}/dynamic/middlewares.yml"
  [[ -f "$mw_file" ]] || return 1
  grep -Fq 'tailscale-only:' "$mw_file" || return 1
  grep -Fq '100.64.0.0/10' "$mw_file" || return 1
  grep -Fq 'fd7a:115c:a1e0::/48' "$mw_file" || return 1
  grep -Fq 'sec-headers:' "$mw_file" || return 1
  grep -Fq 'tailscale-only-tcp:' "$mw_file" || return 1

  if declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && traefik_postgres_tcp_enabled; then
    [[ -f "${TRAEFIK_DIR}/dynamic/postgres-tcp.yml" ]] || return 1
  fi
  if _traefik_apex_redirect_enabled; then
    [[ -f "${TRAEFIK_DIR}/dynamic/apex-redirect.yml" ]] || return 1
  fi

  local static_cfg="${TRAEFIK_DIR}/conf/traefik.yml"
  local compose_file="${TRAEFIK_DIR}/docker-compose.yml"
  if _traefik_is_managed_static "$static_cfg"; then
    grep -Fq 'tcp://traefik-socket-proxy:2375' "$static_cfg" || return 1
    grep -Fq 'addRoutersLabels: true' "$static_cfg" || return 1
    if declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1; then
      if traefik_postgres_tcp_enabled; then
        grep -Eq '^[[:space:]]*postgres:' "$static_cfg" || return 1
      else
        ! grep -Eq '^[[:space:]]*postgres:' "$static_cfg" || return 1
      fi
    fi
    if _traefik_is_managed_compose "$compose_file"; then
      grep -Fq 'container_name: traefik-socket-proxy' "$compose_file" || return 1
      local expected_uid="" expected_gid=""
      expected_uid="$(declare -F _traefik_uid >/dev/null 2>&1 && _traefik_uid || printf '%s' "${TRAEFIK_UID:-65532}")"
      expected_gid="$(declare -F _traefik_gid >/dev/null 2>&1 && _traefik_gid || printf '%s' "${TRAEFIK_GID:-65532}")"
      grep -Fq "user: \"${expected_uid}:${expected_gid}\"" "$compose_file" || return 1
      grep -Fq 'cap_drop:' "$compose_file" || return 1
      grep -Fq 'net.ipv4.ip_unprivileged_port_start=80' "$compose_file" || return 1
      grep -Fq '"0.0.0.0:80:80"' "$compose_file" || return 1
      grep -Fq '"0.0.0.0:443:443"' "$compose_file" || return 1
      if [[ -f "${TRAEFIK_DIR}/acme/acme.json" ]]; then
        local acme_uid=""
        acme_uid="$(stat -c '%u' "${TRAEFIK_DIR}/acme/acme.json" 2>/dev/null || true)"
        [[ "$acme_uid" == "$expected_uid" ]] || return 1
      fi
      if declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1; then
        if traefik_postgres_tcp_enabled; then
          grep -Fq ':5432:5432' "$compose_file" || return 1
          if resolve_tailscale_ip >/dev/null 2>&1 && grep -Fq '127.0.0.1:5432:5432' "$compose_file"; then
            return 1
          fi
        else
          ! grep -Fq ':5432:5432' "$compose_file" || return 1
        fi
      fi
    fi
    local acme_mode=""
    acme_mode="$(traefik_effective_acme_mode)"
    if [[ "$acme_mode" == "dns01" ]]; then
      local dns_prov=""
      dns_prov="$(traefik_effective_dns_provider)"
      [[ "$dns_prov" == "hostinger" ]] || dns_prov="cloudflare"
      grep -Fq 'dnsChallenge:' "$static_cfg" || return 1
      grep -Fq "provider: ${dns_prov}" "$static_cfg" || return 1
      if is_interactive && [[ -f "$TRAEFIK_ENV_FILE" ]]; then
        local cur_tok="" _load_fn="load_env_var"
        if declare -F load_compose_env_var >/dev/null 2>&1; then
          _load_fn="load_compose_env_var"
        fi
        if [[ "$dns_prov" == "hostinger" ]]; then
          cur_tok="$("$_load_fn" "HOSTINGER_API_TOKEN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
          [[ -n "$cur_tok" || -n "${HOSTINGER_API_TOKEN:-}" ]] || return 1
        else
          cur_tok="$("$_load_fn" "CF_DNS_API_TOKEN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
          [[ -n "$cur_tok" || -n "${CF_DNS_API_TOKEN:-}" ]] || return 1
        fi
      fi
    elif [[ "$acme_mode" == "tailscale" ]]; then
      grep -Fq 'tailscale: {}' "$static_cfg" || return 1
      grep -Fq ':8445"' "$static_cfg" || return 1
      ! grep -Eq '^[[:space:]]*openbot:' "$static_cfg" || return 1
      if _traefik_is_managed_compose "$compose_file"; then
        grep -Fq '/var/run/tailscale:/var/run/tailscale:ro' "$compose_file" || return 1
      fi
      if declare -F traefik_tailscaled_cert_uid_check >/dev/null 2>&1; then
        traefik_tailscaled_cert_uid_check || return 1
      fi
    fi

    if is_interactive && [[ -f "$TRAEFIK_ENV_FILE" ]]; then
      local cur_dash=""
      cur_dash="$(load_env_var "TRAEFIK_DASHBOARD_DOMAIN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
      local dmode="${TRAEFIK_DOMAIN_MODE:-ask}"
      if is_placeholder_domain "$cur_dash" && [[ "${dmode,,}" == "ask" ]]; then
        return 1
      fi
      local raw_prov="${TRAEFIK_DNS_PROVIDER:-ask}"
      if ! traefik_is_tailscale_mode && ! is_placeholder_domain "${BASE_DOMAIN:-}" \
        && [[ "${raw_prov,,}" == "ask" && -z "${HOSTINGER_API_TOKEN:-}" && -z "${CF_DNS_API_TOKEN:-}" ]]; then
        return 1
      fi
    fi
  fi

  if declare -F traefik_tailscale_snat_check >/dev/null 2>&1; then
    traefik_tailscale_snat_check || return 1
  fi
  return 0
}

traefik_hardening_status() {
  local mw_file="${TRAEFIK_DIR}/dynamic/middlewares.yml"
  if [[ ! -f "$mw_file" ]]; then
    log_info "Traefik dynamic hardening middlewares (${mw_file}) not yet deployed."
  fi
  if [[ -f "$TRAEFIK_ENV_FILE" ]]; then
    local cur_dash=""
    cur_dash="$(load_env_var "TRAEFIK_DASHBOARD_DOMAIN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
    if is_placeholder_domain "$cur_dash"; then
      log_info "Traefik is still configured with placeholder domain '${cur_dash:-unset}' — can configure custom domain or Tailscale MagicDNS + valid HTTPS certs."
    fi
  fi
  if declare -F traefik_tailscale_snat_check >/dev/null 2>&1 && ! traefik_tailscale_snat_check; then
    log_info "Tailscale subnet SNAT is enabled (NoSNAT != true) — will run 'tailscale set --snat-subnet-routes=false' so Traefik sees real Tailscale client IPs instead of returning 403 Forbidden."
  fi
}

traefik_hardening_apply() {
  mkdir -p "${TRAEFIK_DIR}/dynamic" || return 1
  local mw_file="${TRAEFIK_DIR}/dynamic/middlewares.yml"

  # Archive outside dynamic/ so Traefik file provider never watches backup files
  archive_config_file "$mw_file" "traefik" || true
  prune_inline_backups "$mw_file" 0 || true

  cat > "$mw_file" <<'EOF'
# Managed by VPS-Onboard — Traefik dynamic security middlewares
http:
  middlewares:
    tailscale-only:
      ipAllowList:
        sourceRange:
          - "100.64.0.0/10"
          - "fd7a:115c:a1e0::/48"
          - "127.0.0.1/32"
          - "::1/128"

    sec-headers:
      headers:
        stsSeconds: 31536000
        stsIncludeSubdomains: true
        stsPreload: true
        forceSTSHeader: true
        frameDeny: true
        contentTypeNosniff: true
        referrerPolicy: "strict-origin-when-cross-origin"

tcp:
  middlewares:
    tailscale-only-tcp:
      ipAllowList:
        sourceRange:
          - "100.64.0.0/10"
          - "fd7a:115c:a1e0::/48"
          - "127.0.0.1/32"
          - "::1/128"
EOF
  chmod 644 "$mw_file"

  local pg_dyn_file="${TRAEFIK_DIR}/dynamic/postgres-tcp.yml"
  if declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && traefik_postgres_tcp_enabled; then
    archive_config_file "$pg_dyn_file" "traefik" || true
    prune_inline_backups "$pg_dyn_file" 0 || true
    cat > "$pg_dyn_file" <<'EOF'
# Managed by VPS-Onboard — Tailscale-only PostgreSQL TCP routing
tcp:
  routers:
    postgres:
      entryPoints:
        - postgres
      rule: "HostSNI(`*`)"
      middlewares:
        - tailscale-only-tcp@file
      service: postgres

  services:
    postgres:
      loadBalancer:
        servers:
          - address: "postgres:5432"
EOF
    chmod 644 "$pg_dyn_file"
  elif [[ -f "$pg_dyn_file" ]]; then
    archive_config_file "$pg_dyn_file" "traefik" || true
    safe_remove_file "$pg_dyn_file" "TRAEFIK_EXPOSE_POSTGRES_TCP disabled" || true
  fi

  local apex_dyn_file="${TRAEFIK_DIR}/dynamic/apex-redirect.yml"
  if _traefik_apex_redirect_enabled; then
    local ext_url="${TRAEFIK_APEX_EXTERNAL_REDIRECT_URL}"
    ext_url="${ext_url%/}"
    if [[ ! "$ext_url" =~ ^https?://[^[:space:]]+$ ]]; then
      log_err "Invalid TRAEFIK_APEX_EXTERNAL_REDIRECT_URL='${TRAEFIK_APEX_EXTERNAL_REDIRECT_URL}' (expected http:// or https:// URL)."
      return 1
    fi
    local apex_domain="${BASE_DOMAIN%.}"
    local dash_dom="" cert_res=""
    dash_dom="$(resolve_service_domain "${TRAEFIK_DASHBOARD_DOMAIN:-}" "traefik")"
    cert_res="$(resolve_traefik_cert_resolver "$apex_domain")"

    archive_config_file "$apex_dyn_file" "traefik" || true
    prune_inline_backups "$apex_dyn_file" 0 || true
    cat > "$apex_dyn_file" <<EOF
# Managed by VPS-Onboard — Split-horizon apex redirect (${apex_domain})
http:
  middlewares:
    apex-to-traefik-services:
      redirectRegex:
        regex: "^https?://[^/]+.*$"
        replacement: "https://${dash_dom}/dashboard/#/http/services"
        permanent: false

    apex-to-external:
      redirectRegex:
        regex: "^https?://[^/]+(.*)$"
        replacement: "${ext_url}\${1}"
        permanent: false

  routers:
    apex-vpn:
      rule: "Host(\`${apex_domain}\`) && ClientIP(\`100.64.0.0/10\`, \`fd7a:115c:a1e0::/48\`, \`127.0.0.1/32\`, \`::1/128\`)"
      entryPoints:
        - websecure
      priority: 200
      tls:
        certResolver: ${cert_res}
      middlewares:
        - sec-headers@file
        - apex-to-traefik-services@file
      service: noop@internal

    apex-public:
      rule: "Host(\`${apex_domain}\`)"
      entryPoints:
        - websecure
      priority: 100
      tls:
        certResolver: ${cert_res}
      middlewares:
        - sec-headers@file
        - apex-to-external@file
      service: noop@internal
EOF
    chmod 644 "$apex_dyn_file"
  elif [[ -f "$apex_dyn_file" ]]; then
    archive_config_file "$apex_dyn_file" "traefik" || true
    safe_remove_file "$apex_dyn_file" "apex redirect disabled" || true
  fi

  local static_cfg="${TRAEFIK_DIR}/conf/traefik.yml"
  local compose_file="${TRAEFIK_DIR}/docker-compose.yml"
  local updated_traefik=0

  if _traefik_is_managed_static "$static_cfg"; then
    if [[ "${_TRAEFIK_DOMAIN_CONFIGURED_THIS_RUN:-0}" != "1" || "${VPS_RECONFIGURING:-0}" == "1" ]]; then
      traefik_configure_domain_and_tls || return 1
    fi

    local acme_mode=""
    acme_mode="$(traefik_effective_acme_mode)"
    local dns_prov=""
    dns_prov="$(traefik_effective_dns_provider)"
    [[ "$dns_prov" == "hostinger" ]] || dns_prov="cloudflare"
    local needs_static_rewrite=0

    if ! grep -Fq 'tcp://traefik-socket-proxy:2375' "$static_cfg"; then
      needs_static_rewrite=1
    elif ! grep -Fq 'addRoutersLabels: true' "$static_cfg"; then
      needs_static_rewrite=1
    elif declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && traefik_postgres_tcp_enabled && ! grep -Eq '^[[:space:]]*postgres:' "$static_cfg"; then
      needs_static_rewrite=1
    elif declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && ! traefik_postgres_tcp_enabled && grep -Eq '^[[:space:]]*postgres:' "$static_cfg"; then
      needs_static_rewrite=1
    elif [[ "$acme_mode" == "dns01" ]] && (! grep -Fq 'dnsChallenge:' "$static_cfg" || ! grep -Fq "provider: ${dns_prov}" "$static_cfg"); then
      needs_static_rewrite=1
    elif [[ "$acme_mode" == "tailscale" ]] && (! grep -Fq 'tailscale: {}' "$static_cfg" || ! grep -Fq ':8445"' "$static_cfg" || grep -Eq '^[[:space:]]*openbot:' "$static_cfg"); then
      needs_static_rewrite=1
    elif [[ "$acme_mode" == "http01" ]] && ! grep -Fq 'httpChallenge:' "$static_cfg"; then
      needs_static_rewrite=1
    elif [[ "$acme_mode" != "tailscale" && -n "${TRAEFIK_ACME_EMAIL:-}" && "${TRAEFIK_ACME_EMAIL}" != "admin@example.com" ]] && ! grep -Fq "email: \"${TRAEFIK_ACME_EMAIL}\"" "$static_cfg"; then
      needs_static_rewrite=1
    fi

    if [[ "$needs_static_rewrite" -eq 1 ]]; then
      archive_config_file "$static_cfg" "traefik" || return 1
      traefik_write_static_config "$static_cfg" || return 1
      updated_traefik=1
    fi

    local env_before="" env_after=""
    if [[ -f "$TRAEFIK_ENV_FILE" ]]; then
      env_before="$(cat "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
    fi
    ensure_traefik_env_file "$TRAEFIK_ENV_FILE" || return 1
    if [[ -f "$TRAEFIK_ENV_FILE" ]]; then
      env_after="$(cat "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
      if [[ "$env_before" != "$env_after" ]]; then
        updated_traefik=1
      fi
    fi

    if declare -F traefik_ensure_acme_permissions >/dev/null 2>&1; then
      traefik_ensure_acme_permissions || return 1
    fi
    if declare -F traefik_configure_tailscale_cert_uid >/dev/null 2>&1; then
      traefik_configure_tailscale_cert_uid || return 1
    fi

    if _traefik_is_managed_compose "$compose_file"; then
      local needs_compose_rewrite=0
      local expected_uid="" expected_gid=""
      expected_uid="$(declare -F _traefik_uid >/dev/null 2>&1 && _traefik_uid || printf '%s' "${TRAEFIK_UID:-65532}")"
      expected_gid="$(declare -F _traefik_gid >/dev/null 2>&1 && _traefik_gid || printf '%s' "${TRAEFIK_GID:-65532}")"
      if grep -Fq -- '--certificatesresolvers.letsencrypt.acme.email=' "$compose_file"; then
        needs_compose_rewrite=1
      elif ! grep -Fq 'container_name: traefik-socket-proxy' "$compose_file"; then
        needs_compose_rewrite=1
      elif ! grep -Fq "user: \"${expected_uid}:${expected_gid}\"" "$compose_file"; then
        needs_compose_rewrite=1
      elif ! grep -Fq 'cap_drop:' "$compose_file"; then
        needs_compose_rewrite=1
      elif ! grep -Fq 'net.ipv4.ip_unprivileged_port_start=80' "$compose_file"; then
        needs_compose_rewrite=1
      elif ! grep -Fq '"0.0.0.0:80:80"' "$compose_file" || ! grep -Fq '"0.0.0.0:443:443"' "$compose_file"; then
        needs_compose_rewrite=1
      elif traefik_is_tailscale_mode && ! grep -Fq '/var/run/tailscale:/var/run/tailscale:ro' "$compose_file"; then
        needs_compose_rewrite=1
      elif ! traefik_is_tailscale_mode && grep -Fq '/var/run/tailscale:/var/run/tailscale:ro' "$compose_file"; then
        needs_compose_rewrite=1
      elif declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && traefik_postgres_tcp_enabled && (! grep -Fq ':5432:5432' "$compose_file" || (resolve_tailscale_ip >/dev/null 2>&1 && grep -Fq '127.0.0.1:5432:5432' "$compose_file")); then
        needs_compose_rewrite=1
      elif declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1 && ! traefik_postgres_tcp_enabled && grep -Fq ':5432:5432' "$compose_file"; then
        needs_compose_rewrite=1
      elif [[ "$updated_traefik" -eq 1 ]]; then
        needs_compose_rewrite=1
      fi

      if [[ "$needs_compose_rewrite" -eq 1 ]]; then
        archive_config_file "$compose_file" "traefik" || return 1
        traefik_write_compose_file "$compose_file" || return 1
        updated_traefik=1
      fi
    fi

    prune_old_archives "traefik" || true

    if [[ "$updated_traefik" -eq 1 ]] && cmd_exists docker && docker info >/dev/null 2>&1; then
      if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'traefik'; then
        compose_up_stack "$TRAEFIK_DIR" "Traefik" || return 1
      fi
    fi

    if declare -F traefik_cleanup_stale_state >/dev/null 2>&1; then
      traefik_cleanup_stale_state
    fi
  elif [[ -f "$static_cfg" ]]; then
    local acme_mode=""
    acme_mode="$(traefik_effective_acme_mode)"
    if [[ "$acme_mode" == "dns01" || "$acme_mode" == "tailscale" ]]; then
      log_warn "External/custom ${static_cfg} detected — leaving static config untouched for ${acme_mode}."
    fi
    if [[ "$acme_mode" == "dns01" ]]; then
      local _set_fn="set_env_var"
      if declare -F set_compose_env_var >/dev/null 2>&1; then
        _set_fn="set_compose_env_var"
      fi
      local dns_prov=""
      dns_prov="$(traefik_effective_dns_provider)"
      if [[ "$dns_prov" == "hostinger" ]]; then
        if [[ -n "${HOSTINGER_API_TOKEN:-}" ]]; then
          "$_set_fn" "HOSTINGER_API_TOKEN" "${HOSTINGER_API_TOKEN}" "$TRAEFIK_ENV_FILE" || return 1
        elif [[ -f "$TRAEFIK_ENV_FILE" ]] && ! grep -Eq '^[[:space:]]*HOSTINGER_API_TOKEN=' "$TRAEFIK_ENV_FILE"; then
          "$_set_fn" "HOSTINGER_API_TOKEN" "" "$TRAEFIK_ENV_FILE" || return 1
        fi
      else
        if [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
          "$_set_fn" "CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN}" "$TRAEFIK_ENV_FILE" || return 1
        elif [[ -f "$TRAEFIK_ENV_FILE" ]] && ! grep -Eq '^[[:space:]]*CF_DNS_API_TOKEN=' "$TRAEFIK_ENV_FILE"; then
          "$_set_fn" "CF_DNS_API_TOKEN" "" "$TRAEFIK_ENV_FILE" || return 1
        fi
      fi
    fi
  fi

  if declare -F traefik_configure_tailscale_snat >/dev/null 2>&1; then
    traefik_configure_tailscale_snat || return 1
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
    "Traefik dynamic middlewares & TLS (${TRAEFIK_DIR}/dynamic/middlewares.yml)" \
    traefik_hardening_check \
    traefik_hardening_status \
    "Deploy/update Traefik hardening middlewares and domain/TLS settings in ${TRAEFIK_DIR}?" \
    "Skip if you manage Traefik dynamic middlewares externally." \
    traefik_hardening_apply
}
