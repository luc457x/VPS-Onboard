#!/usr/bin/env bash
# Phase 5 Block 1: Restic Setup, Cloudflare R2 Repo Init, Backup & Restore Scripts
# - Installs restic if missing
# - Deploys /srv/infra/backup/{excludes.txt,run-backup.sh,restore-runbook.sh}
# - Initializes encrypted Restic repository when R2 credentials are configured

BACKUP_DIR="${BACKUP_DIR:-${SRV_ROOT:-/srv}/infra/backup}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"

restic_setup_check() {
  cmd_exists restic || return 1
  [[ -f "${BACKUP_DIR}/excludes.txt" ]] || return 1
  [[ -x "${BACKUP_DIR}/run-backup.sh" ]] || return 1
  [[ -x "${BACKUP_DIR}/restore-runbook.sh" ]] || return 1
  return 0
}

restic_setup_status() {
  if ! cmd_exists restic; then
    log_info "Package 'restic' is not installed."
  else
    log_info "Backup scripts in ${BACKUP_DIR} are not yet deployed."
  fi
}

restic_setup_apply() {
  if ! cmd_exists restic; then
    log_info "Installing restic..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq restic || return 1
  fi

  local srv_root="${SRV_ROOT:-/srv}"
  mkdir -p "$BACKUP_DIR" "$(dirname "$BACKUP_LOG_FILE")" || return 1
  touch "$BACKUP_LOG_FILE" || return 1

  cat > "${BACKUP_DIR}/excludes.txt" <<EOF
${srv_root}/openbot
${srv_root}/data/jev/models
${srv_root}/data/redis
${srv_root}/infra/prometheus/data
/var/lib/docker
EOF
  chmod 644 "${BACKUP_DIR}/excludes.txt"

  cat > "${BACKUP_DIR}/run-backup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
SRV_ROOT="${SRV_ROOT:-/srv}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"
EXCLUDES_FILE="${EXCLUDES_FILE:-${SCRIPT_DIR}/excludes.txt}"
STAGING_DIR="/tmp/vps-backup-staging"

_parse_env_value() {
  local raw="$1"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  [[ -z "$raw" ]] && { printf ''; return 0; }
  local first_char="${raw:0:1}"
  if [[ "$first_char" == '"' || "$first_char" == "'" ]]; then
    local rest="${raw:1}"
    local val="" i=0 len="${#rest}" ch=""
    while (( i < len )); do
      ch="${rest:$i:1}"
      [[ "$ch" == "$first_char" ]] && break
      val+="$ch"
      i=$((i + 1))
    done
    printf '%s' "$val"
    return 0
  fi
  [[ "$raw" == \#* ]] && { printf ''; return 0; }
  raw="${raw%%[[:space:]]#*}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  printf '%s' "$raw"
}

load_env_file_safe() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  local raw_line="" line="" key="" raw_val="" val=""
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      raw_val="${BASH_REMATCH[2]}"
      val="$(_parse_env_value "$raw_val")"
      if [[ -z "${!key+x}" ]]; then
        printf -v "$key" '%s' "$val"
        export "$key"
      fi
    fi
  done < "$file"
}

load_env_file_safe "$ENV_FILE"

export RESTIC_PASSWORD="${RESTIC_PASSWORD:-}"
if [[ -z "$RESTIC_PASSWORD" ]]; then
  printf '[ERR] RESTIC_PASSWORD is not set.\n' >&2
  exit 1
fi

if [[ -z "${RESTIC_REPOSITORY:-}" ]]; then
  if [[ -z "${R2_ACCOUNT_ID:-}" || -z "${R2_BUCKET:-}" || -z "${R2_ACCESS_KEY_ID:-}" || -z "${R2_SECRET_ACCESS_KEY:-}" ]]; then
    printf '[ERR] Missing Cloudflare R2 credentials (R2_ACCOUNT_ID, R2_BUCKET, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY).\n' >&2
    exit 1
  fi
  export AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"
  export AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"
  export RESTIC_REPOSITORY="s3:https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${R2_BUCKET}"
else
  export AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID:-${AWS_ACCESS_KEY_ID:-}}"
  export AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY:-${AWS_SECRET_ACCESS_KEY:-}}"
  export RESTIC_REPOSITORY
fi

cleanup() {
  rm -rf "$STAGING_DIR"
}
trap cleanup EXIT

rm -rf "$STAGING_DIR"
mkdir -p "$STAGING_DIR"
chmod 700 "$STAGING_DIR"

if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'postgres'; then
  docker exec postgres pg_dumpall -U "${POSTGRES_SUPERUSER:-postgres}" --clean --if-exists > "${STAGING_DIR}/pg_dumpall.sql"
fi

candidates=(
  "${STAGING_DIR}/pg_dumpall.sql"
  "${ENV_FILE}"
  "${SRV_ROOT}/infra/.env"
  "${SRV_ROOT}/traefik/.env"
  "${SRV_ROOT}/traefik/acme/acme.json"
  "${SRV_ROOT}/traefik/conf"
  "${SRV_ROOT}/traefik/dynamic"
  "${SRV_ROOT}/infra/pihole/etc-pihole"
  "${SRV_ROOT}/infra/pihole/etc-dnsmasq.d"
  "${SRV_ROOT}/infra/prometheus/prometheus.yml"
  "${SRV_ROOT}/infra/prometheus/docker-compose.yml"
  "${SRV_ROOT}/data/jev/docker-compose.yml"
  "/etc/docker/daemon.json"
  "/etc/fstab"
  "/etc/fail2ban/jail.d"
)

targets=()
declare -A seen=()
for p in "${candidates[@]}"; do
  if [[ -e "$p" && -z "${seen[$p]+x}" ]]; then
    targets+=("$p")
    seen["$p"]=1
  fi
done

if [[ "${#targets[@]}" -eq 0 ]]; then
  printf '[WARN] No backup target paths exist yet.\n' >&2
  exit 0
fi

restic backup --exclude-file "$EXCLUDES_FILE" "${targets[@]}"

restic forget \
  --keep-daily "${BACKUP_KEEP_DAILY:-7}" \
  --keep-weekly "${BACKUP_KEEP_WEEKLY:-4}" \
  --keep-monthly "${BACKUP_KEEP_MONTHLY:-3}" \
  --prune

stats_json="$(restic stats --mode raw-data --json)"
total_bytes=""
if command -v python3 >/dev/null 2>&1; then
  total_bytes="$(printf '%s' "$stats_json" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("total_size", 0)))')"
elif command -v jq >/dev/null 2>&1; then
  total_bytes="$(printf '%s' "$stats_json" | jq -r '.total_size // 0')"
else
  total_bytes="$(printf '%s' "$stats_json" | grep -Eo '"total_size"[[:space:]]*:[[:space:]]*[0-9]+' | head -n 1 | grep -Eo '[0-9]+' || printf '0')"
fi

r2_max_gb="${R2_MAX_GB:-8}"
max_bytes=$((r2_max_gb * 1073741824))

if [[ "${total_bytes:-0}" -gt "$max_bytes" ]]; then
  msg="[CRITICAL] Restic repository size (${total_bytes} bytes) exceeds R2_MAX_GB=${r2_max_gb} GiB (${max_bytes} bytes). Running emergency prune."
  printf '%s %s\n' "$(date -Is)" "$msg" | tee -a "$BACKUP_LOG_FILE" >&2
  restic forget --keep-daily 3 --keep-weekly 1 --keep-monthly 1 --prune || true
  exit 1
fi

printf '%s [OK] Backup completed cleanly (raw-data size: %s bytes / limit: %s bytes).\n' \
  "$(date -Is)" "${total_bytes:-0}" "$max_bytes" >> "$BACKUP_LOG_FILE"
EOF
  chmod 700 "${BACKUP_DIR}/run-backup.sh"

  cat > "${BACKUP_DIR}/restore-runbook.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

# 1. Export Cloudflare R2 & Restic environment
export RESTIC_REPOSITORY="s3:https://<R2_ACCOUNT_ID>.r2.cloudflarestorage.com/<R2_BUCKET>"
export AWS_ACCESS_KEY_ID="<R2_ACCESS_KEY_ID>"
export AWS_SECRET_ACCESS_KEY="<R2_SECRET_ACCESS_KEY>"
export RESTIC_PASSWORD="<RESTIC_PASSWORD>"

# 2. Restore latest snapshot to temporary staging area
mkdir -p /tmp/restore
restic restore latest --target /tmp/restore

# 3. Restore secrets, configuration files, and certificates with strict permissions
install -m 600 /tmp/restore/srv/infra/.env /srv/infra/.env
install -m 600 /tmp/restore/srv/traefik/acme/acme.json /srv/traefik/acme/acme.json
cp -a /tmp/restore/srv/traefik/conf/. /srv/traefik/conf/
cp -a /tmp/restore/srv/traefik/dynamic/. /srv/traefik/dynamic/
cp -a /tmp/restore/srv/infra/pihole/etc-dnsmasq.d/. /srv/infra/pihole/etc-dnsmasq.d/
mkdir -p /srv/infra/prometheus/data /srv/data/jev/models
cp -a /tmp/restore/srv/infra/prometheus/prometheus.yml /srv/infra/prometheus/prometheus.yml
cp -a /tmp/restore/srv/infra/prometheus/docker-compose.yml /srv/infra/prometheus/docker-compose.yml
cp -a /tmp/restore/srv/data/jev/docker-compose.yml /srv/data/jev/docker-compose.yml

# 4. Bring up core data layer & ingest database dump
docker compose -f /srv/data/postgres/docker-compose.yml up -d
echo "Waiting for postgres to become healthy..."
docker compose -f /srv/data/postgres/docker-compose.yml exec -T postgres sh -c 'until pg_isready -U postgres; do sleep 2; done'
cat /tmp/restore/tmp/vps-backup-staging/pg_dumpall.sql | docker exec -i postgres psql -U postgres

# 5. Bring up remaining infrastructure and application stacks
docker compose -f /srv/traefik/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/pihole/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/prometheus/docker-compose.yml up -d
docker compose -f /srv/data/redis/docker-compose.yml up -d
docker compose -f /srv/windmill/docker-compose.yml up -d
docker compose -f /srv/data/jev/docker-compose.yml up -d
docker compose -f /srv/openbot/docker-compose.yml up -d

# 6. Cleanup
rm -rf /tmp/restore
echo "Disaster recovery restore completed successfully."
EOF
  chmod 700 "${BACKUP_DIR}/restore-runbook.sh"

  if [[ -n "${R2_ACCOUNT_ID:-}" && -n "${R2_BUCKET:-}" && -n "${R2_ACCESS_KEY_ID:-}" && -n "${R2_SECRET_ACCESS_KEY:-}" && -n "${RESTIC_PASSWORD:-}" ]]; then
    export AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"
    export AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"
    export RESTIC_REPOSITORY="${RESTIC_REPOSITORY:-s3:https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${R2_BUCKET}}"
    export RESTIC_PASSWORD
    if ! restic snapshots >/dev/null 2>&1; then
      restic init || return 1
      log_ok "Initialized encrypted Restic repository at ${RESTIC_REPOSITORY}."
    else
      log_ok "Restic repository already initialized at ${RESTIC_REPOSITORY}."
    fi
  else
    log_warn "R2 credentials not yet populated in ${ENV_FILE}; skipping 'restic init' (scripts deployed)."
  fi

  return 0
}

run_block_restic_setup() {
  log_section "Phase 5 Block 1: Restic & R2 Backup Setup"

  run_check_or_prompt_env \
    "ENABLE_R2_BACKUP" \
    "Restic R2 backup scripts (${BACKUP_DIR})" \
    restic_setup_check \
    restic_setup_status \
    "Install restic and deploy encrypted Cloudflare R2 backup/restore scripts?" \
    "Skip if offsite backups are managed externally." \
    restic_setup_apply
}
