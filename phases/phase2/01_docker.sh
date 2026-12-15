#!/usr/bin/env bash
# Block 5 / Phase 2 (Blocks 1-3): Docker Engine, `local` Log Driver, and Shared External Networks
# - Checks Docker CLI, Compose plugin, and active docker.service (prompts to install or start if needed)
# - Merges `"log-driver": "local"` (+ log rotation opts) into /etc/docker/daemon.json safely with backup
#   and prompts before restarting docker.service
# - Checks & creates shared external networks (`traefik-net`, `internal-net`) individually

_CURRENT_DOCKER_NET=""

# ---------------------------------------------------------------------------
# 5A / Phase 2 Block 1: Docker Engine, Compose Plugin & Service State
# ---------------------------------------------------------------------------
docker_installed_check() {
  cmd_exists docker && docker compose version >/dev/null 2>&1
}

docker_service_active_check() {
  if has_systemd; then
    systemctl is-active --quiet docker
    return $?
  fi
  cmd_exists docker && docker info >/dev/null 2>&1
}

docker_installed_status() {
  if ! cmd_exists docker; then
    log_info "Docker CLI is NOT installed."
  else
    log_info "Docker CLI is installed, but 'docker compose' plugin is missing."
  fi
}

docker_service_start_apply() {
  if has_systemd; then
    systemctl enable --now docker || return 1
  else
    service_reload_or_restart docker || return 1
  fi
  docker_service_active_check
}

docker_installed_apply() {
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg || return 1

  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc || return 1
  chmod a+r /etc/apt/keyrings/docker.asc

  local codename="trixie"
  if [[ -f /etc/os-release ]]; then
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-trixie}")"
  fi
  local arch
  arch="$(dpkg --print-architecture)"

  cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: ${codename}
Components: stable
Architectures: ${arch}
Signed-By: /etc/apt/keyrings/docker.asc
EOF

  if [[ -f /etc/apt/sources.list.d/docker.list ]]; then
    archive_config_file /etc/apt/sources.list.d/docker.list "docker" || true
    safe_remove_file /etc/apt/sources.list.d/docker.list "replaced by docker.sources" || true
    prune_old_archives "docker" "docker.list" || true
  fi

  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1

  docker_service_start_apply || log_warn "Docker installed, but docker.service could not be started automatically."
  docker compose version >/dev/null 2>&1
}

run_phase2_docker_engine() {
  if docker_installed_check; then
    if docker_service_active_check; then
      log_ok "Docker Engine, Compose plugin & docker.service — already installed and active."
      COUNT_OK=$((COUNT_OK + 1))
      if prompt_reconfigure \
        "Docker Engine & Compose" \
        "Reconfigure / reinstall Docker Engine & Compose plugin?" \
        "Skip (default) to keep current Docker installation untouched."; then
        log_run "Reconfiguring Docker Engine & Compose"
        local prev_reconf="${VPS_RECONFIGURING:-0}"
        export VPS_RECONFIGURING=1
        if run_with_retry "Docker Engine & Docker Compose" docker_installed_apply; then
          export VPS_RECONFIGURING="$prev_reconf"
          log_ok "Docker Engine & Compose — reconfigured."
          COUNT_RUN=$((COUNT_RUN + 1))
        else
          export VPS_RECONFIGURING="$prev_reconf"
          log_warn "Docker Engine & Compose — reconfiguration failed (continuing)."
          COUNT_WARN=$((COUNT_WARN + 1))
        fi
      fi
      return 0
    fi

    log_info "Docker & Compose are installed, but docker.service is inactive."
    if prompt_yes_no \
      "Enable and start docker.service?" \
      "Skip if you manage the Docker daemon manually or are running in a container without systemd."; then
      log_run "Starting docker.service"
      if docker_service_start_apply; then
        log_ok "docker.service — enabled and started."
        COUNT_RUN=$((COUNT_RUN + 1))
      else
        log_warn "docker.service — failed to start (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    else
      log_skip "Start docker.service"
      COUNT_SKIP=$((COUNT_SKIP + 1))
    fi
    return 0
  fi

  run_check_or_prompt \
    "Docker Engine & Docker Compose" \
    docker_installed_check \
    docker_installed_status \
    "Install Docker CE and Docker Compose plugin from official Debian repo?" \
    "Skip if you prefer another container runtime or manual installation." \
    docker_installed_apply
}

# ---------------------------------------------------------------------------
# 5B / Phase 2 Block 2: Docker daemon.json ("log-driver": "local", "userland-proxy": false)
# ---------------------------------------------------------------------------
daemon_json_has_local_driver() {
  [[ -f "$DOCKER_DAEMON_JSON" ]] || return 1
  local desired_driver="${DOCKER_LOG_DRIVER:-local}"

  if cmd_exists python3; then
    python3 - "$DOCKER_DAEMON_JSON" "$desired_driver" <<'PY' >/dev/null 2>&1
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
sys.exit(0 if data.get("log-driver") == sys.argv[2] and data.get("userland-proxy") is False else 1)
PY
    return $?
  fi

  if cmd_exists jq; then
    jq -e --arg drv "$desired_driver" '."log-driver" == $drv and ."userland-proxy" == false' "$DOCKER_DAEMON_JSON" >/dev/null 2>&1
    return $?
  fi

  grep -Eq "\"log-driver\"[[:space:]]*:[[:space:]]*\"${desired_driver}\"" "$DOCKER_DAEMON_JSON" \
    && grep -Eq '"userland-proxy"[[:space:]]*:[[:space:]]*false' "$DOCKER_DAEMON_JSON"
}

daemon_json_status() {
  local live_driver="unknown"
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    live_driver="$(docker info --format '{{.LoggingDriver}}' 2>/dev/null || printf 'unknown')"
  fi
  log_info "Current Docker logging driver: ${live_driver} (default is json-file if unset)"
  if [[ -f "$DOCKER_DAEMON_JSON" ]]; then
    log_info "Current $DOCKER_DAEMON_JSON:"
    sed 's/^/  /' "$DOCKER_DAEMON_JSON"
  else
    log_info "$DOCKER_DAEMON_JSON does not exist yet."
  fi
}

daemon_json_apply() {
  local dir
  dir="$(dirname "$DOCKER_DAEMON_JSON")"
  mkdir -p "$dir" || return 1

  if [[ -f "$DOCKER_DAEMON_JSON" ]]; then
    archive_config_file "$DOCKER_DAEMON_JSON" "docker" inline || return 1
    log_info "Backed up existing $DOCKER_DAEMON_JSON to $_LAST_ARCHIVE_PATH"
  fi

  local desired_driver="${DOCKER_LOG_DRIVER:-local}"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local drv_in=""
    printf 'Docker log-driver [%s]: ' "$desired_driver"
    if IFS= read -r drv_in; then
      drv_in="${drv_in#"${drv_in%%[![:space:]]*}"}"
      drv_in="${drv_in%"${drv_in##*[![:space:]]}"}"
      if [[ -n "$drv_in" ]]; then
        desired_driver="$drv_in"
        export DOCKER_LOG_DRIVER="$desired_driver"
        [[ -f "${ENV_FILE:-}" ]] && set_env_var "DOCKER_LOG_DRIVER" "$desired_driver" "$ENV_FILE" || true
      fi
    fi
  fi
  if cmd_exists python3; then
    python3 - "$DOCKER_DAEMON_JSON" "$desired_driver" <<'PY' || return 1
import json, os, sys

path = sys.argv[1]
driver = sys.argv[2]
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError("daemon.json root must be a JSON object")

data["log-driver"] = driver
data["userland-proxy"] = False
opts = data.get("log-opts")
if not isinstance(opts, dict):
    opts = {}
opts.setdefault("max-size", "10m")
opts.setdefault("max-file", "3")
data["log-opts"] = opts

with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PY
  elif cmd_exists jq; then
    local tmp_json
    tmp_json="$(mktemp)"
    if [[ -s "$DOCKER_DAEMON_JSON" ]]; then
      jq --arg drv "$desired_driver" '. + {"log-driver": $drv, "userland-proxy": false, "log-opts": ((."log-opts" // {}) + {"max-size": ((."log-opts"."max-size") // "10m"), "max-file": ((."log-opts"."max-file") // "3")})}' "$DOCKER_DAEMON_JSON" > "$tmp_json" || {
        rm -f "$tmp_json"
        return 1
      }
    else
      printf '{\n  "log-driver": "%s",\n  "userland-proxy": false,\n  "log-opts": {\n    "max-size": "10m",\n    "max-file": "3"\n  }\n}\n' "$desired_driver" > "$tmp_json"
    fi
    mv "$tmp_json" "$DOCKER_DAEMON_JSON"
  else
    if [[ -s "$DOCKER_DAEMON_JSON" ]]; then
      log_err "Existing $DOCKER_DAEMON_JSON found, but neither python3 nor jq is available to merge JSON safely."
      return 1
    fi
    cat > "$DOCKER_DAEMON_JSON" <<EOF
{
  "log-driver": "${desired_driver}",
  "userland-proxy": false,
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF
  fi

  chmod 644 "$DOCKER_DAEMON_JSON"
  prune_inline_backups "$DOCKER_DAEMON_JSON" || true

  if cmd_exists docker && docker_service_active_check; then
    if prompt_yes_no \
      "Restart docker.service now to apply $DOCKER_DAEMON_JSON?" \
      "Skip to avoid interrupting running containers; restart Docker manually during a maintenance window."; then
      if has_systemd; then
        systemctl restart docker || return 1
      elif cmd_exists service; then
        service docker restart || return 1
      else
        log_warn "Neither systemd nor service manager available; restart dockerd manually."
        return 1
      fi
      log_ok "docker.service restarted."
    else
      log_skip "Docker service restart deferred (daemon.json updated)."
    fi
  fi
  return 0
}

run_phase2_docker_log_driver() {
  run_check_or_prompt \
    "Docker daemon log-driver=local & userland-proxy=false ($DOCKER_DAEMON_JSON)" \
    daemon_json_has_local_driver \
    daemon_json_status \
    "Configure Docker 'log-driver': 'local' (with rotation) and 'userland-proxy': false (preserves real client IPs for Traefik) in $DOCKER_DAEMON_JSON?" \
    "Skip if you require custom log forwarding or want to keep existing daemon.json untouched." \
    daemon_json_apply
}

# ---------------------------------------------------------------------------
# 5C / Phase 2 Block 3: Shared External Docker Networks
# ---------------------------------------------------------------------------
docker_single_network_check() {
  docker network inspect "$_CURRENT_DOCKER_NET" >/dev/null 2>&1
}

docker_single_network_status() {
  case "$_CURRENT_DOCKER_NET" in
    traefik-net)
      log_info "Docker network 'traefik-net' (edge ingress for Traefik) does not exist."
      ;;
    internal-net)
      log_info "Docker network 'internal-net' (isolated backend services: PostgreSQL/pgvector, Redis, Windmill, OpenBot) does not exist."
      ;;
    *)
      log_info "Docker network '${_CURRENT_DOCKER_NET}' does not exist."
      ;;
  esac
}

docker_single_network_apply() {
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && docker_single_network_check; then
    local attached="0"
    attached="$(docker network inspect --format '{{len .Containers}}' "$_CURRENT_DOCKER_NET" 2>/dev/null || printf '0')"
    if [[ "$attached" =~ ^[0-9]+$ && "$attached" -gt 0 ]]; then
      log_ok "Docker network '${_CURRENT_DOCKER_NET}' currently has ${attached} attached container(s) — keeping intact to avoid disrupting running services."
      return 0
    fi
    docker network rm "$_CURRENT_DOCKER_NET" >/dev/null || return 1
  fi
  docker network create "$_CURRENT_DOCKER_NET" >/dev/null
}

run_phase2_docker_networks() {
  if ! (cmd_exists docker && docker info >/dev/null 2>&1); then
    log_skip "Shared Docker networks — Docker daemon is not running or not reachable."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  local networks=("${TRAEFIK_NET_NAME:-traefik-net}" "${INTERNAL_NET_NAME:-internal-net}")
  local net
  for net in "${networks[@]}"; do
    _CURRENT_DOCKER_NET="$net"
    run_check_or_prompt \
      "Docker network '${net}'" \
      docker_single_network_check \
      docker_single_network_status \
      "Create shared external Docker network '${net}'?" \
      "Skip if this Docker network is managed externally by Portainer or another compose stack." \
      docker_single_network_apply
  done
}

run_block_docker() {
  log_section "Docker Engine, Local Log Driver & Shared Networks"
  run_phase2_docker_engine
  run_phase2_docker_log_driver
  run_phase2_docker_networks
}
