#!/usr/bin/env bash
# Phase 5 Block 1: Restic Setup, Cloudflare R2 Repo Init, Backup & Restore Scripts
# - Installs restic if missing
# - Deploys /srv/infra/backup/{excludes.txt,run-backup.sh,restore-runbook.sh}
# - Initializes encrypted Restic repository when R2 credentials are configured
# - Supports GFS daily -> weekly -> monthly promotion and 4 GiB -> 3 GiB monthly-only cap guard

BACKUP_DIR="${BACKUP_DIR:-${SRV_ROOT:-/srv}/infra/backup}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"
_RESTIC_AUTH_RETRY=0
_RESTIC_REPO_AUTO=0

restic_setup_check() {
  cmd_exists restic || return 1
  [[ -f "${BACKUP_DIR}/excludes.txt" ]] || return 1
  [[ -x "${BACKUP_DIR}/run-backup.sh" ]] || return 1
  grep -Fq 'enforce_repo_size_cap' "${BACKUP_DIR}/run-backup.sh" || return 1
  ! grep -Fq '/tmp/vps-backup-staging' "${BACKUP_DIR}/run-backup.sh" || return 1
  grep -Fq '/run/vps-backup.lock' "${BACKUP_DIR}/run-backup.sh" || return 1
  [[ -x "${BACKUP_DIR}/restore-runbook.sh" ]] || return 1
  return 0
}

restic_setup_status() {
  if ! cmd_exists restic; then
    log_info "Package 'restic' is not installed."
  else
    log_info "Backup scripts in ${BACKUP_DIR} are missing or need update for daily/weekly/monthly rotation."
  fi
}

_restic_trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s\n' "$val"
}

_restic_normalize_r2_account_id() {
  local raw=""
  raw="$(_restic_trim "$1")"
  local stripped="$raw"
  stripped="${stripped#s3:}"
  stripped="${stripped#https://}"
  stripped="${stripped#http://}"
  if [[ "$stripped" =~ ^([^/.]+)\.[Rr]2\.[Cc]loudflarestorage\.com(/.*)?$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  printf '%s\n' "$raw"
}

_restic_validate_r2_credentials() {
  if [[ "${R2_ACCOUNT_ID,,}" == cfat_* ]]; then
    log_err "R2_ACCOUNT_ID looks like a Cloudflare API Token ('cfat_...'), not a Cloudflare Account ID."
    log_info "Find your 32-char hex Account ID in Cloudflare Dashboard -> R2 -> Overview (right sidebar, or the subdomain of your S3 API endpoint)."
    return 1
  fi
  if [[ "$R2_ACCOUNT_ID" =~ [[:space:]/:@] ]]; then
    log_err "R2_ACCOUNT_ID contains invalid hostname characters ('${R2_ACCOUNT_ID}'). Expected the 32-char hex Account ID only."
    return 1
  fi
  if [[ "$R2_ACCOUNT_ID" =~ ^[0-9A-Za-z]{32}$ ]] && ! [[ "$R2_ACCOUNT_ID" =~ ^[0-9a-fA-F]{32}$ ]]; then
    log_err "R2_ACCOUNT_ID ('${R2_ACCOUNT_ID}') is 32 characters but contains non-hex characters (check for typos like 'O' vs '0' or 'l'/'I' vs '1')."
    return 1
  fi

  if [[ "${R2_ACCESS_KEY_ID,,}" == cfat_* ]]; then
    log_err "R2_ACCESS_KEY_ID looks like a Cloudflare API Token ('cfat_...'), not an R2 S3 Access Key ID."
    log_info "Create an R2 API Token in Cloudflare Dashboard -> R2 -> Manage R2 API Tokens -> use the 'Access Key ID' (32-char hex) and 'Secret Access Key' (64-char hex)."
    return 1
  fi
  if [[ "$R2_ACCESS_KEY_ID" =~ ^[0-9A-Za-z]{32}$ ]] && ! [[ "$R2_ACCESS_KEY_ID" =~ ^[0-9a-fA-F]{32}$ ]]; then
    log_err "R2_ACCESS_KEY_ID ('${R2_ACCESS_KEY_ID}') is 32 characters but contains non-hex characters (check for typos like 'O' vs '0' or 'l'/'I' vs '1')."
    return 1
  fi

  if [[ "$R2_BUCKET" =~ [[:space:]/] ]]; then
    log_err "R2_BUCKET ('${R2_BUCKET}') contains invalid characters (spaces or '/')."
    return 1
  fi

  if ! [[ "$R2_ACCOUNT_ID" =~ ^[0-9a-fA-F]{32}$ ]]; then
    log_warn "R2_ACCOUNT_ID ('${R2_ACCOUNT_ID}') is not a standard 32-character hex Cloudflare Account ID."
  fi
  if ! [[ "$R2_ACCESS_KEY_ID" =~ ^[0-9a-fA-F]{32}$ ]]; then
    log_warn "R2_ACCESS_KEY_ID ('${R2_ACCESS_KEY_ID}') is not a standard 32-character hex R2 S3 Access Key ID."
  fi
  return 0
}

_restic_run_probe() {
  local probe_timeout="${RESTIC_PROBE_TIMEOUT:-30}"
  if cmd_exists timeout && [[ "$probe_timeout" =~ ^[1-9][0-9]*$ ]]; then
    timeout -s INT "$probe_timeout" restic "$@"
    return $?
  fi
  restic "$@"
}

_restic_prompt_credentials() {
  if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi

  local missing=0
  if [[ -z "${R2_ACCOUNT_ID:-}" || -z "${R2_BUCKET:-}" || -z "${R2_ACCESS_KEY_ID:-}" || -z "${R2_SECRET_ACCESS_KEY:-}" || -z "${RESTIC_PASSWORD:-}" ]]; then
    missing=1
  fi

  local edit_all=0
  if [[ "${_RESTIC_AUTH_RETRY:-0}" == "1" ]]; then
    _RESTIC_AUTH_RETRY=0
    edit_all=1
    log_info "Re-enter Cloudflare R2 / Restic credentials (press Enter to keep existing value):"
  elif [[ "${VPS_RECONFIGURING:-0}" == "1" && "$missing" -eq 0 ]]; then
    if ! prompt_yes_no \
      "Update Cloudflare R2 / Restic backup credentials in ${ENV_FILE}?" \
      "Skip (default) to keep existing R2 credentials."; then
      return 0
    fi
    edit_all=1
  elif [[ "$missing" -eq 1 ]]; then
    if ! prompt_yes_no \
      "Cloudflare R2 credentials are incomplete in ${ENV_FILE}. Enter the missing values now to initialize the Restic repository?" \
      "Skip to deploy backup scripts only and configure R2 credentials later."; then
      return 0
    fi
  else
    return 0
  fi

  if [[ "$edit_all" -eq 1 ]]; then
    local cur_acc="${R2_ACCOUNT_ID:-}" cur_bkt="${R2_BUCKET:-vps-onboard-backups}"
    local cur_key="${R2_ACCESS_KEY_ID:-}" cur_sec="${R2_SECRET_ACCESS_KEY:-}" cur_pw="${RESTIC_PASSWORD:-}"
    if [[ "${cur_acc,,}" == cfat_* ]]; then
      cur_acc=""
    fi
    if [[ "${cur_key,,}" == cfat_* ]]; then
      cur_key=""
    fi
    R2_ACCOUNT_ID="" R2_BUCKET="" R2_ACCESS_KEY_ID="" R2_SECRET_ACCESS_KEY="" RESTIC_PASSWORD=""

    R2_ACCOUNT_ID="$(prompt_value_or_env R2_ACCOUNT_ID "Cloudflare R2 Account ID (32-char hex from R2 Overview, NOT cfat_ token)" "$cur_acc")"
    R2_BUCKET="$(prompt_value_or_env R2_BUCKET "Cloudflare R2 Bucket name" "$cur_bkt")"
    R2_ACCESS_KEY_ID="$(prompt_value_or_env R2_ACCESS_KEY_ID "Cloudflare R2 Access Key ID (32-char hex S3 Access Key)" "$cur_key")"
    R2_SECRET_ACCESS_KEY="$(prompt_secret_or_env R2_SECRET_ACCESS_KEY "Cloudflare R2 Secret Access Key (64-char hex S3 Secret)${cur_sec:+ (Enter to keep existing)}" "$cur_sec")"
    RESTIC_PASSWORD="$(prompt_secret_or_env RESTIC_PASSWORD "Restic repository encryption password${cur_pw:+ (Enter to keep existing)}" "$cur_pw")"
  else
    R2_ACCOUNT_ID="$(prompt_value_or_env R2_ACCOUNT_ID "Cloudflare R2 Account ID (32-char hex from R2 Overview, NOT cfat_ token)" "")"
    R2_BUCKET="$(prompt_value_or_env R2_BUCKET "Cloudflare R2 Bucket name" "vps-onboard-backups")"
    R2_ACCESS_KEY_ID="$(prompt_value_or_env R2_ACCESS_KEY_ID "Cloudflare R2 Access Key ID (32-char hex S3 Access Key)" "")"
    R2_SECRET_ACCESS_KEY="$(prompt_secret_or_env R2_SECRET_ACCESS_KEY "Cloudflare R2 Secret Access Key (64-char hex S3 Secret)" "")"
    RESTIC_PASSWORD="$(prompt_secret_or_env RESTIC_PASSWORD "Restic repository encryption password" "")"
  fi

  R2_ACCOUNT_ID="$(_restic_trim "${R2_ACCOUNT_ID:-}")"
  R2_BUCKET="$(_restic_trim "${R2_BUCKET:-}")"
  R2_ACCESS_KEY_ID="$(_restic_trim "${R2_ACCESS_KEY_ID:-}")"
  R2_SECRET_ACCESS_KEY="$(_restic_trim "${R2_SECRET_ACCESS_KEY:-}")"
  local norm_acc=""
  norm_acc="$(_restic_normalize_r2_account_id "$R2_ACCOUNT_ID")"
  if [[ "$norm_acc" != "$R2_ACCOUNT_ID" ]]; then
    R2_ACCOUNT_ID="$norm_acc"
    log_info "Extracted Cloudflare R2 Account ID '${R2_ACCOUNT_ID}' from pasted R2 endpoint URL."
  fi

  export R2_ACCOUNT_ID R2_BUCKET R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY RESTIC_PASSWORD
  if [[ -f "${ENV_FILE:-}" ]]; then
    if [[ -n "$R2_ACCOUNT_ID" && "${R2_ACCOUNT_ID,,}" != cfat_* && ! "$R2_ACCOUNT_ID" =~ [[:space:]/:@] ]]; then
      set_env_var "R2_ACCOUNT_ID" "$R2_ACCOUNT_ID" "$ENV_FILE" || true
    fi
    [[ -n "$R2_BUCKET" && ! "$R2_BUCKET" =~ [[:space:]/] ]] && set_env_var "R2_BUCKET" "$R2_BUCKET" "$ENV_FILE" || true
    if [[ -n "$R2_ACCESS_KEY_ID" && "${R2_ACCESS_KEY_ID,,}" != cfat_* ]]; then
      set_env_var "R2_ACCESS_KEY_ID" "$R2_ACCESS_KEY_ID" "$ENV_FILE" || true
    fi
    [[ -n "$R2_SECRET_ACCESS_KEY" ]] && set_env_var "R2_SECRET_ACCESS_KEY" "$R2_SECRET_ACCESS_KEY" "$ENV_FILE" || true
    [[ -n "$RESTIC_PASSWORD" ]] && set_env_var "RESTIC_PASSWORD" "$RESTIC_PASSWORD" "$ENV_FILE" || true
  fi
  return 0
}

restic_setup_apply() {
  if ! cmd_exists restic; then
    log_info "Installing restic..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq restic || return 1
  fi

  local srv_root="${SRV_ROOT:-/srv}"
  mkdir -p "$BACKUP_DIR" "$(dirname "$BACKUP_LOG_FILE")" || return 1
  chmod 700 "$BACKUP_DIR" || return 1
  touch "$BACKUP_LOG_FILE" || return 1

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${BACKUP_DIR}/excludes.txt" "backup" || true
    archive_config_file "${BACKUP_DIR}/run-backup.sh" "backup" || true
    archive_config_file "${BACKUP_DIR}/restore-runbook.sh" "backup" || true
  fi

  cat > "${BACKUP_DIR}/excludes.txt" <<EOF
${srv_root}/openbot
${srv_root}/data/redis
${srv_root}/infra/prometheus/data
/var/lib/docker
EOF
  chmod 644 "${BACKUP_DIR}/excludes.txt"

  cat > "${BACKUP_DIR}/run-backup.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077

MODE="${1:-daily}"
case "$MODE" in
  daily|weekly|monthly) ;;
  *)
    printf '[ERR] Usage: %s [daily|weekly|monthly]\n' "$0" >&2
    exit 2
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
SRV_ROOT="${SRV_ROOT:-/srv}"
BACKUP_LOG_FILE="${BACKUP_LOG_FILE:-/var/log/vps-backup.log}"
EXCLUDES_FILE="${EXCLUDES_FILE:-${SCRIPT_DIR}/excludes.txt}"
STAGING_DIR="${BACKUP_STAGING_DIR:-${SCRIPT_DIR}/.staging}"
if [[ -z "${BACKUP_LOCK_FILE:-}" ]]; then
  if [[ -d /run && -w /run ]]; then
    BACKUP_LOCK_FILE="/run/vps-backup.lock"
  else
    BACKUP_LOCK_FILE="${SCRIPT_DIR}/.vps-backup.lock"
  fi
fi

_parse_env_value() {
  local raw="$1"
  raw="${raw#"${raw%%[![:space:]]*}"}"
  [[ -z "$raw" ]] && { printf ''; return 0; }
  local first_char="${raw:0:1}"
  if [[ "$first_char" == '"' ]]; then
    local rest="${raw:1}"
    local val="" i=0 len="${#rest}" ch="" next=""
    while (( i < len )); do
      ch="${rest:$i:1}"
      if [[ "$ch" == '\' && $((i + 1)) -lt $len ]]; then
        next="${rest:$((i + 1)):1}"
        if [[ "$next" == '"' || "$next" == '\' ]]; then
          val+="$next"
          i=$((i + 2))
          continue
        fi
      elif [[ "$ch" == '"' ]]; then
        break
      fi
      val+="$ch"
      i=$((i + 1))
    done
    printf '%s' "$val"
    return 0
  elif [[ "$first_char" == "'" ]]; then
    local rest="${raw:1}"
    local val="" i=0 len="${#rest}" ch=""
    while (( i < len )); do
      ch="${rest:$i:1}"
      [[ "$ch" == "'" ]] && break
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

mkdir -p "$(dirname "$BACKUP_LOG_FILE")" 2>/dev/null || true

if command -v flock >/dev/null 2>&1; then
  if ! exec 9>"$BACKUP_LOCK_FILE"; then
    printf '%s [ERR] Could not open backup lock %s.\n' "$(date -Is)" "$BACKUP_LOCK_FILE" | tee -a "$BACKUP_LOG_FILE" >&2
    exit 1
  fi
  flock -w 300 9 || {
    printf '%s [ERR] Could not acquire backup lock %s.\n' "$(date -Is)" "$BACKUP_LOCK_FILE" | tee -a "$BACKUP_LOG_FILE" >&2
    exit 1
  }
fi

cleanup() {
  if [[ -n "${STAGING_DIR:-}" && "${STAGING_DIR}" != "/" && ! -L "${STAGING_DIR}" ]]; then
    rm -rf "$STAGING_DIR"
  fi
}
trap cleanup EXIT

get_oldest_snapshot_id_by_tag() {
  local tag="$1"
  local snap_json=""
  snap_json="$(restic snapshots --tag "$tag" --json 2>/dev/null || printf '[]')"
  if [[ -z "$snap_json" || "$snap_json" == "null" ]]; then
    printf ''
    return 0
  fi

  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$snap_json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if not isinstance(data, list) or not data:
    sys.exit(0)
data.sort(key=lambda s: str(s.get("time", "")))
first = data[0]
print(first.get("id") or first.get("short_id") or "")
'
    return 0
  elif command -v jq >/dev/null 2>&1; then
    printf '%s' "$snap_json" | jq -r '(. // []) | sort_by(.time) | .[0] | (.id // .short_id // empty)' 2>/dev/null || true
    return 0
  fi
  printf ''
}

get_repo_size_bytes() {
  local stats_json=""
  stats_json="$(restic stats --mode raw-data --json)"
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$stats_json" | python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("total_size", 0)))'
  elif command -v jq >/dev/null 2>&1; then
    printf '%s' "$stats_json" | jq -r '.total_size // 0'
  else
    printf '%s' "$stats_json" | grep -Eo '"total_size"[[:space:]]*:[[:space:]]*[0-9]+' | head -n 1 | grep -Eo '[0-9]+' || printf '0'
  fi
}

enforce_repo_size_cap() {
  local r2_max_gb="${R2_MAX_GB:-4}"
  local r2_target_gb="${R2_PRUNE_TARGET_GB:-3}"

  if [[ ! "$r2_max_gb" =~ ^[1-9][0-9]*$ ]]; then
    r2_max_gb=4
  fi
  if [[ ! "$r2_target_gb" =~ ^[1-9][0-9]*$ ]] || [[ "$r2_target_gb" -ge "$r2_max_gb" ]]; then
    if [[ "$r2_max_gb" -gt 1 ]]; then
      r2_target_gb=$((r2_max_gb - 1))
    else
      r2_target_gb=1
    fi
  fi

  local max_bytes=$((r2_max_gb * 1073741824))
  local target_bytes=$((r2_target_gb * 1073741824))
  local total_bytes=""
  total_bytes="$(get_repo_size_bytes)"
  total_bytes="${total_bytes:-0}"

  if [[ "$total_bytes" -le "$max_bytes" ]]; then
    printf '%s [OK] Backup (%s) completed cleanly (raw-data size: %s bytes / limit: %s bytes).\n' \
      "$(date -Is)" "$MODE" "$total_bytes" "$max_bytes" >> "$BACKUP_LOG_FILE"
    return 0
  fi

  printf '%s [WARN] Restic repository size (%s bytes) exceeds R2_MAX_GB=%s GiB (%s bytes). Pruning oldest monthly snapshots down to %s GiB (%s bytes).\n' \
    "$(date -Is)" "$total_bytes" "$r2_max_gb" "$max_bytes" "$r2_target_gb" "$target_bytes" | tee -a "$BACKUP_LOG_FILE" >&2

  local pruned_count=0
  local last_pruned_id=""
  local oldest_monthly=""

  while [[ "$total_bytes" -gt "$target_bytes" ]]; do
    oldest_monthly="$(get_oldest_snapshot_id_by_tag "monthly")"
    if [[ -z "$oldest_monthly" ]]; then
      if [[ "$total_bytes" -gt "$max_bytes" ]]; then
        printf '%s [CRITICAL] Restic repository size (%s bytes) exceeds R2_MAX_GB=%s GiB (%s bytes) and no monthly snapshots remain to prune (daily/weekly snapshots preserved).\n' \
          "$(date -Is)" "$total_bytes" "$r2_max_gb" "$max_bytes" | tee -a "$BACKUP_LOG_FILE" >&2
        return 1
      fi
      printf '%s [WARN] No remaining monthly snapshots to prune; repo size is %s bytes (under %s GiB max cap).\n' \
        "$(date -Is)" "$total_bytes" "$r2_max_gb" | tee -a "$BACKUP_LOG_FILE" >&2
      return 0
    fi

    if [[ "$oldest_monthly" == "$last_pruned_id" || "$pruned_count" -ge 500 ]]; then
      printf '%s [CRITICAL] Aborting monthly prune loop (stuck on snapshot %s after %s iterations; size=%s bytes).\n' \
        "$(date -Is)" "$oldest_monthly" "$pruned_count" "$total_bytes" | tee -a "$BACKUP_LOG_FILE" >&2
      return 1
    fi

    restic forget "$oldest_monthly" --prune
    last_pruned_id="$oldest_monthly"
    pruned_count=$((pruned_count + 1))

    total_bytes="$(get_repo_size_bytes)"
    total_bytes="${total_bytes:-0}"
  done

  printf '%s [OK] Pruned %s oldest monthly snapshot(s); repo size is now %s bytes (target <= %s bytes).\n' \
    "$(date -Is)" "$pruned_count" "$total_bytes" "$target_bytes" >> "$BACKUP_LOG_FILE"
  return 0
}

run_daily() {
  if [[ -z "${STAGING_DIR:-}" || "${STAGING_DIR}" == "/" || -L "${STAGING_DIR}" ]]; then
    printf '%s [ERR] Refusing unsafe STAGING_DIR=%s\n' "$(date -Is)" "${STAGING_DIR:-unset}" | tee -a "$BACKUP_LOG_FILE" >&2
    return 1
  fi
  rm -rf "$STAGING_DIR"
  mkdir -p "$STAGING_DIR"
  chmod 700 "$STAGING_DIR"

  if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'postgres'; then
    docker exec postgres pg_dumpall -U "${POSTGRES_SUPERUSER:-postgres}" --clean --if-exists > "${STAGING_DIR}/pg_dumpall.sql"
  else
    printf '%s [WARN] PostgreSQL container '\''postgres'\'' is not running; skipping pg_dumpall.sql.\n' "$(date -Is)" | tee -a "$BACKUP_LOG_FILE" >&2
  fi

  local candidates=(
    "${STAGING_DIR}/pg_dumpall.sql"
    "${ENV_FILE}"
    "${SRV_ROOT}/infra/.env"
    "${SRV_ROOT}/traefik/.env"
    "${SRV_ROOT}/traefik/docker-compose.yml"
    "${SRV_ROOT}/traefik/acme/acme.json"
    "${SRV_ROOT}/traefik/conf"
    "${SRV_ROOT}/traefik/dynamic"
    "${SRV_ROOT}/data/postgres/conf/postgresql.conf"
    "${SRV_ROOT}/data/postgres/initdb"
    "${SRV_ROOT}/infra/pihole/etc-pihole"
    "${SRV_ROOT}/infra/pihole/etc-dnsmasq.d"
    "${SRV_ROOT}/infra/prometheus/prometheus.yml"
    "${SRV_ROOT}/infra/prometheus/docker-compose.yml"
    "/etc/docker/daemon.json"
    "/etc/fstab"
    "/etc/fail2ban/jail.d"
  )

  local targets=()
  local p=""
  declare -A seen=()
  for p in "${candidates[@]}"; do
    if [[ -e "$p" && -z "${seen[$p]+x}" ]]; then
      targets+=("$p")
      seen["$p"]=1
    fi
  done

  if [[ "${#targets[@]}" -eq 0 ]]; then
    printf '[WARN] No backup target paths exist yet.\n' >&2
    return 0
  fi

  restic backup --tag daily --exclude-file "$EXCLUDES_FILE" "${targets[@]}"
  restic forget --group-by '' --tag daily --keep-last "${BACKUP_KEEP_DAILY:-6}" --prune
  enforce_repo_size_cap
}

run_weekly() {
  local oldest_daily=""
  oldest_daily="$(get_oldest_snapshot_id_by_tag "daily")"
  if [[ -z "$oldest_daily" ]]; then
    printf '%s [WARN] No daily snapshot available to promote to weekly.\n' "$(date -Is)" | tee -a "$BACKUP_LOG_FILE" >&2
    return 0
  fi

  restic tag --add weekly --remove daily "$oldest_daily"
  restic forget --group-by '' --tag weekly --keep-last "${BACKUP_KEEP_WEEKLY:-3}" --prune
  enforce_repo_size_cap
}

run_monthly() {
  local oldest_weekly=""
  oldest_weekly="$(get_oldest_snapshot_id_by_tag "weekly")"
  if [[ -z "$oldest_weekly" ]]; then
    printf '%s [WARN] No weekly snapshot available to promote to monthly.\n' "$(date -Is)" | tee -a "$BACKUP_LOG_FILE" >&2
    return 0
  fi

  restic tag --add monthly --remove weekly "$oldest_weekly"
  enforce_repo_size_cap
}

case "$MODE" in
  daily)   run_daily ;;
  weekly)  run_weekly ;;
  monthly) run_monthly ;;
esac
EOF
  chmod 700 "${BACKUP_DIR}/run-backup.sh"

  cat > "${BACKUP_DIR}/restore-runbook.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077

# Prerequisite on a bare VPS:
# Run `install.sh` (Phases 1-4) first so Docker networks, Compose files, and
# directory layouts exist before running this disaster-recovery restore.

# 1. Export Cloudflare R2 & Restic environment
export RESTIC_REPOSITORY="s3:https://<R2_ACCOUNT_ID>.r2.cloudflarestorage.com/<R2_BUCKET>"
export AWS_ACCESS_KEY_ID="<R2_ACCESS_KEY_ID>"
export AWS_SECRET_ACCESS_KEY="<R2_SECRET_ACCESS_KEY>"
export RESTIC_PASSWORD="<RESTIC_PASSWORD>"

# 2. Restore latest snapshot to a private root-only staging area
mkdir -p /srv/infra/backup
chmod 700 /srv/infra/backup
RESTORE_DIR="$(mktemp -d /srv/infra/backup/.restore.XXXXXX)"
cleanup() {
  if [[ -n "${RESTORE_DIR:-}" && "${RESTORE_DIR}" != "/" && ! -L "${RESTORE_DIR}" ]]; then
    rm -rf "$RESTORE_DIR"
  fi
}
trap cleanup EXIT

restic restore latest --target "$RESTORE_DIR"

# 3. Restore secrets, configuration files, and certificates with strict permissions
mkdir -p \
  /srv/infra \
  /srv/traefik/acme \
  /srv/traefik/conf \
  /srv/traefik/dynamic \
  /srv/data/postgres/conf \
  /srv/data/postgres/initdb \
  /srv/infra/pihole/etc-pihole \
  /srv/infra/pihole/etc-dnsmasq.d \
  /srv/infra/prometheus/data

install -m 600 "${RESTORE_DIR}/srv/infra/.env" /srv/infra/.env
if [[ -f "${RESTORE_DIR}/srv/traefik/.env" ]]; then
  install -m 600 "${RESTORE_DIR}/srv/traefik/.env" /srv/traefik/.env
fi
if [[ -f "${RESTORE_DIR}/srv/traefik/acme/acme.json" ]]; then
  install -m 600 "${RESTORE_DIR}/srv/traefik/acme/acme.json" /srv/traefik/acme/acme.json
  chown "${TRAEFIK_UID:-65532}:${TRAEFIK_GID:-65532}" /srv/traefik/acme /srv/traefik/acme/acme.json
fi

if [[ -f "${RESTORE_DIR}/srv/traefik/docker-compose.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/docker-compose.yml" /srv/traefik/docker-compose.yml
fi
if [[ -d "${RESTORE_DIR}/srv/traefik/conf" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/conf/." /srv/traefik/conf/
fi
if [[ -d "${RESTORE_DIR}/srv/traefik/dynamic" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/dynamic/." /srv/traefik/dynamic/
fi
if [[ -f "${RESTORE_DIR}/srv/data/postgres/conf/postgresql.conf" ]]; then
  cp -a "${RESTORE_DIR}/srv/data/postgres/conf/postgresql.conf" /srv/data/postgres/conf/postgresql.conf
fi
if [[ -d "${RESTORE_DIR}/srv/data/postgres/initdb" ]]; then
  cp -a "${RESTORE_DIR}/srv/data/postgres/initdb/." /srv/data/postgres/initdb/
fi
if [[ -d "${RESTORE_DIR}/srv/infra/pihole/etc-pihole" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/pihole/etc-pihole/." /srv/infra/pihole/etc-pihole/
fi
if [[ -d "${RESTORE_DIR}/srv/infra/pihole/etc-dnsmasq.d" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/pihole/etc-dnsmasq.d/." /srv/infra/pihole/etc-dnsmasq.d/
fi
if [[ -f "${RESTORE_DIR}/srv/infra/prometheus/prometheus.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/prometheus/prometheus.yml" /srv/infra/prometheus/prometheus.yml
fi
if [[ -f "${RESTORE_DIR}/srv/infra/prometheus/docker-compose.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/prometheus/docker-compose.yml" /srv/infra/prometheus/docker-compose.yml
fi
chown 65534:65534 /srv/infra/prometheus/data

POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-$(awk -F= '/^[[:space:]]*POSTGRES_SUPERUSER=/{sub(/^[^=]*=/,""); gsub(/^[[:space:]"'\'']+|[[:space:]"'\'']+$/, ""); print; exit}' /srv/infra/.env 2>/dev/null || true)}"
POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-postgres}"

PG_DUMP_FILE="${RESTORE_DIR}/srv/infra/backup/.staging/pg_dumpall.sql"
if [[ ! -f "$PG_DUMP_FILE" && -f "${RESTORE_DIR}/tmp/vps-backup-staging/pg_dumpall.sql" ]]; then
  PG_DUMP_FILE="${RESTORE_DIR}/tmp/vps-backup-staging/pg_dumpall.sql"
fi

# 4. Bring up core data layer & ingest database dump
docker compose -f /srv/data/postgres/docker-compose.yml up -d
echo "Waiting for postgres to become healthy..."
docker compose -f /srv/data/postgres/docker-compose.yml exec -T postgres \
  sh -c 'until pg_isready -U "$1"; do sleep 2; done' _ "$POSTGRES_SUPERUSER"
if [[ -f "$PG_DUMP_FILE" ]]; then
  docker exec -i postgres psql -U "$POSTGRES_SUPERUSER" < "$PG_DUMP_FILE"
else
  echo "Warning: pg_dumpall.sql not found in snapshot; skipping SQL import." >&2
fi

# 5. Bring up remaining infrastructure and application stacks
docker compose -f /srv/traefik/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/pihole/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/prometheus/docker-compose.yml up -d
docker compose -f /srv/data/redis/docker-compose.yml up -d
docker compose -f /srv/windmill/docker-compose.yml up -d
docker compose -f /srv/openbot/docker-compose.yml up -d

echo "Disaster recovery restore completed successfully."
EOF
  chmod 700 "${BACKUP_DIR}/restore-runbook.sh"

  _restic_prompt_credentials

  if [[ -n "${R2_ACCOUNT_ID:-}" && -n "${R2_BUCKET:-}" && -n "${R2_ACCESS_KEY_ID:-}" && -n "${R2_SECRET_ACCESS_KEY:-}" && -n "${RESTIC_PASSWORD:-}" ]]; then
    R2_ACCOUNT_ID="$(_restic_normalize_r2_account_id "$R2_ACCOUNT_ID")"
    R2_BUCKET="$(_restic_trim "$R2_BUCKET")"
    R2_ACCESS_KEY_ID="$(_restic_trim "$R2_ACCESS_KEY_ID")"
    R2_SECRET_ACCESS_KEY="$(_restic_trim "$R2_SECRET_ACCESS_KEY")"

    local using_r2=0
    if [[ -z "${RESTIC_REPOSITORY:-}" || "${_RESTIC_REPO_AUTO:-0}" == "1" ]]; then
      using_r2=1
    fi

    if [[ "$using_r2" -eq 1 ]]; then
      if ! _restic_validate_r2_credentials; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          _RESTIC_AUTH_RETRY=1
        fi
        return 1
      fi
      _RESTIC_REPO_AUTO=1
      export RESTIC_REPOSITORY="s3:https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${R2_BUCKET}"
    fi

    export AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"
    export AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"
    export RESTIC_PASSWORD

    log_info "Checking Restic repository at ${RESTIC_REPOSITORY}..."
    local snap_out="" snap_rc=0
    snap_out="$(_restic_run_probe snapshots 2>&1)" || snap_rc=$?

    if [[ "$snap_rc" -eq 0 ]]; then
      log_ok "Restic repository already initialized at ${RESTIC_REPOSITORY}."
      _restic_handle_existing_backups || return 1
    else
      local fatal_probe=0 fatal_hint=""
      if [[ "${snap_out,,}" =~ (tls:|x509:|handshake[[:space:]]failure) ]]; then
        fatal_probe=1
        fatal_hint="TLS handshake to R2 failed — verify R2_ACCOUNT_ID ('${R2_ACCOUNT_ID}') is your 32-char hex Cloudflare Account ID (from R2 -> Overview), not a cfat_ API token or Access Key ID."
      elif [[ "${snap_out,,}" =~ (no[[:space:]]such[[:space:]]host|lookup[[:space:]]) ]]; then
        fatal_probe=1
        fatal_hint="DNS lookup failed for ${R2_ACCOUNT_ID}.r2.cloudflarestorage.com — verify R2_ACCOUNT_ID and server DNS/outbound network."
      elif [[ "${snap_out,,}" =~ (invalidaccesskeyid|signaturedoesnotmatch|accessdenied|403[[:space:]]forbidden|401[[:space:]]unauthorized) ]]; then
        fatal_probe=1
        fatal_hint="Cloudflare R2 rejected credentials — verify R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY, and that the R2 API token has Object Read & Write permissions."
      elif [[ "${snap_out,,}" =~ (nosuchbucket|specified[[:space:]]bucket[[:space:]]does[[:space:]]not[[:space:]]exist) ]]; then
        fatal_probe=1
        fatal_hint="Cloudflare R2 bucket '${R2_BUCKET}' does not exist — create it in Cloudflare Dashboard -> R2 first, or check R2_BUCKET."
      elif [[ "${snap_out,,}" =~ wrong[[:space:]]password[[:space:]]or[[:space:]]no[[:space:]]key[[:space:]]found ]]; then
        fatal_probe=1
        fatal_hint="Existing Restic repository at ${RESTIC_REPOSITORY} rejected RESTIC_PASSWORD."
      elif [[ "$snap_rc" -eq 124 || "$snap_rc" -eq 130 ]] && [[ ! "$snap_out" =~ (Is\ there\ a\ repository|unable\ to\ open\ config\ file) ]]; then
        fatal_probe=1
        fatal_hint="Timed out probing ${RESTIC_REPOSITORY} — check R2_ACCOUNT_ID, credentials, and outbound HTTPS connectivity."
      fi

      if [[ "$fatal_probe" -eq 1 ]]; then
        [[ -n "$snap_out" ]] && printf '%s\n' "$snap_out" >&2
        log_err "$fatal_hint"
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          _RESTIC_AUTH_RETRY=1
        fi
        return 1
      fi

      log_info "Initializing encrypted Restic repository at ${RESTIC_REPOSITORY}..."
      if ! _restic_run_probe init; then
        if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
          _RESTIC_AUTH_RETRY=1
        fi
        return 1
      fi
      log_ok "Initialized encrypted Restic repository at ${RESTIC_REPOSITORY}."
    fi
  else
    log_warn "R2 credentials not yet populated in ${ENV_FILE}; skipping 'restic init' (scripts deployed)."
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "backup" || true
    if [[ -d /tmp/vps-backup-staging ]] && ! pgrep -f 'run-backup\.sh' >/dev/null 2>&1; then
      rm -rf /tmp/vps-backup-staging 2>/dev/null || true
    fi
  fi

  return 0
}

_restic_get_snapshot_summary() {
  local json_out=""
  json_out="$(restic snapshots --json 2>/dev/null || true)"
  if [[ -n "$json_out" ]] && cmd_exists python3; then
    local parsed=""
    parsed="$(python3 - "$json_out" <<'PY' 2>/dev/null || true
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if not isinstance(data, list):
    sys.exit(1)
count = len(data)
latest = "none"
if count > 0:
    times = sorted(str(item.get("time", "")) for item in data if isinstance(item, dict) and item.get("time"))
    if times:
        t = times[-1].replace("T", " ")
        if "." in t:
            head, tail = t.split(".", 1)
            tz = ""
            for marker in ("Z", "+", "-"):
                idx = tail.find(marker)
                if idx != -1:
                    tz = tail[idx:]
                    break
            t = head + tz
        latest = t
print(f"{count}|{latest}")
PY
)"
    if [[ "$parsed" =~ ^[0-9]+\| ]]; then
      printf '%s\n' "$parsed"
      return 0
    fi
  fi

  local compact_out="" count=0 latest="none"
  compact_out="$(restic snapshots --compact 2>/dev/null || true)"
  if [[ -n "$compact_out" ]]; then
    local line=""
    while IFS= read -r line; do
      if [[ "$line" =~ ^[0-9a-f]{8}[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+[0-9]{2}:[0-9]{2}:[0-9]{2}) ]]; then
        count=$((count + 1))
        latest="${BASH_REMATCH[1]}"
      fi
    done <<< "$compact_out"
  fi
  printf '%s|%s\n' "$count" "$latest"
}

_restic_get_all_snapshot_ids() {
  local json_out=""
  json_out="$(restic snapshots --json 2>/dev/null || true)"
  if [[ -n "$json_out" ]] && cmd_exists python3; then
    local parsed=""
    parsed="$(python3 - "$json_out" <<'PY' 2>/dev/null || true
import json, sys
try:
    data = json.loads(sys.argv[1])
except Exception:
    sys.exit(1)
if not isinstance(data, list):
    sys.exit(1)
for item in data:
    if isinstance(item, dict):
        sid = item.get("short_id") or item.get("id") or ""
        if sid:
            print(sid)
PY
)"
    if [[ -n "$parsed" ]]; then
      printf '%s\n' "$parsed"
      return 0
    fi
  fi

  local compact_out="" line=""
  compact_out="$(restic snapshots --compact 2>/dev/null || true)"
  while IFS= read -r line; do
    if [[ "$line" =~ ^([0-9a-f]{8})[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]+ ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    fi
  done <<< "$compact_out"
}

_restic_handle_existing_backups() {
  local summary="" snap_count="0" latest_time="none"
  summary="$(_restic_get_snapshot_summary)"
  snap_count="${summary%%|*}"
  latest_time="${summary#*|}"
  [[ "$snap_count" =~ ^[0-9]+$ ]] || snap_count=0

  if [[ "$snap_count" -eq 0 ]]; then
    log_info "Repository currently contains 0 snapshots."
    return 0
  fi

  log_info "Found ${snap_count} existing backup snapshot(s) in R2 (latest: ${latest_time})."
  if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
    return 0
  fi

  local choice="1"
  if declare -F tui_is_supported >/dev/null 2>&1 && tui_is_supported && declare -F tui_select_menu >/dev/null 2>&1; then
    if tui_select_menu \
      "Existing R2 Backups Detected" \
      "Found ${snap_count} snapshot(s) in bucket '${R2_BUCKET}' (latest: ${latest_time})." \
      0 \
      "Keep existing backups|Leave all ${snap_count} snapshot(s) untouched (recommended)" \
      "Forget & prune ALL snapshots|Wipe all ${snap_count} snapshot(s) from R2 (keeps initialized repo)" \
      "Keep only latest snapshot|Remove $((snap_count - 1)) older snapshot(s) and prune"; then
      choice="$((_TUI_SELECTED_INDEX + 1))"
    else
      choice="1"
    fi
  else
    local menu_hdr=""
    menu_hdr="$(cat <<EOF
Existing R2 backup snapshots detected (${snap_count} total, latest: ${latest_time}):
  1) Keep existing backups (default)
  2) Forget & prune ALL existing snapshots (keeps initialized repo)
  3) Keep only the latest snapshot and prune older ones
EOF
)"
    choice="$(prompt_choice "$menu_hdr" "Choose action [1/2/3] (default: 1)" "Default keeps all existing R2 snapshots untouched.")"
  fi

  choice="${choice#"${choice%%[![:space:]]*}"}"
  choice="${choice%"${choice##*[![:space:]]}"}"

  case "$choice" in
    2)
      log_warn "This will permanently delete ALL ${snap_count} snapshot(s) in bucket '${R2_BUCKET}'."
      local confirm_word=""
      printf 'Type DELETE to permanently wipe all %s snapshot(s) (anything else cancels): ' "$snap_count"
      if ! IFS= read -r confirm_word; then
        printf '\n'
        log_skip "Backup wipe cancelled — existing snapshots kept."
        return 0
      fi
      if [[ "$confirm_word" == "DELETE" ]]; then
        log_run "Forgetting and pruning all existing snapshots from ${RESTIC_REPOSITORY}..."
        local snap_ids=() sid=""
        while IFS= read -r sid; do
          [[ -n "$sid" ]] && snap_ids+=("$sid")
        done < <(_restic_get_all_snapshot_ids)
        if [[ "${#snap_ids[@]}" -eq 0 ]]; then
          log_ok "No snapshots remain in ${RESTIC_REPOSITORY}."
        else
          restic forget --prune "${snap_ids[@]}" || return 1
          log_ok "Cleaned all existing R2 snapshots (initialized repository kept ready)."
        fi
      else
        log_skip "Backup wipe cancelled — existing snapshots kept."
      fi
      ;;
    3)
      if (( snap_count <= 1 )); then
        log_ok "Only 1 snapshot exists — nothing older to prune."
      elif prompt_yes_no \
        "Remove $((snap_count - 1)) older snapshot(s) and keep only the latest (${latest_time})?" \
        "Skip (default) to keep all snapshots."; then
        log_run "Pruning older snapshots (keeping latest 1)..."
        restic forget --group-by '' --keep-last 1 --prune || return 1
        log_ok "Pruned older snapshots (kept latest snapshot)."
      else
        log_skip "Kept all ${snap_count} existing R2 backup snapshots."
      fi
      ;;
    1|""|skip|*)
      log_ok "Keeping ${snap_count} existing R2 backup snapshot(s)."
      ;;
  esac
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
