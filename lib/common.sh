#!/usr/bin/env bash
# Shared logging, prompting, idempotency, and .env helpers for Debian 13 VPS bootstrap.
# Designed to be sourced by bootstrap.sh and individual modules under `set -uo pipefail`.

# ---------------------------------------------------------------------------
# Global configuration & state (overridable via CLI flags or test env)
# ---------------------------------------------------------------------------
DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
FORCE_INTERACTIVE="${FORCE_INTERACTIVE:-0}"

ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
SYSCTL_SWAP_FILE="${SYSCTL_SWAP_FILE:-/etc/sysctl.d/99-vps-swap.conf}"
DOCKER_DAEMON_JSON="${DOCKER_DAEMON_JSON:-/etc/docker/daemon.json}"

COUNT_OK="${COUNT_OK:-0}"
COUNT_SKIP="${COUNT_SKIP:-0}"
COUNT_RUN="${COUNT_RUN:-0}"
COUNT_WARN="${COUNT_WARN:-0}"
COUNT_ERR="${COUNT_ERR:-0}"

# ---------------------------------------------------------------------------
# Color & Logging Helpers
# ---------------------------------------------------------------------------
if [[ -t 1 ]]; then
  _C_RESET=$'\033[0m'
  _C_GREEN=$'\033[0;32m'
  _C_YELLOW=$'\033[0;33m'
  _C_BLUE=$'\033[0;34m'
  _C_CYAN=$'\033[0;36m'
  _C_RED=$'\033[0;31m'
  _C_BOLD=$'\033[1m'
else
  _C_RESET=""
  _C_GREEN=""
  _C_YELLOW=""
  _C_BLUE=""
  _C_CYAN=""
  _C_RED=""
  _C_BOLD=""
fi

log_ok() {
  printf '%s[OK]%s %s\n' "$_C_GREEN" "$_C_RESET" "$*"
}

log_skip() {
  printf '%s[SKIP]%s %s\n' "$_C_CYAN" "$_C_RESET" "$*"
}

log_run() {
  printf '%s[RUN]%s %s\n' "$_C_BLUE" "$_C_RESET" "$*"
}

log_warn() {
  printf '%s[WARN]%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*" >&2
}

log_info() {
  printf '[INFO] %s\n' "$*"
}

log_err() {
  printf '%s[ERR]%s %s\n' "$_C_RED" "$_C_RESET" "$*" >&2
}

log_section() {
  printf '\n%s=== %s ===%s\n' "$_C_BOLD" "$*" "$_C_RESET"
}

# ---------------------------------------------------------------------------
# Interactivity & Prompting Helpers
# ---------------------------------------------------------------------------
is_interactive() {
  if [[ "$FORCE_INTERACTIVE" == "1" ]]; then
    return 0
  fi
  if [[ "$NON_INTERACTIVE" == "1" ]]; then
    return 1
  fi
  [[ -t 0 ]]
}

# prompt_yes_no "<question>" ["<skip_reason>"]
# Returns 0 only if the user confirms with y/Y/yes/YES.
# Safe default in non-interactive, dry-run, or empty input: return 1 (skip).
prompt_yes_no() {
  local question="$1"
  local skip_reason="${2:-}"

  if [[ -n "$skip_reason" ]]; then
    printf '  Note: %s\n' "$skip_reason"
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would prompt: $question"
    return 1
  fi

  if ! is_interactive; then
    log_skip "Non-interactive mode — defaulting to No: $question"
    return 1
  fi

  local ans=""
  printf '%s [y/N]: ' "$question"
  if ! IFS= read -r ans; then
    printf '\n'
    return 1
  fi

  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# prompt_choice "<header>" "<prompt_text>" "<skip_reason>"
# Prints the chosen value to stdout (or "skip" in dry-run / non-interactive / EOF).
prompt_choice() {
  local header="$1"
  local prompt_text="$2"
  local skip_reason="${3:-}"

  printf '%s\n' "$header" >&2
  if [[ -n "$skip_reason" ]]; then
    printf '  Note: %s\n' "$skip_reason" >&2
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would prompt: $prompt_text" >&2
    printf 'skip\n'
    return 0
  fi

  if ! is_interactive; then
    log_skip "Non-interactive mode — defaulting to skip: $prompt_text" >&2
    printf 'skip\n'
    return 0
  fi

  local choice=""
  printf '%s: ' "$prompt_text" >&2
  if ! IFS= read -r choice; then
    printf '\n' >&2
    printf 'skip\n'
    return 0
  fi

  printf '%s\n' "$choice"
}

# run_check_or_prompt "<label>" "<check_fn>" "<status_fn>" "<prompt_msg>" "<skip_reason>" "<apply_fn>"
# Checks state first; if already valid -> [OK] & skip.
# Otherwise displays status (if status_fn != "-" and non-empty), prompts [y/N], and applies.
# Never aborts the script on failure; increments counters accurately.
run_check_or_prompt() {
  local label="$1"
  local check_fn="$2"
  local status_fn="$3"
  local prompt_msg="$4"
  local skip_reason="$5"
  local apply_fn="$6"

  if "$check_fn"; then
    log_ok "$label — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  if [[ -n "$status_fn" && "$status_fn" != "-" ]]; then
    "$status_fn"
  fi

  if ! prompt_yes_no "$prompt_msg" "$skip_reason"; then
    log_skip "$label"
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  log_run "$label"
  if "$apply_fn"; then
    log_ok "$label — applied."
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    log_warn "$label — failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}

# ---------------------------------------------------------------------------
# System & Utility Helpers
# ---------------------------------------------------------------------------
cmd_exists() {
  command -v "$1" >/dev/null 2>&1
}

has_systemd() {
  [[ -d /run/systemd/system ]] && cmd_exists systemctl
}

service_is_active() {
  local svc="$1"
  if has_systemd; then
    systemctl is-active --quiet "$svc"
    return $?
  fi
  if cmd_exists service; then
    service "$svc" status >/dev/null 2>&1 && return 0
  fi
  if cmd_exists pgrep; then
    pgrep -x "$svc" >/dev/null 2>&1 && return 0
  fi
  return 1
}

service_reload_or_restart() {
  local svc="$1"
  if has_systemd; then
    if systemctl is-active --quiet "$svc"; then
      systemctl reload "$svc" 2>/dev/null || systemctl restart "$svc"
    else
      systemctl enable --now "$svc" 2>/dev/null || systemctl start "$svc"
    fi
    return $?
  fi
  if cmd_exists service; then
    if service "$svc" status >/dev/null 2>&1; then
      service "$svc" reload 2>/dev/null || service "$svc" restart
    else
      service "$svc" start
    fi
    return $?
  fi
  return 1
}

# ensure_fstab_entry <source_or_mount_match> <full_line>
# Checks uncommented lines in $FSTAB_FILE for exact match on field 1 or field 2.
# Appends <full_line> only if absent.
ensure_fstab_entry() {
  local match="$1"
  local full_line="$2"
  local fstab_dir
  fstab_dir="$(dirname "$FSTAB_FILE")"
  mkdir -p "$fstab_dir"
  if [[ ! -f "$FSTAB_FILE" ]]; then
    : > "$FSTAB_FILE"
  fi

  if awk -v target="$match" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    $1 == target || $2 == target { found=1; exit 0 }
    END { exit(found ? 0 : 1) }
  ' "$FSTAB_FILE"; then
    log_ok "fstab entry for '$match' already exists — skipping."
    return 0
  fi

  printf '%s\n' "$full_line" >> "$FSTAB_FILE"
  log_ok "Added fstab entry: $full_line"
}

# ensure_env_file [path]
# Creates $ENV_FILE (default) with chmod 600 ONLY if it does not already exist.
# Never embeds real secrets or overwrites existing files.
ensure_env_file() {
  local target="${1:-$ENV_FILE}"
  local parent_dir
  parent_dir="$(dirname "$target")"

  if [[ -f "$target" ]]; then
    local perms=""
    perms="$(stat -c '%a' "$target" 2>/dev/null || true)"
    if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
      log_warn "Existing env file $target has permissions $perms (recommended: 600)."
    else
      log_ok "Env file $target already exists (chmod ${perms:-600}) — leaving untouched."
    fi
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would create env template at $target (chmod 600)."
    return 0
  fi

  mkdir -p "$parent_dir"
  cat > "$target" <<'EOF'
# Shared environment variables for Debian 13 VPS infrastructure.
# Populate these values before starting services. Keep permissions at 600.

# Traefik ACME / Let's Encrypt
TRAEFIK_ACME_EMAIL=
TRAEFIK_DOMAIN=

# Optional Tailscale pre-auth key (leave empty for interactive login)
TAILSCALE_AUTHKEY=

# Core data & orchestration secrets (generate strong random values)
POSTGRES_PASSWORD=
WINDMILL_SECRET=
EOF
  chmod 600 "$target"
  log_ok "Created empty env template at $target (chmod 600)."
}

# load_env_var <key> [path]
# Safely reads a key's value from $ENV_FILE without executing shell code.
load_env_var() {
  local key="$1"
  local file="${2:-$ENV_FILE}"
  [[ -f "$file" ]] || return 1

  local line=""
  line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 1

  local val="${line#*=}"
  # Trim surrounding single or double quotes if present
  val="${val#\"}"
  val="${val%\"}"
  val="${val#\'}"
  val="${val%\'}"
  printf '%s' "$val"
}
