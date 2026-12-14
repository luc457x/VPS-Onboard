#!/usr/bin/env bash
# Phase 6 Block 2: Optional Google Drive Mount via rclone (FUSE3) + OpenBot Workspace Binding
# - Installs rclone and fuse3, enables user_allow_other in /etc/fuse.conf
# - Prompts for optional custom Google Cloud OAuth Client ID/Secret (or defaults to rclone's shared key)
# - Supports pre-populated env vars (GDRIVE_RCLONE_TOKEN / GDRIVE_CLIENT_ID / GDRIVE_CLIENT_SECRET)
#   and interactive terminal token paste or native `rclone config`
# - Ensures the `.agents` folder exists inside Google Drive (skips if already created)
# - Deploys rclone-gdrive.service mounting ONLY `${GDRIVE_REMOTE_NAME}:${GDRIVE_REMOTE_FOLDER}`
#   at `${GDRIVE_MOUNT_PATH}` (default /srv/gdrive) with bounded VFS cache
# - Binds `${GDRIVE_MOUNT_PATH}` -> `/workspace/gdrive:rslave` in OpenBot and restarts OpenBot

RCLONE_CONFIG_FILE="${RCLONE_CONFIG_FILE:-/root/.config/rclone/rclone.conf}"
FUSE_CONF_FILE="${FUSE_CONF_FILE:-/etc/fuse.conf}"
SYSTEMD_UNIT_DIR="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
_GDRIVE_AUTH_RETRY=0

_gdrive_remote_name() {
  printf '%s\n' "${GDRIVE_REMOTE_NAME:-gdrive}"
}

_gdrive_remote_folder() {
  printf '%s\n' "${GDRIVE_REMOTE_FOLDER:-.agents}"
}

_gdrive_mount_path() {
  printf '%s\n' "${GDRIVE_MOUNT_PATH:-${SRV_ROOT:-/srv}/gdrive}"
}

_gdrive_rclone_has_remote() {
  local remote="$1"
  [[ -f "$RCLONE_CONFIG_FILE" ]] && grep -Fxq "[${remote}]" "$RCLONE_CONFIG_FILE"
}

_gdrive_remote_has_token() {
  local remote="$1"
  [[ -f "$RCLONE_CONFIG_FILE" ]] || return 1

  if cmd_exists python3; then
    python3 - "$RCLONE_CONFIG_FILE" "$remote" <<'PY' >/dev/null 2>&1
import configparser, sys
cp = configparser.RawConfigParser()
cp.optionxform = str
cp.read(sys.argv[1], encoding="utf-8")
remote = sys.argv[2]
val = cp.get(remote, "token", fallback="").strip() if cp.has_section(remote) else ""
sys.exit(0 if val else 1)
PY
    return $?
  fi

  awk -v sec="[$remote]" '
    $0 == sec { in_sec=1; next }
    /^\[/ { in_sec=0 }
    in_sec && /^[[:space:]]*token[[:space:]]*=[[:space:]]*[^[:space:]]+/ { found=1; exit 0 }
    END { exit(found ? 0 : 1) }
  ' "$RCLONE_CONFIG_FILE"
}

_gdrive_normalize_token_input() {
  local raw="$1"
  if cmd_exists python3; then
    python3 - "$raw" <<'PY'
import base64
import json
import re
import sys

raw = sys.argv[1].strip()
if not raw:
    print("OAuth token input is empty.", file=sys.stderr)
    sys.exit(1)

lines = []
for line in raw.splitlines():
    s = line.strip()
    if not s:
        continue
    if s.startswith("Paste the following") or s.startswith("--->") or s.startswith("<---"):
        continue
    lines.append(s)

cleaned = " ".join(lines).strip()
if len(cleaned) >= 2 and cleaned[0] == cleaned[-1] and cleaned[0] in ("'", '"'):
    cleaned = cleaned[1:-1].strip()

obj = None
candidates = [cleaned]
m = re.search(r"\{.*\}", cleaned, flags=re.DOTALL)
if m:
    candidates.append(m.group(0))

for cand in candidates:
    try:
        parsed = json.loads(cand)
        if isinstance(parsed, dict):
            obj = parsed
            break
    except Exception:
        pass

if obj is None:
    b64 = re.sub(r"\s+", "", cleaned)
    if b64:
        padded = b64 + ("=" * ((4 - len(b64) % 4) % 4))
        for decoder in (base64.b64decode, base64.urlsafe_b64decode):
            try:
                decoded = decoder(padded.encode("ascii")).decode("utf-8")
                parsed = json.loads(decoded)
                if isinstance(parsed, dict):
                    obj = parsed
                    break
            except Exception:
                pass

if obj is None or not (obj.get("access_token") or obj.get("refresh_token")):
    print("Invalid rclone OAuth token: expected a JSON token object (or base64-encoded rclone token) containing access_token or refresh_token.", file=sys.stderr)
    sys.exit(1)

print(json.dumps(obj, separators=(",", ":")))
PY
    return $?
  fi

  raw="${raw#"${raw%%[![:space:]]*}"}"
  raw="${raw%"${raw##*[![:space:]]}"}"
  if [[ "$raw" == \{*\} ]]; then
    printf '%s\n' "$raw"
    return 0
  fi
  log_err "Invalid rclone OAuth token format (expected JSON object)."
  return 1
}

_gdrive_read_token_paste() {
  local first_line=""
  printf 'Paste rclone OAuth token (JSON or base64): ' >&2
  if ! IFS= read -r first_line; then
    printf '\n' >&2
    return 1
  fi

  local collected="$first_line"
  if [[ "$first_line" == *"Paste the following"* || ( "$first_line" == *"--->"* && "$first_line" != *"{"* ) ]]; then
    local extra="" i=0
    while (( i < 6 )); do
      if ! IFS= read -r extra; then
        break
      fi
      collected+=$'\n'"$extra"
      i=$((i + 1))
      if [[ "$extra" == *"<---"* || "$extra" == *"{"*"}"* ]]; then
        break
      fi
    done
  fi
  printf '%s\n' "$collected"
}

gdrive_mount_check() {
  local remote=""
  remote="$(_gdrive_remote_name)"
  cmd_exists rclone || return 1
  _gdrive_rclone_has_remote "$remote" || return 1
  [[ -f "${SYSTEMD_UNIT_DIR}/rclone-gdrive.service" ]] || return 1
  if has_systemd; then
    systemctl is-enabled --quiet rclone-gdrive.service 2>/dev/null || return 1
    systemctl is-active --quiet rclone-gdrive.service 2>/dev/null || return 1
  fi
  return 0
}

gdrive_mount_status() {
  local remote="" folder="" mount_path=""
  remote="$(_gdrive_remote_name)"
  folder="$(_gdrive_remote_folder)"
  mount_path="$(_gdrive_mount_path)"
  if ! cmd_exists rclone; then
    log_info "rclone is not installed."
  elif ! _gdrive_rclone_has_remote "$remote"; then
    log_info "rclone remote '[${remote}]' is not configured in ${RCLONE_CONFIG_FILE}."
  else
    log_info "Google Drive mount service (rclone-gdrive.service -> ${remote}:${folder} at ${mount_path}) is not yet installed/active."
  fi
}

_gdrive_ensure_packages() {
  local need_rclone=0 need_fuse=0
  cmd_exists rclone || need_rclone=1
  if ! cmd_exists fusermount3 && ! cmd_exists fusermount; then
    need_fuse=1
  fi

  if [[ "$need_rclone" -eq 0 && "$need_fuse" -eq 0 ]]; then
    return 0
  fi

  local pkgs=()
  [[ "$need_rclone" -eq 1 ]] && pkgs+=(rclone)
  [[ "$need_fuse" -eq 1 ]] && pkgs+=(fuse3)

  log_info "Installing Google Drive mount packages: ${pkgs[*]}..."
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}"; then
    if [[ "$need_fuse" -eq 1 ]]; then
      local fallback_pkgs=()
      [[ "$need_rclone" -eq 1 ]] && fallback_pkgs+=(rclone)
      fallback_pkgs+=(fuse)
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${fallback_pkgs[@]}" || return 1
    else
      return 1
    fi
  fi
  cmd_exists rclone
}

_gdrive_enable_fuse_allow_other() {
  local fuse_dir=""
  fuse_dir="$(dirname "$FUSE_CONF_FILE")"
  mkdir -p "$fuse_dir" || return 1

  if [[ -f "$FUSE_CONF_FILE" ]]; then
    if grep -Eq '^[[:space:]]*user_allow_other([[:space:]]|$)' "$FUSE_CONF_FILE"; then
      return 0
    fi
    if grep -Eq '^[[:space:]]*#[[:space:]]*user_allow_other([[:space:]]|$)' "$FUSE_CONF_FILE"; then
      local tmp_fuse=""
      tmp_fuse="$(mktemp "${fuse_dir}/.fuse.conf.XXXXXX")" || return 1
      sed -E 's/^[[:space:]]*#[[:space:]]*user_allow_other([[:space:]]|$)/user_allow_other\1/' "$FUSE_CONF_FILE" > "$tmp_fuse" || {
        rm -f "$tmp_fuse"
        return 1
      }
      chmod 644 "$tmp_fuse" || { rm -f "$tmp_fuse"; return 1; }
      mv "$tmp_fuse" "$FUSE_CONF_FILE" || { rm -f "$tmp_fuse"; return 1; }
      return 0
    fi
  fi

  printf 'user_allow_other\n' >> "$FUSE_CONF_FILE" || return 1
  chmod 644 "$FUSE_CONF_FILE" 2>/dev/null || true
  return 0
}

_gdrive_write_rclone_section() {
  local cfg_path="$1"
  local remote="$2"
  local client_id="$3"
  local client_secret="$4"
  local token_json="$5"

  mkdir -p "$(dirname "$cfg_path")" || return 1
  chmod 700 "$(dirname "$cfg_path")" 2>/dev/null || true

  if cmd_exists python3; then
    python3 - "$cfg_path" "$remote" "$client_id" "$client_secret" "$token_json" <<'PY' || return 1
import configparser
import json
import os
import sys
import tempfile

cfg_path, remote, client_id, client_secret, token_json = sys.argv[1:6]

if token_json:
    try:
        parsed = json.loads(token_json)
        if not isinstance(parsed, dict):
            raise ValueError("token must be a JSON object")
        token_json = json.dumps(parsed, separators=(",", ":"))
    except Exception as exc:
        print(f"Invalid rclone OAuth JSON token: {exc}", file=sys.stderr)
        sys.exit(1)

cp = configparser.RawConfigParser()
cp.optionxform = str
if os.path.isfile(cfg_path):
    cp.read(cfg_path, encoding="utf-8")

existing_token = cp.get(remote, "token", fallback="") if cp.has_section(remote) else ""
if not cp.has_section(remote):
    cp.add_section(remote)

cp.set(remote, "type", "drive")
cp.set(remote, "scope", "drive")

if client_id:
    cp.set(remote, "client_id", client_id)
elif cp.has_option(remote, "client_id"):
    cp.remove_option(remote, "client_id")

if client_secret:
    cp.set(remote, "client_secret", client_secret)
elif cp.has_option(remote, "client_secret"):
    cp.remove_option(remote, "client_secret")

effective_token = token_json or existing_token
if effective_token:
    cp.set(remote, "token", effective_token)

cfg_dir = os.path.dirname(os.path.abspath(cfg_path)) or "."
os.makedirs(cfg_dir, exist_ok=True)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=cfg_dir, prefix=".rclone.conf.", delete=False
    ) as f:
        tmp_path = f.name
        os.chmod(tmp_path, 0o600)
        cp.write(f)
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, cfg_path)
    tmp_path = None
finally:
    if tmp_path and os.path.exists(tmp_path):
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
PY
  else
    local tmp_cfg=""
    tmp_cfg="$(mktemp "$(dirname "$cfg_path")/.rclone.conf.XXXXXX")" || return 1
    chmod 600 "$tmp_cfg" || { rm -f "$tmp_cfg"; return 1; }
    {
      printf '[%s]\n' "$remote"
      printf 'type = drive\n'
      printf 'scope = drive\n'
      [[ -n "$client_id" ]] && printf 'client_id = %s\n' "$client_id"
      [[ -n "$client_secret" ]] && printf 'client_secret = %s\n' "$client_secret"
      [[ -n "$token_json" ]] && printf 'token = %s\n' "$token_json"
    } > "$tmp_cfg"
    mv "$tmp_cfg" "$cfg_path" || { rm -f "$tmp_cfg"; return 1; }
    chmod 600 "$cfg_path" || return 1
  fi
  return 0
}

_gdrive_prompt_oauth_and_configure() {
  local remote="$1"

  local retry_auth="${_GDRIVE_AUTH_RETRY:-0}"
  _GDRIVE_AUTH_RETRY=0

  local client_id="${GDRIVE_CLIENT_ID:-}"
  local client_secret="${GDRIVE_CLIENT_SECRET:-}"
  local token_json="${GDRIVE_RCLONE_TOKEN:-}"
  if [[ "$retry_auth" -eq 1 ]]; then
    token_json=""
    GDRIVE_RCLONE_TOKEN=""
  fi

  if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    if [[ "$retry_auth" -eq 1 ]] || [[ -z "$client_id" && -z "$client_secret" ]] || [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
      log_info "Step 1/2: Google Cloud OAuth credentials for remote '[${remote}]'"
      if prompt_yes_no \
        "Use your own Google Cloud OAuth Client ID & Secret? (No = use rclone's default shared key)" \
        "Using your own Google Cloud OAuth app (set to 'In Production') avoids rclone's shared key rate limits and revocation risk."; then
        local cur_id="$client_id" cur_sec="$client_secret"
        GDRIVE_CLIENT_ID=""
        GDRIVE_CLIENT_SECRET=""
        client_id="$(prompt_value_or_env GDRIVE_CLIENT_ID "Google Cloud OAuth Client ID" "$cur_id")"
        client_secret="$(prompt_secret_or_env GDRIVE_CLIENT_SECRET "Google Cloud OAuth Client Secret${cur_sec:+ (Enter to keep existing)}" "$cur_sec")"
      else
        client_id=""
        client_secret=""
        log_info "Using rclone's default shared Google OAuth key."
      fi
    fi
  elif [[ -z "$client_id" && -z "$client_secret" ]]; then
    log_info "Using rclone's default shared Google OAuth key."
  fi

  export GDRIVE_CLIENT_ID="$client_id"
  export GDRIVE_CLIENT_SECRET="$client_secret"
  if [[ "$DRY_RUN" != "1" && -f "${ENV_FILE:-}" ]]; then
    set_env_var "GDRIVE_CLIENT_ID" "$client_id" "$ENV_FILE" || true
    set_env_var "GDRIVE_CLIENT_SECRET" "$client_secret" "$ENV_FILE" || true
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" && -f "$RCLONE_CONFIG_FILE" ]]; then
    archive_config_file "$RCLONE_CONFIG_FILE" "gdrive" || true
  fi

  # Pre-write [remote] with client_id/client_secret BEFORE OAuth so interactive flows never ask for them again.
  if [[ -n "$token_json" ]]; then
    local norm_env_token=""
    norm_env_token="$(_gdrive_normalize_token_input "$token_json")" || return 1
    token_json="$norm_env_token"
  fi
  _gdrive_write_rclone_section "$RCLONE_CONFIG_FILE" "$remote" "$client_id" "$client_secret" "$token_json" || return 1

  local need_auth=0
  if [[ "$retry_auth" -eq 1 ]]; then
    need_auth=1
  elif [[ -n "$token_json" ]]; then
    need_auth=0
  elif _gdrive_remote_has_token "$remote"; then
    if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      if prompt_yes_no "Re-authenticate Google Drive OAuth token for '[${remote}]'?" "Skip (default) to keep your existing OAuth token."; then
        need_auth=1
      fi
    fi
  else
    need_auth=1
  fi

  if [[ "$need_auth" -eq 1 ]]; then
    if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
      log_err "Google Drive OAuth token not configured for '[${remote}]' (set GDRIVE_RCLONE_TOKEN or run interactively)."
      return 1
    fi

    log_info "Step 2/2: Authorize Google Drive remote '[${remote}]' (Client ID & Secret already saved to ${RCLONE_CONFIG_FILE})."
    local auth_choice=""
    auth_choice="$(prompt_choice \
      "Choose how to authorize Google Drive on this headless VPS:
  [1] Paste OAuth token from another computer (runs 'rclone authorize' locally — recommended)
  [2] Authorize via SSH tunnel from this VPS (no local rclone needed; uses 'rclone config reconnect')
  [3] Advanced: open raw 'rclone config' menu (edit pre-created '[${remote}]' remote)" \
      "Select authorization method [1/2/3] (default: 1)" \
      "Your OAuth Client ID & Secret are already saved in ${RCLONE_CONFIG_FILE} and will not be asked again in options 1 or 2.")"

    auth_choice="${auth_choice#"${auth_choice%%[![:space:]]*}"}"
    auth_choice="${auth_choice%"${auth_choice##*[![:space:]]}"}"

    local direct_token=""
    if [[ "$auth_choice" == \{* || "$auth_choice" == *"Paste the following"* || ( ${#auth_choice} -gt 20 && "$auth_choice" != "skip" ) ]]; then
      direct_token="$auth_choice"
      auth_choice="1"
    elif [[ -z "$auth_choice" ]]; then
      auth_choice="1"
    fi

    case "$auth_choice" in
      1)
        local pasted_token="$direct_token"
        if [[ -z "$pasted_token" ]]; then
          log_info "Step 1: On a computer with a browser and rclone installed, run:"
          if [[ -n "$client_id" && -n "$client_secret" ]]; then
            log_info "  rclone authorize \"drive\" \"${client_id}\" \"<your-client-secret>\""
            log_info "  (Replace <your-client-secret> with the secret you entered in Step 1 — hidden here for security.)"
          else
            log_info "  rclone authorize \"drive\""
          fi
          log_info "Step 2: Sign in to Google in the browser that opens and allow access."
          log_info "Step 3: Copy the token block printed in your terminal and paste it below."
          pasted_token="$(_gdrive_read_token_paste)" || return 1
        fi
        local normalized_token=""
        normalized_token="$(_gdrive_normalize_token_input "$pasted_token")" || return 1
        _gdrive_write_rclone_section "$RCLONE_CONFIG_FILE" "$remote" "$client_id" "$client_secret" "$normalized_token" || return 1
        ;;
      2)
        local host_hint="" user_hint="${ADMIN_USER:-root}"
        if declare -F resolve_tailscale_ip >/dev/null 2>&1; then
          host_hint="$(resolve_tailscale_ip 2>/dev/null || true)"
        fi
        host_hint="${host_hint:-<vps-ip>}"
        log_info "Step 1: In a NEW terminal on your local computer, run:"
        log_info "  ssh -L 53682:127.0.0.1:53682 ${user_hint}@${host_hint}"
        log_info "Step 2: Press Enter here to run 'rclone config reconnect ${remote}:' (your Client ID & Secret are already saved and will NOT be asked again)."
        log_info "Step 3: Answer 'y' to use web browser, then open the http://127.0.0.1:53682/auth?... URL in your local browser."
        printf 'Press Enter once your SSH tunnel is open (or Ctrl+C to cancel)... ' >&2
        IFS= read -r _ || true

        if [[ -t 0 && -r /dev/tty && "${FORCE_INTERACTIVE:-0}" != "1" ]]; then
          rclone --config "$RCLONE_CONFIG_FILE" config reconnect "${remote}:" </dev/tty || return 1
        else
          rclone --config "$RCLONE_CONFIG_FILE" config reconnect "${remote}:" || return 1
        fi
        chmod 600 "$RCLONE_CONFIG_FILE" 2>/dev/null || true
        if ! _gdrive_remote_has_token "$remote"; then
          log_err "rclone remote '[${remote}]' still has no OAuth token after reconnect."
          return 1
        fi
        ;;
      3)
        log_info "Remote '[${remote}]' is already pre-created in ${RCLONE_CONFIG_FILE} with your Client ID & Secret."
        log_info "Choose 'e' (Edit existing remote) -> '${remote}' rather than creating a new remote."
        if [[ -t 0 && -r /dev/tty && "${FORCE_INTERACTIVE:-0}" != "1" ]]; then
          rclone --config "$RCLONE_CONFIG_FILE" config </dev/tty || return 1
        else
          rclone --config "$RCLONE_CONFIG_FILE" config || return 1
        fi
        chmod 600 "$RCLONE_CONFIG_FILE" 2>/dev/null || true
        if ! _gdrive_remote_has_token "$remote"; then
          log_err "rclone remote '[${remote}]' has no OAuth token configured in ${RCLONE_CONFIG_FILE}."
          return 1
        fi
        ;;
      *)
        log_err "Invalid Google Drive authorization selection '${auth_choice}' (expected 1, 2, or 3)."
        return 1
        ;;
    esac
  fi

  if ! _gdrive_rclone_has_remote "$remote"; then
    log_err "rclone remote '[${remote}]' was not found in ${RCLONE_CONFIG_FILE}."
    return 1
  fi
  chmod 600 "$RCLONE_CONFIG_FILE" 2>/dev/null || true
  return 0
}

_gdrive_ensure_remote_folder() {
  local remote="$1"
  local folder="$2"

  local clean_folder="${folder#/}"
  clean_folder="${clean_folder%/}"
  if [[ -z "$clean_folder" ]]; then
    return 0
  fi

  local existing=""
  existing="$(rclone --config "$RCLONE_CONFIG_FILE" lsf --dirs-only "${remote}:" 2>/dev/null || true)"
  if printf '%s\n' "$existing" | grep -Fxq "${clean_folder}/"; then
    log_ok "Google Drive folder '${remote}:${clean_folder}' already exists — skipping creation."
    return 0
  fi

  log_info "Creating Google Drive folder '${remote}:${clean_folder}'..."
  rclone --config "$RCLONE_CONFIG_FILE" mkdir "${remote}:${clean_folder}" || {
    log_err "Failed to create Google Drive folder '${remote}:${clean_folder}' (verify OAuth token & Drive API access)."
    return 1
  }
  log_ok "Created Google Drive folder '${remote}:${clean_folder}'."
  return 0
}

_gdrive_write_systemd_service() {
  local remote="$1"
  local folder="$2"
  local mount_path="$3"
  local uid="${OPENBOT_UID:-1000}"
  local gid="${OPENBOT_GID:-1000}"
  local cache_dir="${GDRIVE_CACHE_DIR:-/var/cache/rclone-gdrive}"
  local cache_max_size="${GDRIVE_VFS_CACHE_MAX_SIZE:-2G}"
  local cache_max_age="${GDRIVE_VFS_CACHE_MAX_AGE:-24h}"
  local rclone_bin="" fusermount_bin=""
  rclone_bin="$(command -v rclone 2>/dev/null || printf '/usr/bin/rclone')"
  fusermount_bin="$(command -v fusermount3 2>/dev/null || command -v fusermount 2>/dev/null || printf '/usr/bin/fusermount3')"

  local clean_folder="${folder#/}"
  clean_folder="${clean_folder%/}"
  local remote_target="${remote}:${clean_folder}"

  mkdir -p "$mount_path" "$cache_dir" "$SYSTEMD_UNIT_DIR" || return 1
  if [[ "$(id -u)" -eq 0 ]]; then
    chown "${uid}:${gid}" "$mount_path" 2>/dev/null || true
  fi

  local svc_file="${SYSTEMD_UNIT_DIR}/rclone-gdrive.service"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" && -f "$svc_file" ]]; then
    archive_config_file "$svc_file" "gdrive" || true
  fi

  cat > "$svc_file" <<EOF
[Unit]
Description=VPS-Onboard Google Drive FUSE Mount (${remote_target})
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
Environment=RCLONE_CONFIG=${RCLONE_CONFIG_FILE}
ExecStartPre=/bin/mkdir -p ${mount_path} ${cache_dir}
ExecStart=${rclone_bin} mount ${remote_target} ${mount_path} \\
  --config ${RCLONE_CONFIG_FILE} \\
  --allow-other \\
  --uid ${uid} \\
  --gid ${gid} \\
  --umask 007 \\
  --vfs-cache-mode full \\
  --vfs-cache-max-size ${cache_max_size} \\
  --vfs-cache-max-age ${cache_max_age} \\
  --cache-dir ${cache_dir} \\
  --dir-cache-time 1m \\
  --poll-interval 15s \\
  --vfs-read-chunk-size 32M \\
  --vfs-read-chunk-size-limit 256M
ExecStartPost=-/bin/mount --make-rshared ${mount_path}
ExecStop=${fusermount_bin} -uz ${mount_path}
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$svc_file" || return 1

  if has_systemd; then
    systemctl daemon-reload || return 1
    if systemctl is-active --quiet rclone-gdrive.service 2>/dev/null; then
      systemctl restart rclone-gdrive.service || return 1
    else
      systemctl enable --now rclone-gdrive.service || return 1
    fi
  fi
  return 0
}

_gdrive_bind_and_restart_openbot() {
  local mount_path="$1"
  local remote="$2"
  local folder="$3"

  if [[ "${GDRIVE_BIND_OPENBOT:-true}" != "true" ]]; then
    log_info "GDRIVE_BIND_OPENBOT=false — skipping OpenBot workspace bind."
    return 0
  fi

  local ob_dir="${SRV_ROOT:-/srv}/openbot"
  local compose_file="${ob_dir}/docker-compose.yml"
  local ob_gdrive_dir="${ob_dir}/workspace/gdrive"
  local uid="${OPENBOT_UID:-1000}"
  local gid="${OPENBOT_GID:-1000}"

  if [[ ! -f "$compose_file" ]]; then
    log_info "OpenBot is not deployed yet (${compose_file} missing); future OpenBot deploys will bind ${mount_path} -> /workspace/gdrive:rslave."
    return 0
  fi

  mkdir -p "$ob_gdrive_dir" || return 1
  if [[ "$(id -u)" -eq 0 ]]; then
    chown "${uid}:${gid}" "$ob_gdrive_dir" 2>/dev/null || true
  fi

  local expected_mount="${mount_path}:/workspace/gdrive:rslave"
  if ! grep -Fq "$expected_mount" "$compose_file"; then
    archive_config_file "$compose_file" "openbot" || true
    if cmd_exists python3; then
      python3 - "$compose_file" "$expected_mount" <<'PY' || return 1
import re
import sys

path, mount_line = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    lines = f.readlines()

out = []
replaced = False
cur_svc = None
in_services = False
for line in lines:
    stripped = line.strip()
    if not line.startswith(" ") and not line.startswith("\t") and stripped:
        in_services = (stripped == "services:")
        cur_svc = None
    elif in_services:
        m_svc = re.match(r"^  ([A-Za-z0-9_.-]+):\s*$", line)
        if m_svc:
            cur_svc = m_svc.group(1)

    if cur_svc == "openbot" and re.search(r":/workspace/gdrive(:[A-Za-z0-9_,]+)?\s*$", line):
        indent = line[:len(line) - len(line.lstrip())]
        out.append(f"{indent}- {mount_line}\n")
        replaced = True
    else:
        out.append(line)

if not replaced:
    inserted = False
    out2 = []
    cur_svc = None
    in_services = False
    for line in out:
        stripped = line.strip()
        if not line.startswith(" ") and not line.startswith("\t") and stripped:
            in_services = (stripped == "services:")
            cur_svc = None
        elif in_services:
            m_svc = re.match(r"^  ([A-Za-z0-9_.-]+):\s*$", line)
            if m_svc:
                cur_svc = m_svc.group(1)

        out2.append(line)
        if not inserted and cur_svc == "openbot" and re.search(r":/workspace\s*$", line):
            indent = line[:len(line) - len(line.lstrip())]
            out2.append(f"{indent}- {mount_line}\n")
            inserted = True
    if not inserted:
        print("Could not locate OpenBot /workspace volume entry in docker-compose.yml.", file=sys.stderr)
        sys.exit(1)
    out = out2

with open(path, "w", encoding="utf-8") as f:
    f.writelines(out)
PY
    else
      log_err "python3 is required to update ${compose_file} safely."
      return 1
    fi
    log_ok "Bound ${mount_path} -> /workspace/gdrive:rslave in ${compose_file}."
  else
    log_ok "OpenBot compose already binds ${expected_mount}."
  fi

  validate_compose_file "$ob_dir" || {
    log_err "Compose validation failed for OpenBot after adding Google Drive bind."
    return 1
  }

  local env_arg=()
  if [[ -f "${ob_dir}/.env" ]]; then
    env_arg=(--env-file "${ob_dir}/.env")
  fi

  if cmd_exists docker && docker info >/dev/null 2>&1; then
    log_run "Restarting OpenBot so /workspace/gdrive (${remote}:${folder}) appears inside the container"
    if docker compose version >/dev/null 2>&1; then
      docker compose -f "$compose_file" "${env_arg[@]}" up -d --force-recreate || return 1
    elif cmd_exists docker-compose; then
      docker-compose -f "$compose_file" "${env_arg[@]}" up -d --force-recreate || return 1
    else
      log_warn "Docker Compose binary not found; restart OpenBot manually to mount /workspace/gdrive."
      return 0
    fi
    log_ok "OpenBot restarted with Google Drive (${remote}:${folder}) mounted at /workspace/gdrive."
  else
    log_info "Docker daemon not reachable; start/restart OpenBot later to mount /workspace/gdrive."
  fi
  return 0
}

gdrive_mount_apply() {
  local remote="" folder="" mount_path=""
  remote="$(_gdrive_remote_name)"
  folder="$(_gdrive_remote_folder)"
  mount_path="$(_gdrive_mount_path)"

  _gdrive_ensure_packages || return 1
  _gdrive_enable_fuse_allow_other || return 1
  _gdrive_prompt_oauth_and_configure "$remote" || return 1
  if ! _gdrive_ensure_remote_folder "$remote" "$folder"; then
    if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      _GDRIVE_AUTH_RETRY=1
    fi
    return 1
  fi
  _gdrive_write_systemd_service "$remote" "$folder" "$mount_path" || return 1

  export GDRIVE_REMOTE_NAME="$remote"
  export GDRIVE_REMOTE_FOLDER="$folder"
  export GDRIVE_MOUNT_PATH="$mount_path"
  export GDRIVE_BIND_OPENBOT="${GDRIVE_BIND_OPENBOT:-true}"
  if [[ "$DRY_RUN" != "1" && -f "${ENV_FILE:-}" ]]; then
    set_env_var "GDRIVE_REMOTE_NAME" "$remote" "$ENV_FILE" || true
    set_env_var "GDRIVE_REMOTE_FOLDER" "$folder" "$ENV_FILE" || true
    set_env_var "GDRIVE_MOUNT_PATH" "$mount_path" "$ENV_FILE" || true
    set_env_var "GDRIVE_BIND_OPENBOT" "$GDRIVE_BIND_OPENBOT" "$ENV_FILE" || true
  fi

  _gdrive_bind_and_restart_openbot "$mount_path" "$remote" "$folder" || return 1

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "gdrive" || true
    prune_old_archives "openbot" || true
  fi
  return 0
}

run_block_gdrive_mount() {
  log_section "Phase 6 Block 2: Google Drive Mount (rclone + OpenBot /workspace/gdrive)"

  # Respect --skip-agents-cli on full/phase-6 runs unless explicitly targeted with --only gdrive
  if [[ "${SKIP_AGENTS_CLI:-0}" == "1" && -z "${ONLY_MODULES:-}" ]]; then
    log_skip "Google Drive mount skipped (--skip-agents-cli)."
    COUNT_SKIP=$((COUNT_SKIP + 1))
    return 0
  fi

  local remote="" folder="" mount_path=""
  remote="$(_gdrive_remote_name)"
  folder="$(_gdrive_remote_folder)"
  mount_path="$(_gdrive_mount_path)"

  run_check_or_prompt_env \
    "ENABLE_GDRIVE_MOUNT" \
    "Google Drive mount (${remote}:${folder} -> ${mount_path} & OpenBot /workspace/gdrive)" \
    gdrive_mount_check \
    gdrive_mount_status \
    "Install rclone, mount Google Drive folder '${folder}' at ${mount_path}, and bind it into OpenBot (/workspace/gdrive)?" \
    "Skip if you do not want to mount Google Drive on this VPS." \
    gdrive_mount_apply
}
