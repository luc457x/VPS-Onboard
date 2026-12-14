#!/usr/bin/env bash
# Shared logging, prompting, idempotency, and .env helpers for Debian 13 VPS bootstrap.
# Designed to be sourced by install.sh and individual modules under `set -uo pipefail`.

# ---------------------------------------------------------------------------
# Global configuration & state (overridable via CLI flags or test env)
# ---------------------------------------------------------------------------
DRY_RUN="${DRY_RUN:-0}"
NON_INTERACTIVE="${NON_INTERACTIVE:-0}"
FORCE_INTERACTIVE="${FORCE_INTERACTIVE:-0}"
VPS_RECONFIGURING="${VPS_RECONFIGURING:-0}"

ENV_FILE="${ENV_FILE:-/srv/infra/.env}"
VPS_REPO_ROOT="${VPS_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENV_EXAMPLE_FILE="${ENV_EXAMPLE_FILE:-${VPS_REPO_ROOT}/.env.example}"
FSTAB_FILE="${FSTAB_FILE:-/etc/fstab}"
SYSCTL_SWAP_FILE="${SYSCTL_SWAP_FILE:-/etc/sysctl.d/99-vps-swap.conf}"
DOCKER_DAEMON_JSON="${DOCKER_DAEMON_JSON:-/etc/docker/daemon.json}"
TIMEZONE_FILE="${TIMEZONE_FILE:-/etc/timezone}"
LOCALTIME_FILE="${LOCALTIME_FILE:-/etc/localtime}"

COUNT_OK="${COUNT_OK:-0}"
COUNT_SKIP="${COUNT_SKIP:-0}"
COUNT_RUN="${COUNT_RUN:-0}"
COUNT_WARN="${COUNT_WARN:-0}"
COUNT_ERR="${COUNT_ERR:-0}"
COUNT_CLEANED="${COUNT_CLEANED:-0}"
_VPS_APPLY_HARD_ERR=0

mark_apply_hard_error() {
  _VPS_APPLY_HARD_ERR=1
}

reset_run_counters() {
  COUNT_OK=0
  COUNT_SKIP=0
  COUNT_RUN=0
  COUNT_WARN=0
  COUNT_ERR=0
  COUNT_CLEANED=0
  _VPS_APPLY_HARD_ERR=0
  if declare -F cleanup_reset_run_state >/dev/null 2>&1; then
    cleanup_reset_run_state
  fi
  if declare -F traefik_reset_run_state >/dev/null 2>&1; then
    traefik_reset_run_state
  fi
  if declare -F dns_reset_run_state >/dev/null 2>&1; then
    dns_reset_run_state
  fi
}

# ---------------------------------------------------------------------------
# Color & Logging Helpers
# ---------------------------------------------------------------------------
_USE_TTY_CHROME=0
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
  _USE_TTY_CHROME=1
  _C_RESET=$'\033[0m'
  _C_GREEN=$'\033[0;32m'
  _C_YELLOW=$'\033[0;33m'
  _C_BLUE=$'\033[0;34m'
  _C_CYAN=$'\033[0;36m'
  _C_RED=$'\033[0;31m'
  _C_BOLD=$'\033[1m'
  _C_DIM=$'\033[2m'
else
  _C_RESET=""
  _C_GREEN=""
  _C_YELLOW=""
  _C_BLUE=""
  _C_CYAN=""
  _C_RED=""
  _C_BOLD=""
  _C_DIM=""
fi

log_ok() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s✓ [OK]%s %s\n' "$_C_GREEN" "$_C_RESET" "$*"
  else
    printf '[OK] %s\n' "$*"
  fi
}

log_skip() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s○ [SKIP]%s %s\n' "$_C_CYAN" "$_C_RESET" "$*"
  else
    printf '[SKIP] %s\n' "$*"
  fi
}

log_run() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s▸ [RUN]%s %s\n' "$_C_BLUE" "$_C_RESET" "$*"
  else
    printf '[RUN] %s\n' "$*"
  fi
}

log_warn() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s▲ [WARN]%s %s\n' "$_C_YELLOW" "$_C_RESET" "$*" >&2
  else
    printf '[WARN] %s\n' "$*" >&2
  fi
}

log_info() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s[INFO]%s %s\n' "$_C_DIM" "$_C_RESET" "$*"
  else
    printf '[INFO] %s\n' "$*"
  fi
}

log_err() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s✗ [ERR]%s %s\n' "$_C_RED" "$_C_RESET" "$*" >&2
  else
    printf '[ERR] %s\n' "$*" >&2
  fi
}

log_section() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '\n%s%s━━ %s ━━%s\n' "$_C_BOLD" "$_C_CYAN" "$*" "$_C_RESET"
  else
    printf '\n=== %s ===\n' "$*"
  fi
}

print_run_summary() {
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '\n%s╭─ Installation Summary ────────────────────────────────────────────────%s\n' "$_C_CYAN" "$_C_RESET"
    printf '%s│%s  %s✓ [OK]%s    %d\n' "$_C_CYAN" "$_C_RESET" "$_C_GREEN" "$_C_RESET" "$COUNT_OK"
    printf '%s│%s  %s▸ [RUN]%s   %d\n' "$_C_CYAN" "$_C_RESET" "$_C_BLUE" "$_C_RESET" "$COUNT_RUN"
    printf '%s│%s  %s○ [SKIP]%s  %d\n' "$_C_CYAN" "$_C_RESET" "$_C_CYAN" "$_C_RESET" "$COUNT_SKIP"
    printf '%s│%s  %s▲ [WARN]%s  %d\n' "$_C_CYAN" "$_C_RESET" "$_C_YELLOW" "$_C_RESET" "$COUNT_WARN"
    printf '%s│%s  %s✗ [ERR]%s   %d\n' "$_C_CYAN" "$_C_RESET" "$_C_RED" "$_C_RESET" "$COUNT_ERR"
    if [[ "${COUNT_CLEANED:-0}" -gt 0 ]]; then
      printf '%s│%s  %s[CLN]%s    %d\n' "$_C_CYAN" "$_C_RESET" "$_C_DIM" "$_C_RESET" "$COUNT_CLEANED"
    fi
    printf '%s╰────────────────────────────────────────────────────────────────────────%s\n' "$_C_CYAN" "$_C_RESET"
  else
    log_section "Installation Summary"
    printf '  [OK]   %d\n' "$COUNT_OK"
    printf '  [RUN]  %d\n' "$COUNT_RUN"
    printf '  [SKIP] %d\n' "$COUNT_SKIP"
    printf '  [WARN] %d\n' "$COUNT_WARN"
    printf '  [ERR]  %d\n' "$COUNT_ERR"
    if [[ "${COUNT_CLEANED:-0}" -gt 0 ]]; then
      printf '  [CLN]  %d\n' "$COUNT_CLEANED"
    fi
  fi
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
    if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
      printf '  %s│ %s%s\n' "$_C_DIM" "$skip_reason" "$_C_RESET"
    else
      printf '  Note: %s\n' "$skip_reason"
    fi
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
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s%s?%s %s %s[y/N]%s: ' "$_C_BOLD" "$_C_CYAN" "$_C_RESET" "$question" "$_C_DIM" "$_C_RESET"
  else
    printf '%s [y/N]: ' "$question"
  fi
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
    if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
      printf '  %s│ %s%s\n' "$_C_DIM" "$skip_reason" "$_C_RESET" >&2
    else
      printf '  Note: %s\n' "$skip_reason" >&2
    fi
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
  if [[ "$_USE_TTY_CHROME" -eq 1 ]]; then
    printf '%s%s?%s %s: ' "$_C_BOLD" "$_C_CYAN" "$_C_RESET" "$prompt_text" >&2
  else
    printf '%s: ' "$prompt_text" >&2
  fi
  if ! IFS= read -r choice; then
    printf '\n' >&2
    printf 'skip\n'
    return 0
  fi

  printf '%s\n' "$choice"
}

# run_with_retry "<label>" <cmd> [args...]
# Executes <cmd> [args...]. On failure in interactive mode (and not dry-run),
# prompts the user to retry instead of immediately skipping, so typos or transient
# errors can be fixed in-place. In non-interactive/dry-run/EOF/No, returns 1 cleanly.
run_with_retry() {
  local label="$1"
  shift

  while true; do
    _VPS_APPLY_HARD_ERR=0
    if "$@"; then
      return 0
    fi
    if [[ "$DRY_RUN" == "1" ]] || ! is_interactive; then
      return 1
    fi
    if ! prompt_yes_no "${label} failed. Retry?" "Skip to continue with the remaining steps."; then
      return 1
    fi
    log_run "Retrying: ${label}"
  done
}

# prompt_reconfigure "<label>" ["<question>"] ["<note>"]
# Called when a check passes (already configured).
# - Dry-run: logs what would be prompted and returns 1.
# - Non-interactive: returns 1 silently (preserves safe automated idempotency).
# - Interactive: prompts [y/N] to ask whether the user wants to reconfigure.
prompt_reconfigure() {
  local label="$1"
  local question="${2:-Reconfigure ${label}?}"
  local note="${3:-Skip (default) to keep current configuration untouched.}"

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would prompt: $question"
    return 1
  fi

  if ! is_interactive; then
    return 1
  fi

  prompt_yes_no "$question" "$note"
}

# run_check_or_prompt "<label>" "<check_fn>" "<status_fn>" "<prompt_msg>" "<skip_reason>" "<apply_fn>"
# Checks state first; if already valid -> [OK], then prompts to reconfigure in interactive mode.
# Otherwise displays status (if status_fn != "-" and non-empty), prompts [y/N], and applies (with interactive retry).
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
    if ! prompt_reconfigure "$label" "Reconfigure ${label}?" "Skip (default) to keep current configuration untouched."; then
      return 0
    fi
    log_run "Reconfiguring: $label"
    local prev_reconf="${VPS_RECONFIGURING:-0}"
    export VPS_RECONFIGURING=1
    if run_with_retry "$label" "$apply_fn"; then
      export VPS_RECONFIGURING="$prev_reconf"
      log_ok "$label — reconfigured."
      COUNT_RUN=$((COUNT_RUN + 1))
    else
      export VPS_RECONFIGURING="$prev_reconf"
      log_warn "$label — reconfiguration failed (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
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
  if run_with_retry "$label" "$apply_fn"; then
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

# remove_fstab_entry <source_or_mount_match>
# Safely removes uncommented lines in $FSTAB_FILE where field 1 or field 2 equals <match>.
remove_fstab_entry() {
  local match="$1"
  [[ -n "$match" && -f "$FSTAB_FILE" ]] || return 0

  if ! awk -v target="$match" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    $1 == target || $2 == target { found=1; exit 0 }
    END { exit(found ? 0 : 1) }
  ' "$FSTAB_FILE"; then
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would remove fstab entry for '$match'."
    return 0
  fi

  if declare -F archive_config_file >/dev/null 2>&1; then
    archive_config_file "$FSTAB_FILE" "system" || true
  fi

  local fstab_dir tmp_fstab=""
  fstab_dir="$(dirname "$FSTAB_FILE")"
  tmp_fstab="$(mktemp "${fstab_dir}/.fstab.tmp.XXXXXX")" || return 1

  awk -v target="$match" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { print; next }
    $1 == target || $2 == target { next }
    { print }
  ' "$FSTAB_FILE" > "$tmp_fstab" || { rm -f "$tmp_fstab"; return 1; }

  chmod 644 "$tmp_fstab" 2>/dev/null || true
  mv "$tmp_fstab" "$FSTAB_FILE" || { rm -f "$tmp_fstab"; return 1; }
  if declare -F prune_old_archives >/dev/null 2>&1; then
    prune_old_archives "system" "$(basename "$FSTAB_FILE")" || true
  fi
  log_ok "Removed fstab entry for '$match'."
}

# resolve_existing_or_generate_secret <var_name> <env_file_1> [env_file_2 ...]
# Resolution order: caller/master env -> existing env file(s) in order -> fresh 48-hex secret.
# Prevents accidental password rotation during reconfiguration and cross-service credential drift.
resolve_existing_or_generate_secret() {
  local var_name="$1"
  shift
  local val="${!var_name:-}"
  local env_file=""
  for env_file in "$@"; do
    if [[ -z "$val" && -n "$env_file" && -f "$env_file" ]]; then
      if [[ "$env_file" != "${ENV_FILE:-/srv/infra/.env}" ]] && declare -F load_compose_env_var >/dev/null 2>&1; then
        val="$(load_compose_env_var "$var_name" "$env_file" 2>/dev/null || true)"
      else
        val="$(load_env_var "$var_name" "$env_file" 2>/dev/null || true)"
      fi
    fi
  done
  if [[ -z "$val" ]]; then
    val="$(generate_secret_hex24)"
  fi
  printf -v "$var_name" '%s' "$val"
  export "${var_name?}"
}

# generate_secret_hex24
# Generates a 48-character cryptographic hex secret without external dependencies if openssl is missing.
generate_secret_hex24() {
  if cmd_exists openssl; then
    openssl rand -hex 24
    return $?
  fi
  if cmd_exists python3; then
    python3 -c 'import secrets; print(secrets.token_hex(24))'
    return $?
  fi
  od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
  printf '\n'
}

# _replace_change_me_placeholders <line>
# Replaces any CHANGE_ME_[A-Za-z0-9_]+ token on a line with a fresh random hex secret.
_replace_change_me_placeholders() {
  local line="$1"
  while [[ "$line" =~ (CHANGE_ME_[A-Za-z0-9_]+) ]]; do
    local token="${BASH_REMATCH[1]}"
    local secret=""
    secret="$(generate_secret_hex24)"
    line="${line/"$token"/"$secret"}"
  done
  printf '%s' "$line"
}

# ensure_env_file [path]
# On initial run, copies .env.example to $target (chmod 600), replacing CHANGE_ME_* tokens.
# On subsequent runs, appends keys present in .env.example that are missing from $target.
# Never overwrites existing values or embeds real secrets in Git.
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

    if [[ "$DRY_RUN" != "1" && -f "$ENV_EXAMPLE_FILE" ]]; then
      local appended=0
      local raw_line="" line="" key=""
      while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        line="${raw_line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
        key="${BASH_REMATCH[1]}"
        if ! grep -Eq "^[[:space:]]*${key}=" "$target"; then
          local out_line=""
          out_line="$(_replace_change_me_placeholders "$line")"
          if [[ "$appended" -eq 0 ]]; then
            printf '\n# Appended from .env.example\n' >> "$target"
          fi
          printf '%s\n' "$out_line" >> "$target"
          appended=$((appended + 1))
        fi
      done < "$ENV_EXAMPLE_FILE"
      if [[ "$appended" -gt 0 ]]; then
        log_info "Appended ${appended} missing key(s) from .env.example into $target."
      fi
    fi
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]]; then
    log_skip "[dry-run] Would create env template at $target (chmod 600)."
    return 0
  fi

  mkdir -p "$parent_dir"
  if [[ -f "$ENV_EXAMPLE_FILE" ]]; then
    local tmp_env=""
    tmp_env="$(mktemp "${parent_dir}/.env.tmp.XXXXXX")" || return 1
    chmod 600 "$tmp_env" || { rm -f "$tmp_env"; return 1; }
    local raw_line="" line="" out_line=""
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
      line="${raw_line%$'\r'}"
      out_line="$(_replace_change_me_placeholders "$line")"
      printf '%s\n' "$out_line" >> "$tmp_env"
    done < "$ENV_EXAMPLE_FILE"
    mv "$tmp_env" "$target" || { rm -f "$tmp_env"; return 1; }
  else
    local tmp_env=""
    tmp_env="$(mktemp "${parent_dir}/.env.tmp.XXXXXX")" || return 1
    chmod 600 "$tmp_env" || { rm -f "$tmp_env"; return 1; }
    local pg_pw wm_pw app_pw redis_pw
    pg_pw="$(generate_secret_hex24)"
    wm_pw="$(generate_secret_hex24)"
    app_pw="$(generate_secret_hex24)"
    redis_pw="$(generate_secret_hex24)"
    cat > "$tmp_env" <<EOF
# Shared environment variables for Debian 13 VPS infrastructure.
# Populate these values before starting services. Keep permissions at 600.

INFRA_ENV_PATH=${target}
VPS_TIMEZONE=America/Sao_Paulo
BASE_DOMAIN=example.com

# Traefik ACME / Let's Encrypt
TRAEFIK_ACME_EMAIL=admin@example.com
TRAEFIK_DASHBOARD_DOMAIN=traefik.example.com

# Optional Tailscale pre-auth key (leave empty for interactive login)
TAILSCALE_AUTHKEY=

# Core data & orchestration secrets
POSTGRES_SUPERUSER=postgres
POSTGRES_SUPERUSER_PASSWORD=${pg_pw}
WINDMILL_DB_PASSWORD=${wm_pw}
APP_DB_PASSWORD=${app_pw}
REDIS_PASSWORD=${redis_pw}
EOF
    mv "$tmp_env" "$target" || { rm -f "$tmp_env"; return 1; }
  fi
  chmod 600 "$target"
  log_ok "Created env file at $target (chmod 600)."
}

# _format_env_value <raw_val>
# Formats a .env value safely for storage, escaping backslashes and quotes when quoted.
_format_env_value() {
  local value="$1"
  if [[ -z "$value" ]]; then
    printf ''
    return 0
  fi
  if [[ "$value" =~ [[:space:]#\"\'\\] ]]; then
    local escaped="$value"
    escaped="${escaped//\\/\\\\}"
    escaped="${escaped//\"/\\\"}"
    printf '"%s"' "$escaped"
    return 0
  fi
  printf '%s' "$value"
}

# _parse_env_value <raw_val>
# Extracts literal value from quoted or unquoted .env assignment without shell evaluation.
_parse_env_value() {
  local raw="$1"
  # Trim leading whitespace
  raw="${raw#"${raw%%[![:space:]]*}"}"

  if [[ -z "$raw" ]]; then
    printf ''
    return 0
  fi

  local first_char="${raw:0:1}"
  if [[ "$first_char" == '"' ]]; then
    local rest="${raw:1}"
    local val=""
    local i=0
    local len="${#rest}"
    local ch="" next=""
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
    local val=""
    local i=0
    local len="${#rest}"
    local ch=""
    while (( i < len )); do
      ch="${rest:$i:1}"
      if [[ "$ch" == "'" ]]; then
        break
      fi
      val+="$ch"
      i=$((i + 1))
    done
    printf '%s' "$val"
    return 0
  fi

  # Unquoted: strip inline comment (# preceded by whitespace or at start) and trim trailing whitespace
  if [[ "$raw" == \#* ]]; then
    printf ''
    return 0
  fi
  raw="${raw%%[[:space:]]#*}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  printf '%s' "$raw"
}

# load_env_file [path]
# Safely parses key=value pairs line-by-line without `source` or `eval`.
# Exports variables only if not already defined in the caller shell.
load_env_file() {
  local file="${1:-$ENV_FILE}"
  [[ -f "$file" ]] || return 0

  local raw_line="" line="" key="" raw_val="" val=""
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    # Trim leading whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue

    if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      raw_val="${BASH_REMATCH[2]}"
      val="$(_parse_env_value "$raw_val")"
      if [[ -z "${!key+x}" ]]; then
        printf -v "$key" '%s' "$val"
        export "${key?}"
      fi
    fi
  done < "$file"
  return 0
}

# set_env_var <key> <value> [path]
# Safely updates an existing KEY=... line or appends KEY=VALUE to [path].
set_env_var() {
  local key="$1"
  local value="$2"
  local file="${3:-$ENV_FILE}"

  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  local parent_dir
  parent_dir="$(dirname "$file")"
  mkdir -p "$parent_dir" || return 1

  local formatted=""
  formatted="$(_format_env_value "$value")"

  local tmp_file=""
  tmp_file="$(mktemp "${parent_dir}/.env.set.XXXXXX")" || return 1
  chmod 600 "$tmp_file" || { rm -f "$tmp_file"; return 1; }

  local replaced=0
  if [[ -f "$file" ]]; then
    local raw_line="" line=""
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
      line="${raw_line%$'\r'}"
      if [[ "$replaced" -eq 0 && "$line" =~ ^[[:space:]]*${key}= ]]; then
        printf '%s=%s\n' "$key" "$formatted" >> "$tmp_file"
        replaced=1
      else
        printf '%s\n' "$line" >> "$tmp_file"
      fi
    done < "$file"
  fi

  if [[ "$replaced" -eq 0 ]]; then
    printf '%s=%s\n' "$key" "$formatted" >> "$tmp_file"
  fi

  mv "$tmp_file" "$file" || { rm -f "$tmp_file"; return 1; }
  chmod 600 "$file"
}

# remove_env_var <key> [path]
# Safely removes any KEY=... line from [path] without disturbing other keys, keeping chmod 600.
remove_env_var() {
  local key="$1"
  local file="${2:-$ENV_FILE}"

  [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
  [[ -f "$file" ]] || return 0
  if ! grep -Eq "^[[:space:]]*${key}=" "$file"; then
    return 0
  fi

  local parent_dir tmp_file=""
  parent_dir="$(dirname "$file")"
  tmp_file="$(mktemp "${parent_dir}/.env.set.XXXXXX")" || return 1
  chmod 600 "$tmp_file" || { rm -f "$tmp_file"; return 1; }

  local raw_line="" line=""
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*${key}= ]]; then
      continue
    fi
    printf '%s\n' "$line" >> "$tmp_file"
  done < "$file"

  mv "$tmp_file" "$file" || { rm -f "$tmp_file"; return 1; }
  chmod 600 "$file"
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

  local raw_val="${line#*=}"
  _parse_env_value "$raw_val"
}

# require_env_vars <key1> [key2 ...]
# Resolves each variable from caller env, $ENV_FILE, or $ENV_EXAMPLE_FILE.
# Fails cleanly if any variable is missing/empty, avoiding hardcoded defaults in module scripts.
require_env_vars() {
  local key="" val=""
  for key in "$@"; do
    val="${!key:-}"
    if [[ -z "$val" && -f "${ENV_FILE:-}" ]]; then
      val="$(load_env_var "$key" "$ENV_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$val" && -f "${ENV_EXAMPLE_FILE:-}" ]]; then
      val="$(load_env_var "$key" "$ENV_EXAMPLE_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$val" ]]; then
      log_err "Required configuration variable '${key}' is not set in environment, ${ENV_FILE:-/srv/infra/.env}, or ${ENV_EXAMPLE_FILE:-.env.example}."
      return 1
    fi
    printf -v "$key" '%s' "$val"
    export "${key?}"
  done
  return 0
}

# prompt_yn_or_env <var_name> <question> [skip_reason]
# Evaluates ${!var_name}: yes|true|1 -> 0, no|false|0 -> 1, ask|empty -> prompt_yes_no.
prompt_yn_or_env() {
  local var_name="$1"
  local question="$2"
  local skip_reason="${3:-}"
  local raw_val="${!var_name:-}"
  local val="${raw_val,,}"

  case "$val" in
    yes|y|true|1)
      if [[ "$DRY_RUN" == "1" ]]; then
        log_skip "[dry-run] Would auto-accept (${var_name}=${raw_val}): $question"
        return 1
      fi
      log_info "${var_name}=${raw_val} — proceeding without prompt."
      return 0
      ;;
    no|n|false|0)
      log_skip "${var_name}=${raw_val} — skipped: $question"
      return 1
      ;;
    ask|"")
      prompt_yes_no "$question" "$skip_reason"
      return $?
      ;;
    *)
      log_warn "Invalid boolean override ${var_name}='${raw_val}'; falling back to prompt."
      prompt_yes_no "$question" "$skip_reason"
      return $?
      ;;
  esac
}

# prompt_value_or_env <var_name> <prompt_text> [default_val]
# Returns ${!var_name} if set and != ask; otherwise prompts interactively or returns default_val.
prompt_value_or_env() {
  local var_name="$1"
  local prompt_text="$2"
  local default_val="${3:-}"
  local raw_val="${!var_name:-}"

  if [[ -n "$raw_val" && "${raw_val,,}" != "ask" ]]; then
    printf '%s\n' "$raw_val"
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]] || ! is_interactive; then
    printf '%s\n' "$default_val"
    return 0
  fi

  local input=""
  if [[ -n "$default_val" ]]; then
    printf '%s [%s]: ' "$prompt_text" "$default_val" >&2
  else
    printf '%s: ' "$prompt_text" >&2
  fi
  if ! IFS= read -r input; then
    printf '\n' >&2
    printf '%s\n' "$default_val"
    return 0
  fi
  printf '%s\n' "${input:-$default_val}"
}

# prompt_secret_or_env <var_name> <prompt_text> [default_val]
# Like prompt_value_or_env, but masks input with `read -rs` when stdin is a TTY.
prompt_secret_or_env() {
  local var_name="$1"
  local prompt_text="$2"
  local default_val="${3:-}"
  local raw_val="${!var_name:-}"

  if [[ -n "$raw_val" && "${raw_val,,}" != "ask" ]]; then
    printf '%s\n' "$raw_val"
    return 0
  fi

  if [[ "$DRY_RUN" == "1" ]] || ! is_interactive; then
    printf '%s\n' "$default_val"
    return 0
  fi

  local input=""
  printf '%s: ' "$prompt_text" >&2
  if [[ -t 0 ]]; then
    if ! IFS= read -rs input; then
      printf '\n' >&2
      printf '%s\n' "$default_val"
      return 0
    fi
    printf '\n' >&2
  else
    if ! IFS= read -r input; then
      printf '\n' >&2
      printf '%s\n' "$default_val"
      return 0
    fi
  fi
  printf '%s\n' "${input:-$default_val}"
}

# is_valid_tailscale_cgnat_ip <ip>
# Validates IPv4 address strictly against RFC 6598 Tailscale CGNAT (100.64.0.0/10).
is_valid_tailscale_cgnat_ip() {
  local ip="$1"
  if [[ "$ip" =~ ^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local o3="${BASH_REMATCH[2]}"
    local o4="${BASH_REMATCH[3]}"
    (( o3 <= 255 && o4 <= 255 ))
    return $?
  fi
  return 1
}

# resolve_tailscale_ip
# Resolves TAILSCALE_IP from env or `tailscale ip -4` and validates it against 100.64.0.0/10.
resolve_tailscale_ip() {
  local ip="${TAILSCALE_IP:-}"
  if [[ -z "$ip" ]] && cmd_exists tailscale; then
    ip="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
  fi
  ip="${ip#"${ip%%[![:space:]]*}"}"
  ip="${ip%"${ip##*[![:space:]]}"}"
  if is_valid_tailscale_cgnat_ip "$ip"; then
    printf '%s\n' "$ip"
    return 0
  fi
  return 1
}

# is_valid_domain <domain>
# Validates an RFC 1123 domain name containing at least one dot (no scheme/path/spaces).
is_valid_domain() {
  local domain="$1"
  [[ -n "$domain" && "${#domain}" -le 253 ]] || return 1
  [[ "$domain" == *.* ]] || return 1
  [[ "$domain" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

# is_placeholder_domain <domain>
# Returns 0 if <domain> is empty, example.com, or any *.example.com placeholder.
is_placeholder_domain() {
  local domain="${1:-}"
  domain="${domain,,}"
  domain="${domain%.}"
  [[ -z "$domain" || "$domain" == "example.com" || "$domain" == *.example.com ]]
}

# is_tailscale_dns_domain <domain>
# Returns 0 if <domain> is a Tailscale MagicDNS FQDN (*.ts.net).
is_tailscale_dns_domain() {
  local domain="${1:-}"
  domain="${domain,,}"
  domain="${domain%.}"
  [[ "$domain" == *.ts.net ]]
}

# resolve_tailscale_dns_name
# Resolves the node's Tailscale MagicDNS FQDN (trailing dot stripped) from TAILSCALE_DNS_NAME
# env override or `tailscale status --self --json` / `tailscale status --json`.
resolve_tailscale_dns_name() {
  local dns="${TAILSCALE_DNS_NAME:-}"
  if [[ -z "$dns" ]] && cmd_exists tailscale; then
    local status_json=""
    status_json="$(tailscale status --self --json 2>/dev/null || true)"
    if [[ -z "$status_json" || "$status_json" != *"DNSName"* ]]; then
      status_json="$(tailscale status --json 2>/dev/null || true)"
    fi
    if [[ -n "$status_json" ]]; then
      if cmd_exists python3; then
        dns="$(printf '%s' "$status_json" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
    print(((d.get("Self") or {}).get("DNSName") or "").rstrip("."))
except Exception:
    pass' 2>/dev/null || true)"
      elif cmd_exists jq; then
        dns="$(printf '%s' "$status_json" | jq -r '.Self.DNSName // empty' 2>/dev/null | sed 's/\.$//' || true)"
      else
        dns="$(printf '%s\n' "$status_json" | awk '
          /"Self"[[:space:]]*:/ { in_self=1 }
          in_self && /"DNSName"[[:space:]]*:/ {
            sub(/.*"DNSName"[[:space:]]*:[[:space:]]*"/, "")
            sub(/".*/, "")
            sub(/\.$/, "")
            print
            exit
          }
        ' || true)"
      fi
    fi
  fi
  dns="${dns#"${dns%%[![:space:]]*}"}"
  dns="${dns%"${dns##*[![:space:]]}"}"
  dns="${dns%.}"
  if is_valid_domain "$dns"; then
    printf '%s\n' "$dns"
    return 0
  fi
  return 1
}

# resolve_service_domain <current_val> <subdomain_prefix>
# Resolves a service's Traefik Host domain from current value, TRAEFIK_DOMAIN_MODE, and BASE_DOMAIN.
resolve_service_domain() {
  local current="${1:-}"
  local prefix="$2"
  local base="${BASE_DOMAIN:-}"
  local mode="${TRAEFIK_DOMAIN_MODE:-}"
  mode="${mode,,}"

  if [[ -n "$current" ]] && ! is_placeholder_domain "$current"; then
    printf '%s\n' "$current"
    return 0
  fi

  if [[ "$mode" == "tailscale" ]] || is_tailscale_dns_domain "$base"; then
    if [[ -n "$base" ]] && ! is_placeholder_domain "$base"; then
      printf '%s\n' "$base"
      return 0
    fi
  fi

  if [[ -n "$base" ]] && ! is_placeholder_domain "$base"; then
    printf '%s.%s\n' "$prefix" "$base"
    return 0
  fi

  printf '%s\n' "${current:-${prefix}.example.com}"
}

# resolve_traefik_cert_resolver [domain]
# Returns "tailscale" when using Tailscale MagicDNS TLS, else TRAEFIK_CERT_RESOLVER (default letsencrypt).
resolve_traefik_cert_resolver() {
  local domain="${1:-${BASE_DOMAIN:-}}"
  local acme_mode="${TRAEFIK_ACME_MODE:-}"
  acme_mode="${acme_mode,,}"

  if [[ "$acme_mode" == "tailscale" ]] || is_tailscale_dns_domain "$domain"; then
    printf 'tailscale\n'
    return 0
  fi
  printf '%s\n' "${TRAEFIK_CERT_RESOLVER:-letsencrypt}"
}

# run_check_or_prompt_env <var_name> <label> <check_fn> <status_fn> <prompt_msg> <skip_reason> <apply_fn>
# Same as run_check_or_prompt, but honors yes|no|ask overrides from <var_name>.
run_check_or_prompt_env() {
  local var_name="$1"
  local label="$2"
  local check_fn="$3"
  local status_fn="$4"
  local prompt_msg="$5"
  local skip_reason="$6"
  local apply_fn="$7"

  if "$check_fn"; then
    log_ok "$label — already configured."
    COUNT_OK=$((COUNT_OK + 1))
    if ! prompt_reconfigure "$label" "Reconfigure ${label}?" "Skip (default) to keep current configuration untouched."; then
      return 0
    fi
    log_run "Reconfiguring: $label"
    local prev_reconf="${VPS_RECONFIGURING:-0}"
    export VPS_RECONFIGURING=1
    _VPS_APPLY_HARD_ERR=0
    if run_with_retry "$label" "$apply_fn"; then
      export VPS_RECONFIGURING="$prev_reconf"
      log_ok "$label — reconfigured."
      COUNT_RUN=$((COUNT_RUN + 1))
    else
      export VPS_RECONFIGURING="$prev_reconf"
      if [[ "${_VPS_APPLY_HARD_ERR:-0}" == "1" ]]; then
        log_err "$label — reconfiguration aborted."
        COUNT_ERR=$((COUNT_ERR + 1))
      else
        log_warn "$label — reconfiguration failed (continuing)."
        COUNT_WARN=$((COUNT_WARN + 1))
      fi
    fi
    return 0
  fi

  if [[ -n "$status_fn" && "$status_fn" != "-" ]]; then
    "$status_fn"
  fi

  if ! prompt_yn_or_env "$var_name" "$prompt_msg" "$skip_reason"; then
    log_skip "$label"
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  log_run "$label"
  _VPS_APPLY_HARD_ERR=0
  if run_with_retry "$label" "$apply_fn"; then
    log_ok "$label — applied."
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    if [[ "${_VPS_APPLY_HARD_ERR:-0}" == "1" ]]; then
      log_err "$label — failed."
      COUNT_ERR=$((COUNT_ERR + 1))
    else
      log_warn "$label — failed (continuing)."
      COUNT_WARN=$((COUNT_WARN + 1))
    fi
  fi
  return 0
}

# resolve_vps_timezone [env_file]
# Resolves VPS_TIMEZONE from env -> timedatectl -> /etc/timezone -> /etc/localtime -> UTC.
# Exports VPS_TIMEZONE and persists it back to [env_file] when present.
resolve_vps_timezone() {
  local target_env="${1:-$ENV_FILE}"
  local tz="${VPS_TIMEZONE:-}"

  if [[ -z "$tz" ]] && cmd_exists timedatectl; then
    local td_tz=""
    td_tz="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    td_tz="${td_tz#"${td_tz%%[![:space:]]*}"}"
    td_tz="${td_tz%"${td_tz##*[![:space:]]}"}"
    if [[ -n "$td_tz" && "$td_tz" != "n/a" ]]; then
      tz="$td_tz"
    fi
  fi

  if [[ -z "$tz" && -f "$TIMEZONE_FILE" ]]; then
    local etc_tz=""
    etc_tz="$(awk 'NF {print $1; exit}' "$TIMEZONE_FILE" 2>/dev/null || true)"
    if [[ -n "$etc_tz" ]]; then
      tz="$etc_tz"
    fi
  fi

  if [[ -z "$tz" && -e "$LOCALTIME_FILE" ]]; then
    local link_target=""
    link_target="$(readlink -f "$LOCALTIME_FILE" 2>/dev/null || true)"
    if [[ "$link_target" == */zoneinfo/* ]]; then
      tz="${link_target##*/zoneinfo/}"
    fi
  fi

  if [[ -z "$tz" ]]; then
    tz="UTC"
  fi

  export VPS_TIMEZONE="$tz"
  if [[ "$DRY_RUN" != "1" && -f "$target_env" ]]; then
    set_env_var "VPS_TIMEZONE" "$tz" "$target_env" || true
  fi
  printf '%s\n' "$tz"
}

# _mem_to_mib <human_mem_string>
# Normalizes strings like 256m, 1.5g, 1536m, 2g into integer MiB.
_mem_to_mib() {
  local raw="$1"
  local lower="${raw,,}"
  lower="${lower//[[:space:]]/}"
  [[ -n "$lower" ]] || return 1

  if [[ "$lower" =~ ^([0-9]+([.][0-9]+)?)(g|gb|gib)$ ]]; then
    awk -v n="${BASH_REMATCH[1]}" 'BEGIN { printf "%d\n", int(n * 1024 + 0.5) }'
    return 0
  elif [[ "$lower" =~ ^([0-9]+([.][0-9]+)?)(m|mb|mib)?$ ]]; then
    awk -v n="${BASH_REMATCH[1]}" 'BEGIN { printf "%d\n", int(n + 0.5) }'
    return 0
  elif [[ "$lower" =~ ^([0-9]+([.][0-9]+)?)(k|kb|kib)$ ]]; then
    awk -v n="${BASH_REMATCH[1]}" 'BEGIN { printf "%d\n", int(n / 1024 + 0.5) }'
    return 0
  fi
  return 1
}

# calc_memswap_limit <mem_limit> <swap_add>
# Computes memswap_limit = mem_mib + swap_add_mib and returns e.g. "1280m".
calc_memswap_limit() {
  local mem_str="$1"
  local swap_str="${2:-0m}"
  local mem_mib="" swap_mib=""
  mem_mib="$(_mem_to_mib "$mem_str")" || return 1
  swap_mib="$(_mem_to_mib "$swap_str")" || return 1
  printf '%sm\n' $((mem_mib + swap_mib))
}
