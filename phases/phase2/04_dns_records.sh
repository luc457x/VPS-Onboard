#!/usr/bin/env bash
# Phase 2 Block 4: Automatic Tailscale DNS A Record Provisioning (Hostinger & Cloudflare)
# - Upserts Tailscale-only A records (traefik.<domain>, pihole.<domain>, windmill.<domain>,
#   prometheus.<domain> when PROMETHEUS_EXPOSE_TRAEFIK=true, postgres.<domain> when TRAEFIK_EXPOSE_POSTGRES_TCP=true,
#   plus openbot.<domain> when OPENBOT_EXPOSE_TRAEFIK=true) -> ${TAILSCALE_IP} (100.64.0.0/10).
# - Supports Hostinger DNS API v1 (developers.hostinger.com) and Cloudflare DNS API v4.
# - Never modifies apex '@' or unrelated DNS records; passes API tokens via chmod 600 curl config.

HOSTINGER_API_BASE_URL="${HOSTINGER_API_BASE_URL:-https://developers.hostinger.com}"
CF_API_BASE_URL="${CF_API_BASE_URL:-https://api.cloudflare.com/client/v4}"
DNS_AUTO_RECORD_TTL="${DNS_AUTO_RECORD_TTL:-300}"

_DNS_LAST_BODY=""
_DNS_LAST_STATUS=""
_DNS_AUTH_FAILED=0
_DNS_SYNC_DECLINED_THIS_RUN=0

dns_reset_run_state() {
  _DNS_AUTH_FAILED=0
  _DNS_SYNC_DECLINED_THIS_RUN=0
}

dns_records_state_file() {
  printf '%s/.dns-records-synced\n' "${TRAEFIK_DIR:-/srv/traefik}"
}

dns_records_applicable() {
  local base="${BASE_DOMAIN:-}"
  ! is_placeholder_domain "$base" || return 1
  ! is_tailscale_dns_domain "$base" || return 1

  local provider=""
  if declare -F traefik_effective_dns_provider >/dev/null 2>&1; then
    provider="$(traefik_effective_dns_provider)"
  else
    provider="${TRAEFIK_DNS_PROVIDER:-}"
    provider="${provider,,}"
  fi
  [[ "$provider" == "hostinger" || "$provider" == "cloudflare" ]]
}

dns_collect_target_subdomains() {
  local base="${BASE_DOMAIN:-}"
  base="${base%.}"
  if is_placeholder_domain "$base" || is_tailscale_dns_domain "$base"; then
    return 1
  fi

  local candidates=()
  candidates+=("$(resolve_service_domain "${TRAEFIK_DASHBOARD_DOMAIN:-}" "traefik")")
  candidates+=("$(resolve_service_domain "${PIHOLE_DOMAIN:-}" "pihole")")
  candidates+=("$(resolve_service_domain "${WINDMILL_DOMAIN:-}" "windmill")")
  if [[ "${PROMETHEUS_EXPOSE_TRAEFIK:-true}" == "true" ]]; then
    candidates+=("$(resolve_service_domain "${PROMETHEUS_DOMAIN:-}" "prometheus")")
  fi
  if declare -F traefik_postgres_tcp_enabled >/dev/null 2>&1; then
    if traefik_postgres_tcp_enabled; then
      candidates+=("$(resolve_service_domain "${POSTGRES_DOMAIN:-}" "postgres")")
    fi
  elif [[ "${TRAEFIK_EXPOSE_POSTGRES_TCP:-true}" =~ ^([Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|1)$ ]]; then
    candidates+=("$(resolve_service_domain "${POSTGRES_DOMAIN:-}" "postgres")")
  fi
  if [[ "${OPENBOT_EXPOSE_TRAEFIK:-false}" == "true" ]]; then
    candidates+=("$(resolve_service_domain "${OPENBOT_DOMAIN:-}" "openbot")")
  fi

  local seen=" "
  local fqdn="" rel=""
  for fqdn in "${candidates[@]}"; do
    fqdn="${fqdn%.}"
    [[ -n "$fqdn" ]] || continue
    if [[ "$fqdn" != *".${base}" || "$fqdn" == "$base" ]]; then
      log_warn "Skipping DNS auto-record for '${fqdn}' (outside root zone '${base}')."
      continue
    fi
    rel="${fqdn%."${base}"}"
    [[ -n "$rel" && "$rel" != "@" ]] || continue
    if [[ "$seen" != *" ${fqdn} "* ]]; then
      seen+="${fqdn} "
      printf '%s\n' "$fqdn"
    fi
  done
  return 0
}

dns_records_expected_signature() {
  dns_records_applicable || return 1
  local ts_ip=""
  ts_ip="$(resolve_tailscale_ip 2>/dev/null || true)"
  [[ -n "$ts_ip" ]] || return 1

  local provider=""
  provider="$(traefik_effective_dns_provider)"
  local base="${BASE_DOMAIN%.}"
  local fqdns_csv=""
  fqdns_csv="$(dns_collect_target_subdomains | paste -sd ',' -)"
  [[ -n "$fqdns_csv" ]] || return 1

  printf '%s|%s|%s|%s\n' "$provider" "$base" "$ts_ip" "$fqdns_csv"
}

dns_records_check() {
  dns_records_applicable || return 1
  local state_file=""
  state_file="$(dns_records_state_file)"
  [[ -f "$state_file" ]] || return 1

  local expected="" actual=""
  expected="$(dns_records_expected_signature 2>/dev/null || true)"
  [[ -n "$expected" ]] || return 1
  actual="$(head -n 1 "$state_file" 2>/dev/null || true)"
  [[ "$actual" == "$expected" ]]
}

dns_records_status() {
  if ! dns_records_applicable; then
    return 0
  fi
  local provider="" ts_ip="" fqdns_csv=""
  provider="$(traefik_effective_dns_provider)"
  ts_ip="$(resolve_tailscale_ip 2>/dev/null || printf '<TAILSCALE_IP>')"
  fqdns_csv="$(dns_collect_target_subdomains 2>/dev/null | paste -sd ',' - | sed 's/,/, /g')"
  log_info "Target Tailscale DNS A records (${provider}): ${fqdns_csv} -> ${ts_ip}"
}

_dns_ensure_deps() {
  if (! cmd_exists curl || ! cmd_exists python3 || [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]) && [[ "$(id -u)" -eq 0 ]]; then
    log_info "Installing curl, ca-certificates, and python3 for DNS API provisioning..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates python3 || return 1
  fi
  if ! cmd_exists curl || ! cmd_exists python3; then
    log_err "curl and python3 are required for automatic DNS A record provisioning."
    return 1
  fi
  return 0
}

# _dns_api_request <method> <url> <bearer_token> [json_payload_file]
_dns_api_request() {
  local method="$1"
  local url="$2"
  local token="$3"
  local payload_file="${4:-}"

  _DNS_LAST_BODY=""
  _DNS_LAST_STATUS=""

  local tmp_dir="${TMPDIR:-/tmp}"
  local cfg_file="" resp_file=""
  cfg_file="$(mktemp "${tmp_dir}/.vps_dns_curl.XXXXXX")" || return 1
  resp_file="$(mktemp "${tmp_dir}/.vps_dns_resp.XXXXXX")" || { rm -f "$cfg_file"; return 1; }
  chmod 600 "$cfg_file" "$resp_file" || { rm -f "$cfg_file" "$resp_file"; return 1; }

  local esc_tok="${token//\\/\\\\}"
  esc_tok="${esc_tok//\"/\\\"}"
  {
    printf 'header = "Authorization: Bearer %s"\n' "$esc_tok"
    printf 'header = "Accept: application/json"\n'
    if [[ -n "$payload_file" ]]; then
      printf 'header = "Content-Type: application/json"\n'
    fi
  } > "$cfg_file"

  local curl_args=(-sS --max-time 30 -X "$method" -K "$cfg_file" -o "$resp_file" -w '%{http_code}')
  if [[ -n "$payload_file" ]]; then
    curl_args+=(--data-binary "@${payload_file}")
  fi

  local status=""
  status="$(curl "${curl_args[@]}" "$url" 2>/dev/null || printf '000')"
  _DNS_LAST_STATUS="$status"
  _DNS_LAST_BODY="$(cat "$resp_file" 2>/dev/null || true)"
  rm -f "$cfg_file" "$resp_file"

  if [[ "$status" == "401" || "$status" == "403" ]]; then
    _DNS_AUTH_FAILED=1
  fi

  [[ "$status" =~ ^2[0-9][0-9]$ ]]
}

dns_sync_hostinger_records() {
  local base="$1"
  local ts_ip="$2"
  local token="$3"
  shift 3
  local fqdns=("$@")

  local zone_url="${HOSTINGER_API_BASE_URL%/}/api/dns/v1/zones/${base}"
  if ! _dns_api_request "GET" "$zone_url" "$token"; then
    log_err "Hostinger DNS API GET failed for '${base}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
    return 1
  fi

  local tmp_dir="${TMPDIR:-/tmp}"
  local zone_file="" payload_file=""
  zone_file="$(mktemp "${tmp_dir}/.vps_hst_zone.XXXXXX")" || return 1
  payload_file="$(mktemp "${tmp_dir}/.vps_hst_put.XXXXXX")" || { rm -f "$zone_file"; return 1; }
  chmod 600 "$zone_file" "$payload_file" || { rm -f "$zone_file" "$payload_file"; return 1; }
  printf '%s' "$_DNS_LAST_BODY" > "$zone_file"

  local plan_out=""
  local plan_rc=0
  plan_out="$(python3 - "$zone_file" "$payload_file" "$base" "$ts_ip" "$DNS_AUTO_RECORD_TTL" "${fqdns[@]}" <<'PY'
import json, sys

zone_path, out_path, base, ts_ip, ttl_str, *fqdns = sys.argv[1:]
ttl = int(ttl_str)

with open(zone_path, "r", encoding="utf-8") as f:
    zone = json.load(f)

if isinstance(zone, dict) and "zone" in zone and isinstance(zone["zone"], list):
    records_list = zone["zone"]
elif isinstance(zone, list):
    records_list = zone
else:
    print("INVALID_RESPONSE", end="")
    sys.exit(3)

to_update = []
suffix = "." + base
for fqdn in fqdns:
    if not fqdn.endswith(suffix):
        continue
    rel = fqdn[:-len(suffix)]
    if not rel or rel == "@":
        continue

    has_cname = any(
        isinstance(item, dict)
        and item.get("name") == rel
        and str(item.get("type", "")).upper() == "CNAME"
        for item in records_list
    )
    if has_cname:
        print(f"CNAME_CONFLICT:{fqdn}", end="")
        sys.exit(2)

    matching_a = [
        item for item in records_list
        if isinstance(item, dict)
        and item.get("name") == rel
        and str(item.get("type", "")).upper() == "A"
    ]
    active_ips = []
    for item in matching_a:
        for r in item.get("records") or []:
            if isinstance(r, dict) and not r.get("is_disabled", False):
                active_ips.append(str(r.get("content", "")).strip())

    if len(matching_a) == 1 and active_ips == [ts_ip]:
        continue
    to_update.append(rel)

if not to_update:
    print("UP_TO_DATE", end="")
    sys.exit(0)

payload = {
    "overwrite": True,
    "zone": [
        {
            "name": rel,
            "type": "A",
            "ttl": ttl,
            "records": [{"content": ts_ip}],
        }
        for rel in to_update
    ],
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(payload, f)

print("UPDATE:" + ",".join(f"{r}.{base}" for r in to_update), end="")
PY
)" || plan_rc=$?

  rm -f "$zone_file"

  if [[ "$plan_rc" -ne 0 ]]; then
    rm -f "$payload_file"
    if [[ "$plan_out" == CNAME_CONFLICT:* ]]; then
      local conflict_fqdn="${plan_out#CNAME_CONFLICT:}"
      log_err "Hostinger DNS conflict: '${conflict_fqdn}' already has a CNAME record. Remove the CNAME in hPanel before creating an A record."
    else
      log_err "Failed to parse Hostinger DNS zone response for '${base}' (${plan_out})."
    fi
    return 1
  fi

  if [[ "$plan_out" == "UP_TO_DATE" ]]; then
    rm -f "$payload_file"
    log_ok "Hostinger DNS A records (${fqdns[*]} -> ${ts_ip}) are already up to date."
    return 0
  fi

  local updated_list="${plan_out#UPDATE:}"
  if ! _dns_api_request "POST" "${zone_url}/validate" "$token" "$payload_file"; then
    rm -f "$payload_file"
    log_err "Hostinger DNS zone validation failed for '${base}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
    return 1
  fi

  if ! _dns_api_request "PUT" "$zone_url" "$token" "$payload_file"; then
    rm -f "$payload_file"
    log_err "Hostinger DNS PUT failed for '${base}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
    return 1
  fi

  rm -f "$payload_file"
  log_ok "Provisioned Hostinger Tailscale DNS A records (${updated_list} -> ${ts_ip})."
  return 0
}

dns_sync_cloudflare_records() {
  local base="$1"
  local ts_ip="$2"
  local token="$3"
  shift 3
  local fqdns=("$@")

  local api_root="${CF_API_BASE_URL%/}"
  if ! _dns_api_request "GET" "${api_root}/zones?name=${base}&status=active" "$token"; then
    log_err "Cloudflare zones lookup failed for '${base}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
    return 1
  fi

  local tmp_dir="${TMPDIR:-/tmp}"
  local resp_json_file=""
  resp_json_file="$(mktemp "${tmp_dir}/.vps_cf_resp.XXXXXX")" || return 1
  chmod 600 "$resp_json_file" || { rm -f "$resp_json_file"; return 1; }
  printf '%s' "$_DNS_LAST_BODY" > "$resp_json_file"

  local zone_id=""
  zone_id="$(python3 - "$resp_json_file" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        d = json.load(f)
    if d.get("success") and d.get("result"):
        print(d["result"][0].get("id", ""))
except Exception:
    pass
PY
)"
  rm -f "$resp_json_file"

  if [[ -z "$zone_id" ]]; then
    log_err "Cloudflare active zone not found for '${base}'. Check CF_DNS_API_TOKEN permissions (Zone:Read, DNS:Edit)."
    return 1
  fi

  local fqdn=""
  for fqdn in "${fqdns[@]}"; do
    if ! _dns_api_request "GET" "${api_root}/zones/${zone_id}/dns_records?type=A&name=${fqdn}" "$token"; then
      log_err "Cloudflare DNS record lookup failed for '${fqdn}' (HTTP ${_DNS_LAST_STATUS})."
      return 1
    fi

    resp_json_file="$(mktemp "${tmp_dir}/.vps_cf_resp.XXXXXX")" || return 1
    chmod 600 "$resp_json_file" || { rm -f "$resp_json_file"; return 1; }
    printf '%s' "$_DNS_LAST_BODY" > "$resp_json_file"

    local state_info=""
    state_info="$(python3 - "$resp_json_file" "$ts_ip" <<'PY'
import json, sys
resp_path, ts_ip = sys.argv[1], sys.argv[2]
with open(resp_path, "r", encoding="utf-8") as f:
    d = json.load(f)
res = d.get("result") or []
if not res:
    print("MISSING")
elif len(res) == 1 and res[0].get("content") == ts_ip and res[0].get("proxied") is False:
    print("OK")
else:
    print("UPDATE:" + str(res[0].get("id", "")))
PY
)" || { rm -f "$resp_json_file"; return 1; }
    rm -f "$resp_json_file"

    if [[ "$state_info" == "OK" ]]; then
      log_ok "Cloudflare DNS A record ${fqdn} -> ${ts_ip} (DNS-only) already up to date."
      continue
    fi

    local payload_file=""
    payload_file="$(mktemp "${tmp_dir}/.vps_cf_rec.XXXXXX")" || return 1
    chmod 600 "$payload_file" || { rm -f "$payload_file"; return 1; }
    python3 - "$payload_file" "$fqdn" "$ts_ip" "$DNS_AUTO_RECORD_TTL" <<'PY'
import json, sys
out_path, fqdn, ts_ip, ttl_str = sys.argv[1:]
with open(out_path, "w", encoding="utf-8") as f:
    json.dump({
        "type": "A",
        "name": fqdn,
        "content": ts_ip,
        "ttl": int(ttl_str),
        "proxied": False,
    }, f)
PY

    if [[ "$state_info" == "MISSING" ]]; then
      if _dns_api_request "GET" "${api_root}/zones/${zone_id}/dns_records?type=CNAME&name=${fqdn}" "$token"; then
        resp_json_file="$(mktemp "${tmp_dir}/.vps_cf_resp.XXXXXX")" || { rm -f "$payload_file"; return 1; }
        chmod 600 "$resp_json_file" || { rm -f "$payload_file" "$resp_json_file"; return 1; }
        printf '%s' "$_DNS_LAST_BODY" > "$resp_json_file"
        local has_cname=""
        has_cname="$(python3 - "$resp_json_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
print("1" if (d.get("result") or []) else "0")
PY
)" || has_cname="0"
        rm -f "$resp_json_file"
        if [[ "$has_cname" == "1" ]]; then
          rm -f "$payload_file"
          log_err "Cloudflare DNS conflict: '${fqdn}' already has a CNAME record. Remove it before creating an A record."
          return 1
        fi
      fi

      if ! _dns_api_request "POST" "${api_root}/zones/${zone_id}/dns_records" "$token" "$payload_file"; then
        rm -f "$payload_file"
        log_err "Cloudflare DNS POST failed for '${fqdn}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
        return 1
      fi
      rm -f "$payload_file"
      log_ok "Created Cloudflare DNS A record ${fqdn} -> ${ts_ip} (DNS-only / grey cloud)."
    else
      local rec_id="${state_info#UPDATE:}"
      if ! _dns_api_request "PUT" "${api_root}/zones/${zone_id}/dns_records/${rec_id}" "$token" "$payload_file"; then
        rm -f "$payload_file"
        log_err "Cloudflare DNS PUT failed for '${fqdn}' (HTTP ${_DNS_LAST_STATUS}): ${_DNS_LAST_BODY}"
        return 1
      fi
      rm -f "$payload_file"
      log_ok "Updated Cloudflare DNS A record ${fqdn} -> ${ts_ip} (DNS-only / grey cloud)."
    fi
  done

  return 0
}

dns_records_apply() {
  if ! dns_records_applicable; then
    log_skip "DNS auto-records — custom domain with Hostinger/Cloudflare provider is not active."
    return 0
  fi

  local ts_ip=""
  if ! ts_ip="$(resolve_tailscale_ip)"; then
    log_err "Cannot provision Tailscale DNS A records: valid Tailscale IPv4 (100.64.0.0/10) not found."
    return 1
  fi

  _dns_ensure_deps || return 1

  local provider=""
  provider="$(traefik_effective_dns_provider)"
  local base="${BASE_DOMAIN%.}"
  local token="" _load_fn="load_env_var"
  if declare -F load_compose_env_var >/dev/null 2>&1; then
    _load_fn="load_compose_env_var"
  fi

  if [[ "$provider" == "hostinger" ]]; then
    token="${HOSTINGER_API_TOKEN:-}"
    if [[ -z "$token" && -f "${TRAEFIK_ENV_FILE:-}" ]]; then
      token="$("$_load_fn" "HOSTINGER_API_TOKEN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$token" || "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      local prev_tok="$token"
      HOSTINGER_API_TOKEN=""
      token="$(prompt_secret_or_env HOSTINGER_API_TOKEN "Hostinger API Token (hPanel -> Profile -> API${prev_tok:+; Enter to keep existing})" "$prev_tok")"
      if [[ -n "$token" ]]; then
        _traefik_persist_master_var "HOSTINGER_API_TOKEN" "$token"
        if [[ -f "${TRAEFIK_ENV_FILE:-}" ]]; then
          if declare -F set_compose_env_var >/dev/null 2>&1; then
            set_compose_env_var "HOSTINGER_API_TOKEN" "$token" "$TRAEFIK_ENV_FILE" || true
          else
            set_env_var "HOSTINGER_API_TOKEN" "$token" "$TRAEFIK_ENV_FILE" || true
          fi
        fi
      fi
    fi
    if [[ -z "$token" ]]; then
      log_err "HOSTINGER_API_TOKEN is empty; cannot provision Hostinger DNS A records."
      return 1
    fi
  else
    token="${CF_DNS_API_TOKEN:-}"
    if [[ -z "$token" && -f "${TRAEFIK_ENV_FILE:-}" ]]; then
      token="$("$_load_fn" "CF_DNS_API_TOKEN" "$TRAEFIK_ENV_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$token" || "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      local prev_tok="$token"
      CF_DNS_API_TOKEN=""
      token="$(prompt_secret_or_env CF_DNS_API_TOKEN "Cloudflare DNS API Token (Zone:DNS:Edit${prev_tok:+; Enter to keep existing})" "$prev_tok")"
      if [[ -n "$token" ]]; then
        _traefik_persist_master_var "CF_DNS_API_TOKEN" "$token"
        if [[ -f "${TRAEFIK_ENV_FILE:-}" ]]; then
          if declare -F set_compose_env_var >/dev/null 2>&1; then
            set_compose_env_var "CF_DNS_API_TOKEN" "$token" "$TRAEFIK_ENV_FILE" || true
          else
            set_env_var "CF_DNS_API_TOKEN" "$token" "$TRAEFIK_ENV_FILE" || true
          fi
        fi
      fi
    fi
    if [[ -z "$token" ]]; then
      log_err "CF_DNS_API_TOKEN is empty; cannot provision Cloudflare DNS A records."
      return 1
    fi
  fi

  local fqdns=()
  local line=""
  while IFS= read -r line; do
    [[ -n "$line" ]] && fqdns+=("$line")
  done < <(dns_collect_target_subdomains)

  if [[ "${#fqdns[@]}" -eq 0 ]]; then
    log_warn "No target subdomains under '${base}' found for DNS provisioning."
    return 0
  fi

  _DNS_AUTH_FAILED=0
  local rc=0
  if [[ "$provider" == "hostinger" ]]; then
    dns_sync_hostinger_records "$base" "$ts_ip" "$token" "${fqdns[@]}" || rc=$?
  else
    dns_sync_cloudflare_records "$base" "$ts_ip" "$token" "${fqdns[@]}" || rc=$?
  fi

  if [[ "$rc" -ne 0 ]]; then
    if [[ "$_DNS_AUTH_FAILED" -eq 1 ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      if [[ "$provider" == "hostinger" ]]; then
        HOSTINGER_API_TOKEN=""
      else
        CF_DNS_API_TOKEN=""
      fi
    fi
    return "$rc"
  fi

  local sig="" state_file=""
  sig="$(dns_records_expected_signature 2>/dev/null || true)"
  state_file="$(dns_records_state_file)"
  if [[ -n "$sig" && "$DRY_RUN" != "1" ]]; then
    mkdir -p "$(dirname "$state_file")" || true
    printf '%s\n' "$sig" > "$state_file"
    chmod 600 "$state_file" 2>/dev/null || true
  fi
  return 0
}

# Called inline after custom-domain DNS-01 configuration in 02_traefik.sh / 03_traefik_hardening.sh.
# Never aborts the caller if DNS API is skipped or fails.
traefik_maybe_sync_dns_records() {
  dns_records_applicable || return 0
  if dns_records_check; then
    return 0
  fi

  local provider="" provider_label="" ts_ip="" fqdns_csv=""
  provider="$(traefik_effective_dns_provider)"
  if [[ "$provider" == "hostinger" ]]; then
    provider_label="Hostinger"
  else
    provider_label="Cloudflare"
  fi
  ts_ip="$(resolve_tailscale_ip 2>/dev/null || true)"
  if [[ -z "$ts_ip" ]]; then
    log_warn "Tailscale IPv4 not yet active — skipping automatic ${provider_label} DNS A record creation for now (run '--only dns-records' once Tailscale is up)."
    return 0
  fi

  fqdns_csv="$(dns_collect_target_subdomains | paste -sd ',' - | sed 's/,/, /g')"
  [[ -n "$fqdns_csv" ]] || return 0

  if ! prompt_yn_or_env \
    "ENABLE_DNS_AUTO_RECORDS" \
    "Automatically create/update Tailscale DNS A records (${fqdns_csv} -> ${ts_ip}) via ${provider_label} API?" \
    "Skip if you prefer to add the A records manually in ${provider_label}."; then
    _DNS_SYNC_DECLINED_THIS_RUN=1
    return 0
  fi

  if [[ "${ENABLE_DNS_AUTO_RECORDS:-ask}" == "ask" ]]; then
    _traefik_persist_master_var "ENABLE_DNS_AUTO_RECORDS" "yes"
  fi

  log_run "Provisioning Tailscale DNS A records via ${provider_label} API"
  if run_with_retry "${provider_label} DNS A record sync" dns_records_apply; then
    log_ok "Tailscale DNS A records synced via ${provider_label}."
  else
    log_warn "${provider_label} DNS A record sync did not complete — you can retry later with: sudo config --only dns-records"
  fi
  return 0
}

run_block_dns_records() {
  if [[ "${_DNS_SYNC_DECLINED_THIS_RUN:-0}" == "1" && -z "${ONLY_MODULES:-}" ]]; then
    return 0
  fi
  if ! dns_records_applicable; then
    if [[ -n "${ONLY_MODULES:-}" ]]; then
      log_section "Phase 2: Tailscale DNS A Records"
      log_skip "Tailscale DNS A records — custom domain with Hostinger or Cloudflare DNS provider is not configured."
      COUNT_SKIP=$((COUNT_SKIP + 1))
    fi
    return 0
  fi

  log_section "Phase 2: Tailscale DNS A Records"

  local provider="" provider_label="" ts_ip="" fqdns_csv=""
  provider="$(traefik_effective_dns_provider)"
  if [[ "$provider" == "hostinger" ]]; then
    provider_label="Hostinger"
  else
    provider_label="Cloudflare"
  fi
  ts_ip="$(resolve_tailscale_ip 2>/dev/null || printf '<TAILSCALE_IP>')"
  fqdns_csv="$(dns_collect_target_subdomains 2>/dev/null | paste -sd ',' - | sed 's/,/, /g')"

  run_check_or_prompt_env \
    "ENABLE_DNS_AUTO_RECORDS" \
    "Tailscale DNS A records on ${provider_label} (${fqdns_csv} -> ${ts_ip})" \
    dns_records_check \
    dns_records_status \
    "Automatically create/update Tailscale DNS A records (${fqdns_csv} -> ${ts_ip}) via ${provider_label} API?" \
    "Skip if you manage DNS A records manually." \
    dns_records_apply
}
