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
_TRAEFIK_DOMAIN_CONFIGURED_THIS_RUN=0

traefik_reset_run_state() {
  _TRAEFIK_DOMAIN_CONFIGURED_THIS_RUN=0
}

if ! declare -F traefik_maybe_sync_dns_records >/dev/null 2>&1; then
  _TRAEFIK_MODULE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  if [[ -f "${_TRAEFIK_MODULE_DIR}/04_dns_records.sh" ]]; then
    # shellcheck source=04_dns_records.sh
    source "${_TRAEFIK_MODULE_DIR}/04_dns_records.sh"
  fi
fi

_traefik_persist_master_var() {
  local key="$1"
  local value="$2"
  printf -v "$key" '%s' "$value"
  export "${key?}"
  if [[ "$DRY_RUN" != "1" && -f "${ENV_FILE:-}" ]]; then
    set_env_var "$key" "$value" "$ENV_FILE" || true
  fi
}

_traefik_uid() {
  local uid="${TRAEFIK_UID:-65532}"
  [[ "$uid" =~ ^[0-9]+$ ]] || uid="65532"
  printf '%s\n' "$uid"
}

_traefik_gid() {
  local gid="${TRAEFIK_GID:-65532}"
  [[ "$gid" =~ ^[0-9]+$ ]] || gid="65532"
  printf '%s\n' "$gid"
}

traefik_ensure_acme_permissions() {
  local acme_dir="${TRAEFIK_DIR}/acme"
  local acme_file="${acme_dir}/acme.json"
  local uid="" gid=""
  uid="$(_traefik_uid)"
  gid="$(_traefik_gid)"

  mkdir -p "$acme_dir" || return 1
  if [[ ! -f "$acme_file" ]]; then
    (
      umask 077
      : > "$acme_file"
    ) || return 1
  fi
  chmod 600 "$acme_file" || return 1
  chown "${uid}:${gid}" "$acme_dir" "$acme_file" || return 1
}

traefik_tailscaled_cert_dropin_path() {
  printf '%s/tailscaled.service.d/10-vps-onboard-cert-uid.conf\n' "${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
}

traefik_tailscaled_cert_uid_check() {
  traefik_is_tailscale_mode || return 0
  local uid="" dropin_file=""
  uid="$(_traefik_uid)"
  dropin_file="$(traefik_tailscaled_cert_dropin_path)"
  [[ -f "$dropin_file" ]] || return 1
  grep -Fqx "Environment=\"TS_PERMIT_CERT_UID=${uid}\"" "$dropin_file"
}

traefik_configure_tailscale_cert_uid() {
  local uid="" dropin_file=""
  uid="$(_traefik_uid)"
  dropin_file="$(traefik_tailscaled_cert_dropin_path)"

  if traefik_is_tailscale_mode; then
    if [[ -f /etc/default/tailscaled ]]; then
      local existing_default=""
      existing_default="$(grep -E '^[[:space:]]*TS_PERMIT_CERT_UID=' /etc/default/tailscaled | tail -n 1 || true)"
      if [[ -n "$existing_default" && "$existing_default" != "TS_PERMIT_CERT_UID=${uid}" ]]; then
        log_warn "/etc/default/tailscaled sets ${existing_default}; systemd EnvironmentFile overrides drop-in Environment= (ensure UID ${uid} is permitted)."
      fi
    fi

    if [[ -f "$dropin_file" ]] && grep -Fqx "Environment=\"TS_PERMIT_CERT_UID=${uid}\"" "$dropin_file"; then
      return 0
    fi

    mkdir -p "$(dirname "$dropin_file")" || return 1
    cat > "$dropin_file" <<EOF
# Managed by VPS-Onboard — permit non-root Traefik UID to fetch Tailscale TLS certs only
[Service]
Environment="TS_PERMIT_CERT_UID=${uid}"
EOF
    chmod 644 "$dropin_file" || return 1
    log_ok "Configured Tailscale TS_PERMIT_CERT_UID=${uid} in ${dropin_file}."

    if has_systemd; then
      systemctl daemon-reload 2>/dev/null || true
      if systemctl is-active --quiet tailscaled 2>/dev/null; then
        systemctl restart tailscaled || log_warn "Could not restart tailscaled after setting TS_PERMIT_CERT_UID."
      fi
    fi
  elif [[ -f "$dropin_file" ]] && grep -Fq '# Managed by VPS-Onboard' "$dropin_file"; then
    archive_config_file "$dropin_file" "traefik" || true
    safe_remove_file "$dropin_file" "Traefik Tailscale mode disabled" || true
    if has_systemd; then
      systemctl daemon-reload 2>/dev/null || true
    fi
  fi
  return 0
}

_tailscale_snat_disable_enabled() {
  case "${TAILSCALE_DISABLE_SNAT:-true}" in
    true|TRUE|yes|YES|1) return 0 ;;
    *) return 1 ;;
  esac
}

traefik_tailscale_snat_check() {
  _tailscale_snat_disable_enabled || return 0
  cmd_exists tailscale || return 0
  resolve_tailscale_ip >/dev/null 2>&1 || return 0
  local prefs=""
  prefs="$(tailscale debug prefs 2>/dev/null || true)"
  [[ -n "$prefs" ]] || return 0
  printf '%s' "$prefs" | grep -Eq '"NoSNAT"[[:space:]]*:[[:space:]]*true'
}

traefik_configure_tailscale_snat() {
  _tailscale_snat_disable_enabled || return 0
  cmd_exists tailscale || return 0
  resolve_tailscale_ip >/dev/null 2>&1 || return 0
  if traefik_tailscale_snat_check; then
    return 0
  fi
  if tailscale set --snat-subnet-routes=false; then
    log_ok "Disabled Tailscale subnet SNAT (tailscale set --snat-subnet-routes=false) so Traefik sees real Tailscale client IPs."
    return 0
  fi
  log_warn "Could not run 'tailscale set --snat-subnet-routes=false'; Traefik tailscale-only@file may return 403 Forbidden."
  return 1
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

traefik_postgres_tcp_enabled() {
  case "${TRAEFIK_EXPOSE_POSTGRES_TCP:-true}" in
    true|TRUE|yes|YES|1) return 0 ;;
    *) return 1 ;;
  esac
}

traefik_effective_dns_provider() {
  local prov="${TRAEFIK_DNS_PROVIDER:-}"
  prov="${prov,,}"
  case "$prov" in
    hostinger|cloudflare|none|tailscale)
      printf '%s\n' "$prov"
      return 0
      ;;
  esac
  if [[ -n "${HOSTINGER_API_TOKEN:-}" && -z "${CF_DNS_API_TOKEN:-}" ]]; then
    printf 'hostinger\n'
  else
    printf 'cloudflare\n'
  fi
}

_traefik_apply_tailscale_mode() {
  local old_base="${1:-}"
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
  _traefik_persist_master_var "TRAEFIK_DNS_PROVIDER" "tailscale"
  _traefik_persist_master_var "TRAEFIK_CERT_RESOLVER" "tailscale"

  local var="" cur=""
  for var in TRAEFIK_DASHBOARD_DOMAIN PIHOLE_DOMAIN PROMETHEUS_DOMAIN POSTGRES_DOMAIN WINDMILL_DOMAIN OPENBOT_DOMAIN; do
    cur="${!var:-}"
    if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] || is_placeholder_domain "$cur" || [[ -n "$old_base" && ( "$cur" == "$old_base" || "$cur" == *".${old_base}" ) ]]; then
      _traefik_persist_master_var "$var" "$ts_dns"
    fi
  done

  log_ok "Using Tailscale MagicDNS hostname: ${ts_dns} (native Tailscale HTTPS certificates, zero API tokens on VPS)."
  log_info "Ensure 'HTTPS Certificates' is enabled in Tailscale Admin Console (DNS -> HTTPS Certificates)."
  log_info "Tailscale Web UI URLs: Windmill=https://${ts_dns}/  Pi-hole=https://${ts_dns}:8443/  Traefik=https://${ts_dns}:8444/dashboard/  Prometheus=https://${ts_dns}:8445/"
  return 0
}

traefik_configure_domain_and_tls() {
  local prev_base="${BASE_DOMAIN:-}"
  local domain_mode="${TRAEFIK_DOMAIN_MODE:-ask}"
  domain_mode="${domain_mode,,}"

  local force_prompt=0
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    force_prompt=1
    log_info "Current Traefik domain/TLS settings: BASE_DOMAIN=${BASE_DOMAIN:-unset}, mode=${TRAEFIK_DOMAIN_MODE:-ask}, acme=${TRAEFIK_ACME_MODE:-ask}, dns=${TRAEFIK_DNS_PROVIDER:-ask}"
  fi

  if [[ "$force_prompt" -eq 1 || -z "$domain_mode" || "$domain_mode" == "ask" ]]; then
    if [[ "$force_prompt" -eq 0 ]] && ! is_placeholder_domain "${BASE_DOMAIN:-}"; then
      if is_tailscale_dns_domain "$BASE_DOMAIN"; then
        domain_mode="tailscale"
      else
        domain_mode="custom"
      fi
    elif is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      local detected_ts_dns=""
      detected_ts_dns="$(resolve_tailscale_dns_name 2>/dev/null || true)"
      local ts_option="Tailscale MagicDNS (Recommended / Default — auto-fetch from tailscale, valid HTTPS certs, zero API tokens on VPS)"
      if [[ -n "$detected_ts_dns" ]]; then
        ts_option="Tailscale MagicDNS (Recommended / Default — ${detected_ts_dns}, valid HTTPS certs, zero API tokens on VPS)"
      fi

      local choice=""
      choice="$(prompt_choice \
        "Select domain & HTTPS mode for Traefik and internal web UIs (Traefik, Pi-hole, Windmill, OpenBot):
  1) ${ts_option}
  2) Custom domain I own (e.g. mydomain.com — Hostinger DNS-01, Cloudflare DNS-01, or HTTP-01)
  3) Skip (keep current .env domain settings)" \
        "Choose domain mode [1/2/3] (default: 1)" \
        "Tailscale MagicDNS needs no DNS API tokens on the VPS; custom domains support Hostinger/Cloudflare DNS-01 & auto A records.")"
      choice="${choice#"${choice%%[![:space:]]*}"}"
      choice="${choice%"${choice##*[![:space:]]}"}"
      choice="${choice,,}"
      case "$choice" in
        ""|1|tailscale) domain_mode="tailscale" ;;
        2|custom) domain_mode="custom" ;;
        *) domain_mode="skip" ;;
      esac
    else
      domain_mode="skip"
    fi
  fi

  case "$domain_mode" in
    custom)
      local base="${BASE_DOMAIN:-}"
      if [[ "$force_prompt" -eq 1 ]] || is_placeholder_domain "$base" || is_tailscale_dns_domain "$base"; then
        if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
          log_err "BASE_DOMAIN is unset or still placeholder 'example.com' in custom domain mode."
          return 1
        fi
        local default_custom=""
        if ! is_placeholder_domain "$base" && ! is_tailscale_dns_domain "$base"; then
          default_custom="$base"
        fi
        local input=""
        if [[ -n "$default_custom" ]]; then
          printf 'Enter your root domain (e.g. mydomain.com) [%s]: ' "$default_custom" >&2
        else
          printf 'Enter your root domain (e.g. mydomain.com): ' >&2
        fi
        if ! IFS= read -r input; then
          printf '\n' >&2
          return 1
        fi
        input="${input#"${input%%[![:space:]]*}"}"
        input="${input%"${input##*[![:space:]]}"}"
        input="${input:-$default_custom}"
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

      local acme_mode="${TRAEFIK_ACME_MODE:-ask}"
      acme_mode="${acme_mode,,}"
      local raw_dns_prov="${TRAEFIK_DNS_PROVIDER:-ask}"
      raw_dns_prov="${raw_dns_prov,,}"
      local dns_provider="$raw_dns_prov"

      local needs_tls_provider_prompt=0
      if [[ "$force_prompt" -eq 1 || -z "$acme_mode" || "$acme_mode" == "ask" || "$acme_mode" == "tailscale" ]]; then
        needs_tls_provider_prompt=1
      elif [[ "$acme_mode" == "dns01" && "$dns_provider" != "hostinger" && "$dns_provider" != "cloudflare" ]]; then
        needs_tls_provider_prompt=1
      elif [[ "$acme_mode" == "http01" && "$dns_provider" == "ask" && -z "${HOSTINGER_API_TOKEN:-}" && -z "${CF_DNS_API_TOKEN:-}" ]]; then
        needs_tls_provider_prompt=1
      fi

      if [[ "$needs_tls_provider_prompt" -eq 1 ]]; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          local detected_ts_dns=""
          detected_ts_dns="$(resolve_tailscale_dns_name 2>/dev/null || true)"
          local ts_switch_label="Tailscale MagicDNS (Recommended / Default — zero API tokens on VPS, valid native Tailscale HTTPS certs)"
          if [[ -n "$detected_ts_dns" ]]; then
            ts_switch_label="Tailscale MagicDNS (Recommended / Default — ${detected_ts_dns}, zero API tokens on VPS)"
          fi

          local tls_choice=""
          tls_choice="$(prompt_choice \
            "Select HTTPS certificate & DNS provider mode for *.${base}:
  1) ${ts_switch_label}
  2) Hostinger DNS-01 (hPanel API token — valid HTTPS certs + auto Tailscale A records for *.${base})
  3) Cloudflare DNS-01 (scoped Zone:DNS:Edit token — valid HTTPS certs + auto Tailscale A records for *.${base})
  4) Standard HTTP-01 (requires public DNS A records pointing to this VPS on port 80; no API token)" \
            "Choose mode [1/2/3/4] (default: 1)" \
            "Option 1 avoids storing any DNS API token on the VPS; options 2-3 give valid certs for Tailscale-only subdomains.")"
          tls_choice="${tls_choice#"${tls_choice%%[![:space:]]*}"}"
          tls_choice="${tls_choice%"${tls_choice##*[![:space:]]}"}"
          tls_choice="${tls_choice,,}"
          case "$tls_choice" in
            ""|1|tailscale)
              _traefik_apply_tailscale_mode "$base"
              return $?
              ;;
            2|hostinger)
              acme_mode="dns01"
              dns_provider="hostinger"
              ;;
            3|cloudflare|cf)
              acme_mode="dns01"
              dns_provider="cloudflare"
              ;;
            4|http01|http-01)
              acme_mode="http01"
              dns_provider="none"
              ;;
            *)
              log_err "Invalid mode choice '${tls_choice}' (choose 1-4)."
              return 1
              ;;
          esac
        else
          if [[ "$acme_mode" == "dns01" ]]; then
            dns_provider="$(traefik_effective_dns_provider)"
            [[ "$dns_provider" == "hostinger" ]] || dns_provider="cloudflare"
          else
            acme_mode="http01"
            dns_provider="none"
          fi
        fi
      fi

      _traefik_persist_master_var "TRAEFIK_DOMAIN_MODE" "custom"
      _traefik_persist_master_var "BASE_DOMAIN" "$base"

      local pair="" var="" prefix="" cur_val=""
      for pair in \
        "TRAEFIK_DASHBOARD_DOMAIN:traefik" \
        "PIHOLE_DOMAIN:pihole" \
        "PROMETHEUS_DOMAIN:prometheus" \
        "POSTGRES_DOMAIN:postgres" \
        "WINDMILL_DOMAIN:windmill" \
        "OPENBOT_DOMAIN:openbot"; do
        var="${pair%%:*}"
        prefix="${pair#*:}"
        cur_val="${!var:-}"
        if [[ "$force_prompt" -eq 1 ]] || is_placeholder_domain "$cur_val" || is_tailscale_dns_domain "$cur_val" || [[ -n "$prev_base" && ( "$cur_val" == "$prev_base" || "$cur_val" == *".${prev_base}" ) ]]; then
          _traefik_persist_master_var "$var" "${prefix}.${base}"
        fi
      done

      local acme_email="${TRAEFIK_ACME_EMAIL:-}"
      if [[ "$force_prompt" -eq 1 || -z "$acme_email" || "$acme_email" == "admin@example.com" ]]; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          local default_email=""
          [[ -n "$acme_email" && "$acme_email" != "admin@example.com" ]] && default_email="$acme_email"
          TRAEFIK_ACME_EMAIL=""
          acme_email="$(prompt_value_or_env TRAEFIK_ACME_EMAIL "Let's Encrypt ACME email (for TLS certificate notices)" "$default_email")"
          acme_email="${acme_email#"${acme_email%%[![:space:]]*}"}"
          acme_email="${acme_email%"${acme_email##*[![:space:]]}"}"
          if [[ -n "$acme_email" ]]; then
            _traefik_persist_master_var "TRAEFIK_ACME_EMAIL" "$acme_email"
          fi
        fi
      fi

      _traefik_persist_master_var "TRAEFIK_ACME_MODE" "$acme_mode"
      _traefik_persist_master_var "TRAEFIK_CERT_RESOLVER" "letsencrypt"

      if [[ "$acme_mode" == "dns01" ]]; then
        _traefik_persist_master_var "TRAEFIK_DNS_PROVIDER" "$dns_provider"

        if [[ "$dns_provider" == "hostinger" ]]; then
          if [[ "$force_prompt" -eq 1 || -z "${HOSTINGER_API_TOKEN:-}" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
            local prev_hst="${HOSTINGER_API_TOKEN:-}"
            HOSTINGER_API_TOKEN=""
            local hst_token=""
            hst_token="$(prompt_secret_or_env HOSTINGER_API_TOKEN "Hostinger API Token (hPanel -> Profile -> API${prev_hst:+; Enter to keep existing})" "$prev_hst")"
            if [[ -n "$hst_token" ]]; then
              _traefik_persist_master_var "HOSTINGER_API_TOKEN" "$hst_token"
            fi
          fi
          local ts_ip_hint=""
          ts_ip_hint="$(resolve_tailscale_ip 2>/dev/null || printf '<VPS_TAILSCALE_IP>')"
          log_info "Hostinger DNS-01 enabled for *.${base} (target Tailscale IP: ${ts_ip_hint})."
        else
          if [[ "$force_prompt" -eq 1 || -z "${CF_DNS_API_TOKEN:-}" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
            local prev_cf="${CF_DNS_API_TOKEN:-}"
            CF_DNS_API_TOKEN=""
            local cf_token=""
            cf_token="$(prompt_secret_or_env CF_DNS_API_TOKEN "Cloudflare DNS API Token (Zone:DNS:Edit${prev_cf:+; Enter to keep existing})" "$prev_cf")"
            if [[ -n "$cf_token" ]]; then
              _traefik_persist_master_var "CF_DNS_API_TOKEN" "$cf_token"
            fi
          fi
          local ts_ip_hint=""
          ts_ip_hint="$(resolve_tailscale_ip 2>/dev/null || printf '<VPS_TAILSCALE_IP>')"
          log_info "Cloudflare DNS-01 enabled for *.${base} (target Tailscale IP: ${ts_ip_hint})."
        fi

        if declare -F traefik_maybe_sync_dns_records >/dev/null 2>&1; then
          traefik_maybe_sync_dns_records
        fi
      else
        _traefik_persist_master_var "TRAEFIK_DNS_PROVIDER" "none"
        log_info "HTTP-01 enabled: note that Tailscale-only A records require DNS-01 or Tailscale MagicDNS for valid certs (switch anytime via --only traefik-hardening)."
      fi
      ;;

    tailscale)
      _traefik_apply_tailscale_mode "$prev_base" || return 1
      ;;

    skip|*)
      TRAEFIK_CERT_RESOLVER="$(resolve_traefik_cert_resolver "${BASE_DOMAIN:-}")"
      export TRAEFIK_CERT_RESOLVER
      ;;
  esac

  _TRAEFIK_DOMAIN_CONFIGURED_THIS_RUN=1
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
  if traefik_is_tailscale_mode || traefik_postgres_tcp_enabled; then
    ts_ip="$(resolve_tailscale_ip 2>/dev/null || true)"
  fi

  local _set_fn="set_env_var"
  if declare -F set_compose_env_var >/dev/null 2>&1; then
    _set_fn="set_compose_env_var"
  fi

  if [[ ! -f "$target" ]]; then
    local tmp_env=""
    tmp_env="$(mktemp "${parent_dir}/.env.tmp.XXXXXX")" || return 1
    chmod 600 "$tmp_env" || { rm -f "$tmp_env"; return 1; }
    local fmt_fn=""
    if declare -F _format_compose_env_value >/dev/null 2>&1; then
      fmt_fn="_format_compose_env_value"
    fi
    _write_traefik_kv() {
      local k="$1" v="$2"
      if [[ -n "$fmt_fn" ]]; then
        v="$("$fmt_fn" "$v")"
      fi
      printf '%s=%s\n' "$k" "$v" >> "$tmp_env"
    }
    {
      printf '# Traefik environment variables (keep permissions at 600).\n'
      printf '# Set ACME_EMAIL before requesting Let'\''s Encrypt certificates (not needed in tailscale mode).\n'
    } > "$tmp_env" || { rm -f "$tmp_env"; return 1; }
    _write_traefik_kv "ACME_EMAIL" "$acme_email"
    _write_traefik_kv "TRAEFIK_DASHBOARD_DOMAIN" "$dashboard_domain"
    _write_traefik_kv "TRAEFIK_CERT_RESOLVER" "$cert_resolver"
    _write_traefik_kv "TRAEFIK_DASHBOARD_ENTRYPOINT" "$dashboard_ep"
    if [[ "$acme_mode" == "dns01" ]]; then
      local dns_prov=""
      dns_prov="$(traefik_effective_dns_provider)"
      [[ "$dns_prov" == "hostinger" ]] || dns_prov="cloudflare"
      _write_traefik_kv "TRAEFIK_DNS_PROVIDER" "$dns_prov"
      if [[ "$dns_prov" == "hostinger" ]]; then
        _write_traefik_kv "HOSTINGER_API_TOKEN" "${HOSTINGER_API_TOKEN:-}"
      else
        _write_traefik_kv "CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN:-}"
      fi
    fi
    if [[ -n "$ts_ip" ]]; then
      _write_traefik_kv "TAILSCALE_IP" "$ts_ip"
    fi
    unset -f _write_traefik_kv
    mv "$tmp_env" "$target" || { rm -f "$tmp_env"; return 1; }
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
    "$_set_fn" "ACME_EMAIL" "$acme_email" "$target" || return 1
  fi
  if [[ -n "$dashboard_domain" ]]; then
    "$_set_fn" "TRAEFIK_DASHBOARD_DOMAIN" "$dashboard_domain" "$target" || return 1
  fi
  "$_set_fn" "TRAEFIK_CERT_RESOLVER" "$cert_resolver" "$target" || return 1
  "$_set_fn" "TRAEFIK_DASHBOARD_ENTRYPOINT" "$dashboard_ep" "$target" || return 1

  if [[ "$acme_mode" == "dns01" ]]; then
    local dns_prov=""
    dns_prov="$(traefik_effective_dns_provider)"
    [[ "$dns_prov" == "hostinger" ]] || dns_prov="cloudflare"
    "$_set_fn" "TRAEFIK_DNS_PROVIDER" "$dns_prov" "$target" || return 1
    if [[ "$dns_prov" == "hostinger" ]]; then
      remove_env_var "CF_DNS_API_TOKEN" "$target" || true
      if [[ -n "${HOSTINGER_API_TOKEN:-}" ]]; then
        "$_set_fn" "HOSTINGER_API_TOKEN" "${HOSTINGER_API_TOKEN}" "$target" || return 1
      elif ! grep -Eq '^[[:space:]]*HOSTINGER_API_TOKEN=' "$target"; then
        "$_set_fn" "HOSTINGER_API_TOKEN" "" "$target" || return 1
      fi
    else
      remove_env_var "HOSTINGER_API_TOKEN" "$target" || true
      if [[ -n "${CF_DNS_API_TOKEN:-}" ]]; then
        "$_set_fn" "CF_DNS_API_TOKEN" "${CF_DNS_API_TOKEN}" "$target" || return 1
      elif ! grep -Eq '^[[:space:]]*CF_DNS_API_TOKEN=' "$target"; then
        "$_set_fn" "CF_DNS_API_TOKEN" "" "$target" || return 1
      fi
    fi
  else
    remove_env_var "HOSTINGER_API_TOKEN" "$target" || true
    remove_env_var "CF_DNS_API_TOKEN" "$target" || true
    remove_env_var "TRAEFIK_DNS_PROVIDER" "$target" || true
  fi
  if [[ -n "$ts_ip" ]]; then
    "$_set_fn" "TAILSCALE_IP" "$ts_ip" "$target" || return 1
  elif ! traefik_is_tailscale_mode && ! traefik_postgres_tcp_enabled; then
    remove_env_var "TAILSCALE_IP" "$target" || true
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
  prometheus:
    address: ":8445"
EOF
  fi

  if traefik_postgres_tcp_enabled; then
    cat >> "$static_cfg" <<'EOF'
  postgres:
    address: ":5432"
EOF
  fi

  cat >> "$static_cfg" <<EOF
  metrics:
    address: ":8082"

metrics:
  prometheus:
    entryPoint: metrics
    addEntryPointsLabels: true
    addRoutersLabels: true
    addServicesLabels: true

providers:
  docker:
    endpoint: "tcp://traefik-socket-proxy:2375"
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
      local dns_prov=""
      dns_prov="$(traefik_effective_dns_provider)"
      [[ "$dns_prov" == "hostinger" ]] || dns_prov="cloudflare"
      cat >> "$static_cfg" <<'EOF'
  letsencrypt:
    acme:
EOF
      if [[ -n "$acme_email" ]]; then
        printf '      email: "%s"\n' "$acme_email" >> "$static_cfg"
      fi
      cat >> "$static_cfg" <<EOF
      storage: /acme/acme.json
      dnsChallenge:
        provider: ${dns_prov}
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
  local traefik_image="${TRAEFIK_IMAGE:-traefik:v3.6.25}"
  local socket_proxy_image="${TRAEFIK_SOCKET_PROXY_IMAGE:-tecnativa/docker-socket-proxy:v0.5.0}"
  local traefik_net="${TRAEFIK_NET_NAME:-traefik-net}"
  local internal_net="${INTERNAL_NET_NAME:-internal-net}"
  local traefik_mem="${TRAEFIK_MEM_LIMIT:-256m}"
  local traefik_swap="${TRAEFIK_SWAP_ADD:-256m}"
  local traefik_memswap=""
  traefik_memswap="$(calc_memswap_limit "$traefik_mem" "$traefik_swap" 2>/dev/null || printf '512m')"
  local socket_proxy_mem="${TRAEFIK_SOCKET_PROXY_MEM_LIMIT:-64m}"
  local socket_proxy_swap="${TRAEFIK_SOCKET_PROXY_SWAP_ADD:-64m}"
  local socket_proxy_memswap=""
  socket_proxy_memswap="$(calc_memswap_limit "$socket_proxy_mem" "$socket_proxy_swap" 2>/dev/null || printf '128m')"
  local traefik_tz="${VPS_TIMEZONE:-UTC}"
  local traefik_uid="" traefik_gid=""
  traefik_uid="$(_traefik_uid)"
  traefik_gid="$(_traefik_gid)"

  local ts_mode=0
  local ts_bind_ref=""
  local pg_ts_bind_ref=""
  if traefik_is_tailscale_mode; then
    ts_mode=1
    if resolve_tailscale_ip >/dev/null 2>&1; then
      ts_bind_ref="\${TAILSCALE_IP}"
    else
      log_warn "Tailscale IPv4 not resolved; binding Tailscale HTTPS entrypoints (8443/8444/8445) to 127.0.0.1."
      ts_bind_ref="127.0.0.1"
    fi
  fi
  if traefik_postgres_tcp_enabled; then
    if resolve_tailscale_ip >/dev/null 2>&1; then
      pg_ts_bind_ref="\${TAILSCALE_IP}"
    else
      log_warn "Tailscale IPv4 not resolved; binding Traefik PostgreSQL TCP entrypoint (5432) to 127.0.0.1."
      pg_ts_bind_ref="127.0.0.1"
    fi
  fi

  cat > "$compose_file" <<EOF
# Managed by VPS-Onboard — Traefik v3 Compose (with read-only docker-socket-proxy)
services:
  traefik-socket-proxy:
    image: ${socket_proxy_image}
    container_name: traefik-socket-proxy
    restart: unless-stopped
    read_only: true
    tmpfs:
      - /run
      - /tmp
      - /var/lib/haproxy
    security_opt:
      - no-new-privileges:true
    environment:
      LOG_LEVEL: warning
      CONTAINERS: 1
      NETWORKS: 1
      EVENTS: 1
      INFO: 1
      PING: 1
      VERSION: 1
      POST: 0
      AUTH: 0
      BUILD: 0
      COMMIT: 0
      CONFIGS: 0
      DISTRIBUTION: 0
      EXEC: 0
      IMAGES: 0
      NODES: 0
      PLUGINS: 0
      SECRETS: 0
      SERVICES: 0
      SESSION: 0
      SWARM: 0
      SYSTEM: 0
      TASKS: 0
      VOLUMES: 0
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - socket-proxy-net
    healthcheck:
      test: ["CMD-SHELL", "wget -qO- http://127.0.0.1:2375/_ping >/dev/null 2>&1 || exit 1"]
      interval: 10s
      timeout: 3s
      retries: 5
      start_period: 5s
    mem_limit: ${socket_proxy_mem}
    memswap_limit: ${socket_proxy_memswap}

  traefik:
    image: ${traefik_image}
    container_name: traefik
    restart: unless-stopped
    user: "${traefik_uid}:${traefik_gid}"
    depends_on:
      traefik-socket-proxy:
        condition: service_healthy
    cap_drop:
      - ALL
    sysctls:
      - net.ipv4.ip_unprivileged_port_start=80
    security_opt:
      - no-new-privileges:true
    env_file:
      - .env
    environment:
      TZ: ${traefik_tz}
    ports:
      - "0.0.0.0:80:80"
      - "0.0.0.0:443:443"
EOF

  if [[ "$ts_mode" -eq 1 ]]; then
    cat >> "$compose_file" <<EOF
      - "${ts_bind_ref}:8443:8443"
      - "${ts_bind_ref}:8444:8444"
      - "${ts_bind_ref}:8445:8445"
EOF
  fi
  if traefik_postgres_tcp_enabled; then
    cat >> "$compose_file" <<EOF
      - "${pg_ts_bind_ref}:5432:5432"
EOF
  fi

  cat >> "$compose_file" <<'EOF'
    volumes:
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
      - socket-proxy-net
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
  socket-proxy-net:
    internal: true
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

traefik_cleanup_stale_state() {
  if declare -F dns_records_applicable >/dev/null 2>&1 && ! dns_records_applicable; then
    local stamp_file="${TRAEFIK_DIR}/.dns-records-synced"
    if [[ -f "$stamp_file" ]]; then
      safe_remove_file "$stamp_file" "DNS auto-records no longer applicable" || true
    fi
  fi
  prune_old_archives "traefik" || true
  cleanup_stale_temp_files "$TRAEFIK_DIR" || true
  return 0
}

traefik_apply() {
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${TRAEFIK_DIR}/conf/traefik.yml" "traefik" || true
    archive_config_file "${TRAEFIK_DIR}/docker-compose.yml" "traefik" || true
    archive_config_file "$TRAEFIK_ENV_FILE" "traefik" || true
    if [[ -f "${TRAEFIK_DIR}/.dns-records-synced" ]]; then
      safe_remove_file "${TRAEFIK_DIR}/.dns-records-synced" "invalidated by Traefik reconfiguration" || true
    fi
  fi

  traefik_configure_domain_and_tls || return 1

  mkdir -p "${TRAEFIK_DIR}/conf" "${TRAEFIK_DIR}/dynamic" || return 1
  traefik_ensure_acme_permissions || return 1

  ensure_traefik_env_file "$TRAEFIK_ENV_FILE" || return 1
  traefik_write_static_config "${TRAEFIK_DIR}/conf/traefik.yml" || return 1
  traefik_write_compose_file "${TRAEFIK_DIR}/docker-compose.yml" || return 1
  traefik_configure_tailscale_cert_uid || return 1
  traefik_configure_tailscale_snat || return 1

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
      compose_up_stack "$TRAEFIK_DIR" "Traefik" || return 1
    else
      log_skip "Traefik startup deferred. Start later with: docker compose -f ${TRAEFIK_DIR}/docker-compose.yml up -d"
    fi
  else
    log_info "Start Traefik later (once Docker is running) with: docker compose -f ${TRAEFIK_DIR}/docker-compose.yml up -d"
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    traefik_cleanup_stale_state
  fi
  return 0
}

run_block_traefik() {
  log_section "Traefik Reverse Proxy"

  if traefik_detect; then
    log_ok "Traefik already detected — leaving existing configuration untouched."
    log_info "Detected via: ${TRAEFIK_DETECTED_REASON}"
    COUNT_OK=$((COUNT_OK + 1))

    local is_managed=0
    if declare -F _traefik_is_managed_static >/dev/null 2>&1 && _traefik_is_managed_static "${TRAEFIK_DIR}/conf/traefik.yml"; then
      is_managed=1
    elif declare -F _traefik_is_managed_compose >/dev/null 2>&1 && _traefik_is_managed_compose "${TRAEFIK_DIR}/docker-compose.yml"; then
      is_managed=1
    fi

    local reconf_q="" reconf_note=""
    if [[ "$is_managed" -eq 1 ]]; then
      reconf_q="Reconfigure Traefik in ${TRAEFIK_DIR} (domain, TLS/ACME mode, compose)?"
      reconf_note="Skip (default) to keep current Traefik configuration untouched."
    else
      reconf_q="External reverse proxy/listener detected (${TRAEFIK_DETECTED_REASON}). Reconfigure / scaffold VPS-Onboard Traefik in ${TRAEFIK_DIR} anyway?"
      reconf_note="Skip (default) unless you intend to replace the existing reverse proxy on ports 80/443."
    fi

    if prompt_reconfigure "Traefik (${TRAEFIK_DIR})" "$reconf_q" "$reconf_note"; then
      log_run "Reconfiguring Traefik v3 stack in ${TRAEFIK_DIR}"
      local prev_reconf="${VPS_RECONFIGURING:-0}"
      export VPS_RECONFIGURING=1
      if run_with_retry "Traefik reconfiguration" traefik_apply; then
        export VPS_RECONFIGURING="$prev_reconf"
        log_ok "Traefik configuration updated."
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        export VPS_RECONFIGURING="$prev_reconf"
        log_warn "Traefik reconfiguration failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    fi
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
