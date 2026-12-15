#!/usr/bin/env bash
# Phase 1 Block 8: Tailscale, Tailscale DNS, and Firewall (UFW)
# - Tailscale install & connection check + optional interactive setup
# - Tailscale DNS inspection (/etc/resolv.conf + CorpDNS) + optional enable
# - UFW status check + optional strict allow-list (80/tcp, 443/tcp, tailscale0, 41641/udp, SSH)
#   while keeping port 53 (Pi-hole DNS) closed on public interfaces.

RESOLV_CONF_FILE="${RESOLV_CONF_FILE:-/etc/resolv.conf}"
TAILSCALE_KEYRING_FILE="${TAILSCALE_KEYRING_FILE:-/usr/share/keyrings/tailscale-archive-keyring.gpg}"
TAILSCALE_SOURCES_FILE="${TAILSCALE_SOURCES_FILE:-/etc/apt/sources.list.d/tailscale.sources}"
TAILSCALE_LEGACY_LIST_FILE="${TAILSCALE_LEGACY_LIST_FILE:-/etc/apt/sources.list.d/tailscale.list}"
TAILSCALE_APT_BASE_URL="${TAILSCALE_APT_BASE_URL:-https://pkgs.tailscale.com/stable/debian}"

# ---------------------------------------------------------------------------
# 2A. Tailscale Install & Connection
# ---------------------------------------------------------------------------
tailscale_installed_check() {
  cmd_exists tailscale
}

tailscale_install_status() {
  log_info "Tailscale CLI is not installed on this host."
}

tailscale_install_apply() {
  if ! cmd_exists curl || [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl || return 1
  fi

  local codename="${TAILSCALE_DEBIAN_CODENAME:-}"
  if [[ -z "$codename" ]]; then
    codename="trixie"
    if [[ -f /etc/os-release ]]; then
      codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-trixie}")"
    fi
  fi
  local arch="${TAILSCALE_DEBIAN_ARCH:-}"
  if [[ -z "$arch" ]]; then
    arch="$(dpkg --print-architecture)"
  fi

  local keyring_dir sources_dir tmp_key=""
  keyring_dir="$(dirname "$TAILSCALE_KEYRING_FILE")"
  sources_dir="$(dirname "$TAILSCALE_SOURCES_FILE")"
  install -m 0755 -d "$keyring_dir" "$sources_dir" || return 1

  tmp_key="$(mktemp "${keyring_dir}/.tailscale-keyring.tmp.XXXXXX")" || return 1
  if ! curl -fsSL --max-time 30 "${TAILSCALE_APT_BASE_URL}/${codename}.noarmor.gpg" -o "$tmp_key"; then
    rm -f "$tmp_key"
    log_err "Failed to download Tailscale APT signing key from ${TAILSCALE_APT_BASE_URL}/${codename}.noarmor.gpg."
    return 1
  fi
  if [[ ! -s "$tmp_key" ]]; then
    rm -f "$tmp_key"
    log_err "Downloaded Tailscale APT signing key is empty."
    return 1
  fi
  chmod 0644 "$tmp_key" || { rm -f "$tmp_key"; return 1; }
  mv "$tmp_key" "$TAILSCALE_KEYRING_FILE" || { rm -f "$tmp_key"; return 1; }

  if [[ -f "$TAILSCALE_SOURCES_FILE" ]]; then
    archive_config_file "$TAILSCALE_SOURCES_FILE" "tailscale" || true
  fi
  cat > "$TAILSCALE_SOURCES_FILE" <<EOF
Types: deb
URIs: ${TAILSCALE_APT_BASE_URL}
Suites: ${codename}
Components: main
Architectures: ${arch}
Signed-By: ${TAILSCALE_KEYRING_FILE}
EOF
  chmod 0644 "$TAILSCALE_SOURCES_FILE" || return 1

  if [[ -f "$TAILSCALE_LEGACY_LIST_FILE" ]]; then
    archive_config_file "$TAILSCALE_LEGACY_LIST_FILE" "tailscale" || true
    safe_remove_file "$TAILSCALE_LEGACY_LIST_FILE" "replaced by tailscale.sources" || true
    prune_old_archives "tailscale" "$(basename "$TAILSCALE_LEGACY_LIST_FILE")" || true
  fi

  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tailscale || return 1

  if has_systemd; then
    systemctl enable --now tailscaled || log_warn "Tailscale installed, but tailscaled could not be started automatically."
  fi
  cmd_exists tailscale
}

tailscale_connected_check() {
  cmd_exists tailscale || return 1
  local status_json=""
  status_json="$(tailscale status --json 2>/dev/null)" || return 1
  if printf '%s' "$status_json" | grep -Eq '"BackendState"[[:space:]]*:[[:space:]]*"Running"'; then
    return 0
  fi
  tailscale ip -4 >/dev/null 2>&1
}

tailscale_connected_status() {
  log_info "Current Tailscale connection status:"
  tailscale status 2>&1 | sed 's/^/  /' || true
}

tailscale_connected_apply() {
  local authkey="${TAILSCALE_AUTHKEY:-}"
  if [[ -z "$authkey" ]]; then
    authkey="$(load_env_var "TAILSCALE_AUTHKEY" 2>/dev/null || true)"
  fi
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local new_key=""
    printf 'Tailscale auth key (leave empty to use interactive login / existing key): ' >&2
    if [[ -t 0 ]]; then
      IFS= read -rs new_key || true
      printf '\n' >&2
    else
      IFS= read -r new_key || true
    fi
    if [[ -n "$new_key" ]]; then
      authkey="$new_key"
    fi
  fi
  if [[ -n "$authkey" ]]; then
    log_info "Using TAILSCALE_AUTHKEY..."
    tailscale up --authkey="$authkey" || return 1
  elif ! is_interactive; then
    log_warn "TAILSCALE_AUTHKEY is empty in non-interactive mode — skipping 'tailscale up' to avoid blocking on browser authentication."
    return 1
  else
    tailscale up || return 1
  fi

  case "${TAILSCALE_DISABLE_SNAT:-true}" in
    true|TRUE|yes|YES|1)
      if tailscale set --snat-subnet-routes=false; then
        log_ok "Disabled Tailscale subnet SNAT (--snat-subnet-routes=false) so Docker/Traefik see real Tailscale client IPs."
      else
        log_warn "Could not apply 'tailscale set --snat-subnet-routes=false' (Traefik ipAllowList may see the Docker bridge gateway IP and return 403 Forbidden)."
      fi
      ;;
  esac
}

# ---------------------------------------------------------------------------
# 2B. Tailscale DNS
# ---------------------------------------------------------------------------
tailscale_dns_check() {
  cmd_exists tailscale || return 1
  local prefs=""
  prefs="$(tailscale debug prefs 2>/dev/null)" || return 1
  printf '%s' "$prefs" | grep -Eq '"CorpDNS"[[:space:]]*:[[:space:]]*true'
}

tailscale_dns_status() {
  log_info "Current DNS configuration ($RESOLV_CONF_FILE):"
  if [[ -f "$RESOLV_CONF_FILE" ]]; then
    grep -E '^(nameserver|search|domain)' "$RESOLV_CONF_FILE" | sed 's/^/  /' || log_info "  (no nameserver entries)"
  else
    log_info "  $RESOLV_CONF_FILE not found"
  fi
  local corp_dns=""
  corp_dns="$(tailscale debug prefs 2>/dev/null | grep -E '"CorpDNS"' | head -n 1 || true)"
  log_info "  Tailscale CorpDNS pref: ${corp_dns:-unknown}"
}

tailscale_dns_apply() {
  tailscale set --accept-dns=true
}

# ---------------------------------------------------------------------------
# 2C. Firewall (UFW)
# ---------------------------------------------------------------------------
detect_ssh_ports() {
  local ports=""
  if cmd_exists sshd; then
    ports="$(sshd -T 2>/dev/null | awk '/^port / {print $2}' | sort -u || true)"
  fi
  if [[ -z "$ports" ]]; then
    ports="22"
  fi
  if [[ -n "${SSH_PORT:-}" && "${SSH_PORT}" =~ ^[0-9]+$ ]]; then
    ports="$(printf '%s\n%s\n' "$ports" "$SSH_PORT" | sort -u)"
  fi
  printf '%s\n' "$ports"
}

ufw_check() {
  cmd_exists ufw || return 1
  local out=""
  out="$(ufw status 2>/dev/null)" || return 1
  printf '%s\n' "$out" | grep -q '^Status: active' || return 1
  local p=""
  for p in $(detect_ssh_ports); do
    printf '%s\n' "$out" | grep -Eq "^${p}(/tcp)?([[:space:]]+\(v6\))?[[:space:]]+ALLOW([[:space:]]|$)" || return 1
  done
  return 0
}

ufw_show_status() {
  if ! cmd_exists ufw; then
    log_info "UFW is not installed."
  else
    log_info "Current UFW status:"
    ufw status 2>&1 | sed 's/^/  /' || true
  fi
  local ports
  ports="$(detect_ssh_ports | tr '\n' ' ')"
  log_info "Detected SSH port(s) to preserve: ${ports}"
}

ufw_apply() {
  if ! cmd_exists ufw; then
    log_info "Installing ufw..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ufw || return 1
  fi

  local ssh_ports
  ssh_ports="$(detect_ssh_ports)"

  ufw default deny incoming || return 1
  ufw default allow outgoing || return 1

  local p
  for p in $ssh_ports; do
    ufw allow "${p}/tcp" comment 'SSH' || return 1
  done

  ufw allow 80/tcp comment 'Traefik HTTP' || return 1
  ufw allow 443/tcp comment 'Traefik HTTPS' || return 1
  ufw allow in on tailscale0 comment 'Tailscale VPN interface' || return 1
  ufw allow 41641/udp comment 'Tailscale WireGuard UDP' || return 1

  log_info "Port 53 (Pi-hole DNS) remains closed on public interfaces (reachable only over tailscale0)."

  ufw --force enable || return 1
  ufw status verbose
}

run_block_network_firewall() {
  log_section "Phase 1 Block 8: Tailscale, Tailscale DNS & Firewall (UFW)"

  # 2A. Tailscale install
  run_check_or_prompt \
    "Tailscale installation" \
    tailscale_installed_check \
    tailscale_install_status \
    "Install Tailscale?" \
    "Skip if you use a different VPN or prefer installing Tailscale manually." \
    tailscale_install_apply

  # 2A. Tailscale connection + 2B. Tailscale DNS (only if installed)
  if cmd_exists tailscale; then
    run_check_or_prompt \
      "Tailscale connection" \
      tailscale_connected_check \
      tailscale_connected_status \
      "Run 'tailscale up' to connect this VPS to your tailnet?" \
      "Skip if you prefer to authenticate Tailscale manually later with custom flags." \
      tailscale_connected_apply

    if tailscale_dns_check; then
      log_ok "Tailscale DNS (CorpDNS / --accept-dns=true) — already configured."
      COUNT_OK=$((COUNT_OK + 1))
      if tailscale_connected_check && [[ -f "$RESOLV_CONF_FILE" ]] && ! grep -q '100\.100\.100\.100' "$RESOLV_CONF_FILE"; then
        log_warn "CorpDNS is enabled, but 100.100.100.100 was not seen in $RESOLV_CONF_FILE (check systemd-resolved/resolvconf)."
      fi
      if prompt_reconfigure \
        "Tailscale DNS" \
        "Reconfigure Tailscale DNS (--accept-dns)?" \
        "Skip (default) to keep Tailscale DNS enabled."; then
        local dns_choice=""
        dns_choice="$(prompt_choice \
          "Tailscale DNS options:
  [1] Enable Tailscale DNS (--accept-dns=true)
  [2] Disable Tailscale DNS (--accept-dns=false)
  [3] Skip / keep current setting (default)" \
          "Select option [1/2/3]" \
          "Disable only if you intentionally use host/ISP DNS.")"
        case "$dns_choice" in
          1)
            if tailscale set --accept-dns=true; then
              [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]] && set_env_var "TAILSCALE_ACCEPT_DNS" "yes" "$ENV_FILE" || true
              log_ok "Tailscale DNS — enabled."
              COUNT_RUN=$((COUNT_RUN + 1))
            else
              log_warn "Tailscale DNS — failed (continuing)."
              COUNT_WARN=$((COUNT_WARN + 1))
            fi
            ;;
          2)
            if tailscale set --accept-dns=false; then
              [[ -f "${ENV_FILE:-}" && "$DRY_RUN" != "1" ]] && set_env_var "TAILSCALE_ACCEPT_DNS" "no" "$ENV_FILE" || true
              log_ok "Tailscale DNS — disabled."
              COUNT_RUN=$((COUNT_RUN + 1))
            else
              log_warn "Tailscale DNS — failed (continuing)."
              COUNT_WARN=$((COUNT_WARN + 1))
            fi
            ;;
          *)
            log_skip "Tailscale DNS reconfiguration"
            COUNT_SKIP=$((COUNT_SKIP + 1))
            ;;
        esac
      fi
    else
      tailscale_dns_status
      if prompt_yn_or_env \
        "TAILSCALE_ACCEPT_DNS" \
        "Enable Tailscale DNS (tailscale set --accept-dns=true)?" \
        "Skip if you intentionally use host/ISP DNS or have not yet configured Pi-hole in Tailscale DNS."; then
        log_run "Tailscale DNS (--accept-dns=true)"
        if tailscale_dns_apply; then
          log_ok "Tailscale DNS — enabled."
          COUNT_RUN=$((COUNT_RUN + 1))
        else
          log_warn "Tailscale DNS — failed (continuing)."
          COUNT_WARN=$((COUNT_WARN + 1))
        fi
      else
        log_skip "Tailscale DNS"
        COUNT_SKIP=$((COUNT_SKIP + 1))
      fi
    fi
  else
    log_skip "Tailscale connection & DNS — Tailscale CLI not installed."
    COUNT_SKIP=$((COUNT_SKIP + 1))
  fi

  # 2C. Firewall (UFW)
  run_check_or_prompt_env \
    "ENABLE_UFW" \
    "Firewall (UFW allow-list)" \
    ufw_check \
    ufw_show_status \
    "Configure and enable UFW strict allow-list (SSH, 80/tcp, 443/tcp, tailscale0, 41641/udp)?" \
    "Skip if firewall rules are managed externally outside the VPS (e.g., via the Hostinger panel, which also helps recover access if VPN drops)." \
    ufw_apply
}
