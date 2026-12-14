#!/usr/bin/env bash
# Phase 4 Block 2: OpenBot (/srv/openbot)
# - Runs ghcr.io/nightly-labs/openbot (pinned release tag) with custom seccomp.json + no-new-privileges:true
# - Configures shm_size (1g), stop_grace_period (60s), and binds both /data
#   (/srv/openbot/workspace/data) and /workspace (/srv/openbot/workspace) inside
#   the isolated openbot.img ext4 loop disk (owned by UID:GID 1000:1000)
# - Single container capped at 4 GB max RAM + 2 GB max swap (memswap_limit: 6144m), uncapped CPU by default
# - Connects to postgres and redis logical DB /1 over internal-net

openbot_dir() {
  printf '%s/openbot\n' "${SRV_ROOT:-/srv}"
}

_openbot_gdrive_bind_enabled() {
  [[ "${GDRIVE_BIND_OPENBOT:-true}" == "true" ]] || return 1
  local gdrive_mount="${GDRIVE_MOUNT_PATH:-${SRV_ROOT:-/srv}/gdrive}"
  local unit_dir="${SYSTEMD_UNIT_DIR:-/etc/systemd/system}"
  [[ -f "${unit_dir}/rclone-gdrive.service" ]] && return 0
  mountpoint -q "$gdrive_mount" 2>/dev/null && return 0
  return 1
}

_OPENBOT_IMPORTED_DATA=0
_OPENBOT_STAGED_TRANSFER_ZIP=""

_openbot_ensure_download_deps() {
  local need_ca=0
  if [[ "${1:-}" == *https://* && ! -f /etc/ssl/certs/ca-certificates.crt ]]; then
    need_ca=1
  fi
  if (! cmd_exists curl || ! cmd_exists python3 || [[ "$need_ca" -eq 1 ]]) && [[ "$(id -u)" -eq 0 ]]; then
    log_info "Installing curl, python3, and ca-certificates for OpenBot server import..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl python3 ca-certificates || return 1
  fi
  if ! cmd_exists curl || ! cmd_exists python3; then
    log_err "curl and python3 are required to download an OpenBot server export."
    return 1
  fi
  return 0
}

_openbot_download_from_curl_or_url() {
  local raw_source="$1"
  local dest_file="$2"

  python3 - "$raw_source" "$dest_file" <<'PY'
import os
import re
import shlex
import subprocess
import sys
from urllib.parse import urlparse

raw = sys.argv[1].strip()
dest = sys.argv[2]

if not raw:
    print("Empty OpenBot import URL/curl input.", file=sys.stderr)
    sys.exit(1)

def infer_name(url: str) -> str:
    parsed = urlparse(url)
    base = os.path.basename(parsed.path.rstrip("/"))
    base = re.sub(r"[^A-Za-z0-9._-]+", "_", base).strip("._")
    return base or "openbot-import"

if raw.startswith(("http://", "https://", "file://")):
    if any(ch.isspace() for ch in raw):
        print("URL must not contain whitespace.", file=sys.stderr)
        sys.exit(1)
    cmd = ["curl", "-fsSL", "--max-time", "300", "-o", dest, "--", raw]
    res = subprocess.run(cmd)
    if res.returncode != 0:
        sys.exit(res.returncode)
    print(infer_name(raw))
    sys.exit(0)

# Pasted curl command: reject any unquoted shell control operators or command substitution
if "$(" in raw or "`" in raw:
    print("Rejected unsafe shell substitution in pasted curl command.", file=sys.stderr)
    sys.exit(1)

lexer = shlex.shlex(raw, posix=True, punctuation_chars=True)
lexer.whitespace_split = False
try:
    raw_tokens = list(lexer)
except ValueError as exc:
    print(f"Invalid quoting in pasted curl command: {exc}", file=sys.stderr)
    sys.exit(1)

shell_ops = {";", "&&", "||", "|", "&", ">", ">>", "<", "<<", "(", ")"}
for tok in raw_tokens:
    if tok in shell_ops:
        print(f"Rejected unsafe shell operator '{tok}' in pasted curl command.", file=sys.stderr)
        sys.exit(1)

try:
    tokens = shlex.split(raw)
except ValueError as exc:
    print(f"Could not parse pasted curl command: {exc}", file=sys.stderr)
    sys.exit(1)

if not tokens or tokens[0] not in ("curl", "/usr/bin/curl"):
    print("Pasted command must start with 'curl'.", file=sys.stderr)
    sys.exit(1)

value_flags = {
    "-H", "--header",
    "-u", "--user",
    "-A", "--user-agent",
    "-e", "--referer",
    "-b", "--cookie",
    "-X", "--request",
    "-d", "--data", "--data-raw", "--data-urlencode",
    "-m", "--max-time", "--connect-timeout",
    "--retry", "--retry-delay",
}
bool_flags = {
    "-L", "--location",
    "-s", "--silent",
    "-S", "--show-error",
    "-f", "--fail",
    "-k", "--insecure",
    "--compressed",
    "-4", "-6",
}
ignore_bool_flags = {"-O", "--remote-name", "-i", "--include", "-v", "--verbose", "-#", "--progress-bar"}
ignore_value_flags = {"-o", "--output"}

safe_flags = []
urls = []
i = 1
while i < len(tokens):
    tok = tokens[i]
    if tok == "--":
        urls.extend(tokens[i + 1:])
        break
    if tok in ignore_value_flags:
        i += 2
        continue
    if tok in ignore_bool_flags:
        i += 1
        continue
    if tok in value_flags:
        if i + 1 >= len(tokens):
            print(f"Flag '{tok}' requires a value.", file=sys.stderr)
            sys.exit(1)
        val = tokens[i + 1]
        if tok in ("-d", "--data", "-H", "--header") and val.startswith("@"):
            print(f"Rejected file-reading @ argument in curl {tok}.", file=sys.stderr)
            sys.exit(1)
        if tok == "--data-urlencode" and (val.startswith("@") or re.match(r"^[^=]*@", val)):
            print(f"Rejected file-reading @ argument in curl {tok}.", file=sys.stderr)
            sys.exit(1)
        if tok in ("-b", "--cookie") and "=" not in val:
            print(f"Rejected cookie-file argument in curl {tok} (inline name=value only).", file=sys.stderr)
            sys.exit(1)
        safe_flags.extend([tok, val])
        i += 2
        continue
    if tok in bool_flags:
        safe_flags.append(tok)
        i += 1
        continue
    # Handle combined short bool flags like -fsSL or -sSL
    if tok.startswith("-") and not tok.startswith("--") and len(tok) > 2:
        allowed_short = set("LsSfk46Oiv#")
        if all(ch in allowed_short for ch in tok[1:]):
            kept = "".join(ch for ch in tok[1:] if ch in "LsSfk46")
            if kept:
                safe_flags.append("-" + kept)
            i += 1
            continue
    if tok.startswith("-"):
        print(f"Unsupported or disallowed curl flag: '{tok}'.", file=sys.stderr)
        sys.exit(1)
    urls.append(tok)
    i += 1

if len(urls) != 1 or not urls[0].startswith(("http://", "https://", "file://")):
    print("Pasted curl command must contain exactly one http://, https://, or file:// URL.", file=sys.stderr)
    sys.exit(1)

url = urls[0]
cmd = ["curl", "-fsSL", "--max-time", "300", *safe_flags, "-o", dest, "--", url]
res = subprocess.run(cmd)
if res.returncode != 0:
    sys.exit(res.returncode)
print(infer_name(url))
PY
}

_openbot_stage_or_extract_import() {
  local source_input="$1"
  local dir="$2"

  source_input="${source_input#"${source_input%%[![:space:]]*}"}"
  source_input="${source_input%"${source_input##*[![:space:]]}"}"
  if [[ -z "$source_input" ]]; then
    log_err "OpenBot import source is empty."
    return 1
  fi

  local tmp_work=""
  tmp_work="$(mktemp -d "${dir}/.import-tmp.XXXXXX")" || return 1

  local resolved_path=""
  local hint_name="openbot-import"

  if [[ "$source_input" == http://* || "$source_input" == https://* || "$source_input" == file://* || "$source_input" =~ ^(curl|/usr/bin/curl)[[:space:]]+ ]]; then
    if ! _openbot_ensure_download_deps "$source_input"; then
      rm -rf "$tmp_work"
      return 1
    fi
    log_info "Downloading OpenBot server export via curl..."
    if ! hint_name="$(_openbot_download_from_curl_or_url "$source_input" "${tmp_work}/downloaded_payload")"; then
      rm -rf "$tmp_work"
      log_err "Failed to download OpenBot server export."
      return 1
    fi
    resolved_path="${tmp_work}/downloaded_payload"
  else
    resolved_path="$source_input"
    # shellcheck disable=SC2088
    if [[ "$resolved_path" == "~/"* ]]; then
      resolved_path="${HOME:-/root}/${resolved_path#\~/}"
    elif [[ "$resolved_path" == "~" ]]; then
      resolved_path="${HOME:-/root}"
    fi
    if [[ ! -f "$resolved_path" && ! -d "$resolved_path" ]]; then
      rm -rf "$tmp_work"
      log_err "OpenBot import path not found: ${resolved_path}"
      return 1
    fi
    hint_name="$(basename "${resolved_path%/}")"
  fi

  if ! cmd_exists python3; then
    rm -rf "$tmp_work"
    log_err "python3 is required to safely validate and unpack OpenBot server exports."
    return 1
  fi

  local archive_root="${VPS_ARCHIVE_DIR:-${SRV_ROOT:-/srv}/infra/.reconfig-archives}"
  local result=""
  if ! result="$(python3 - "$resolved_path" "$dir" "$tmp_work" "$hint_name" "$archive_root" <<'PY'
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import time
import zipfile

src_path, ob_dir, tmp_work, hint_name, archive_root = sys.argv[1:6]

def clean_stem(name: str) -> str:
    stem = name
    for ext in (".tar.gz", ".tar.zst", ".tgz", ".tar", ".zip"):
        if stem.lower().endswith(ext):
            stem = stem[:-len(ext)]
            break
    stem = re.sub(r"[^A-Za-z0-9._-]+", "_", stem).strip("._")
    return stem or "openbot-import"

def is_safe_relpath(p: str) -> bool:
    if not p or p.startswith(("/", "\\")):
        return False
    if re.match(r"^[A-Za-z]:", p):
        return False
    norm = os.path.normpath(p.replace("\\", "/"))
    if norm in ("..", ".") or norm.startswith("../") or norm.startswith("..\\"):
        return False
    parts = norm.split("/")
    return ".." not in parts

def detect_kind(path: str) -> str:
    if os.path.isdir(path):
        return "dir"
    with open(path, "rb") as f:
        magic = f.read(8)
    if magic.startswith((b"PK\x03\x04", b"PK\x05\x06", b"PK\x07\x08")):
        return "zip"
    if magic.startswith(b"\x1f\x8b"):
        return "tar.gz"
    if magic.startswith(b"\x28\xb5\x2f\xfd"):
        return "tar.zst"
    if tarfile.is_tarfile(path):
        return "tar"
    return "unknown"

kind = detect_kind(src_path)
if kind == "unknown":
    print("Unsupported OpenBot import format; expected a .zip, .tar.gz/.tar archive, or directory.", file=sys.stderr)
    sys.exit(1)

unpacked = os.path.join(tmp_work, "unpacked")
os.makedirs(unpacked, exist_ok=True)
unpacked_real = os.path.realpath(unpacked)

def is_within_unpacked(rel_path: str) -> bool:
    target = os.path.realpath(os.path.join(unpacked_real, rel_path))
    return target == unpacked_real or target.startswith(unpacked_real + os.sep)

if kind == "zip":
    try:
        with zipfile.ZipFile(src_path, "r") as zf:
            infos = zf.infolist()
            if not infos:
                print("ZIP archive is empty.", file=sys.stderr)
                sys.exit(1)
            for info in infos:
                name = info.filename
                if name.endswith("/"):
                    stripped = name.rstrip("/")
                    if stripped and (not is_safe_relpath(stripped) or not is_within_unpacked(stripped)):
                        print(f"Unsafe path in ZIP archive: {name}", file=sys.stderr)
                        sys.exit(1)
                    continue
                if not is_safe_relpath(name) or not is_within_unpacked(name):
                    print(f"Unsafe path in ZIP archive: {name}", file=sys.stderr)
                    sys.exit(1)
                mode = info.external_attr >> 16
                if stat.S_ISLNK(mode):
                    print(f"Rejected symlink inside ZIP archive: {name}", file=sys.stderr)
                    sys.exit(1)
            zf.extractall(unpacked)
    except zipfile.BadZipFile as exc:
        print(f"Invalid ZIP archive: {exc}", file=sys.stderr)
        sys.exit(1)
elif kind in ("tar.gz", "tar", "tar.zst"):
    tar_src = src_path
    if kind == "tar.zst":
        if not shutil.which("zstd"):
            print("zstd is required to unpack .tar.zst archives.", file=sys.stderr)
            sys.exit(1)
        tar_src = os.path.join(tmp_work, "decompressed.tar")
        res = subprocess.run(["zstd", "-dc", src_path, "-o", tar_src])
        if res.returncode != 0:
            print("Failed to decompress .tar.zst archive.", file=sys.stderr)
            sys.exit(1)
    try:
        with tarfile.open(tar_src, "r:*") as tf:
            members = tf.getmembers()
            if not members:
                print("Tar archive is empty.", file=sys.stderr)
                sys.exit(1)
            for m in members:
                raw_name = m.name
                if "\x00" in raw_name or raw_name.startswith(("/", "\\")) or re.match(r"^[A-Za-z]:", raw_name):
                    print(f"Unsafe path in tar archive: {raw_name}", file=sys.stderr)
                    sys.exit(1)
                clean_m = raw_name
                while clean_m.startswith("./"):
                    clean_m = clean_m[2:]
                clean_m = clean_m.rstrip("/")
                if clean_m in ("", "."):
                    if not m.isdir():
                        print(f"Unsafe non-directory root entry in tar archive: {raw_name}", file=sys.stderr)
                        sys.exit(1)
                    continue
                if not is_safe_relpath(clean_m) or not is_within_unpacked(clean_m):
                    print(f"Unsafe path in tar archive: {raw_name}", file=sys.stderr)
                    sys.exit(1)
                if not (m.isfile() or m.isdir()):
                    print(f"Rejected non-regular/symlink entry inside tar archive: {raw_name}", file=sys.stderr)
                    sys.exit(1)
            if hasattr(tarfile, "data_filter"):
                tf.extractall(unpacked, filter="data")
            else:
                tf.extractall(unpacked)
    except tarfile.TarError as exc:
        print(f"Invalid tar archive: {exc}", file=sys.stderr)
        sys.exit(1)
else:
    # Directory input: reject symlinks and copy safely into unpacked
    entries = os.listdir(src_path)
    if not entries:
        print("Import directory is empty.", file=sys.stderr)
        sys.exit(1)
    for root_d, dirs, files in os.walk(src_path, followlinks=False):
        for entry_name in dirs + files:
            full_entry = os.path.join(root_d, entry_name)
            if os.path.islink(full_entry):
                print(f"Rejected symlink inside import directory: {full_entry}", file=sys.stderr)
                sys.exit(1)
    shutil.copytree(src_path, unpacked, dirs_exist_ok=True, symlinks=False)

# Locate transfer manifest (root or 1 level deep)
def find_transfer_root(base_dir: str):
    for mf in ("openbot-transfer.json", "openbot-import.json"):
        if os.path.isfile(os.path.join(base_dir, mf)):
            return base_dir, os.path.join(base_dir, mf)
    top = [e for e in os.listdir(base_dir) if e != "__MACOSX"]
    if len(top) == 1:
        sub = os.path.join(base_dir, top[0])
        if os.path.isdir(sub):
            for mf in ("openbot-transfer.json", "openbot-import.json"):
                if os.path.isfile(os.path.join(sub, mf)):
                    return sub, os.path.join(sub, mf)
    return None, None

transfer_root, manifest_path = find_transfer_root(unpacked)

if transfer_root and manifest_path:
    try:
        with open(manifest_path, "r", encoding="utf-8") as f:
            json.load(f)
    except Exception as exc:
        print(f"Invalid JSON in {os.path.basename(manifest_path)}: {exc}", file=sys.stderr)
        sys.exit(1)

    imports_dir = os.path.join(ob_dir, "workspace", "imports")
    os.makedirs(imports_dir, exist_ok=True)
    zip_name = clean_stem(hint_name) + ".zip"
    dest_zip = os.path.join(imports_dir, zip_name)

    if kind == "zip" and transfer_root == unpacked:
        shutil.copy2(src_path, dest_zip)
    else:
        with zipfile.ZipFile(dest_zip, "w", compression=zipfile.ZIP_DEFLATED) as zout:
            for root_d, _dirs, files in os.walk(transfer_root):
                for fn in files:
                    full = os.path.join(root_d, fn)
                    rel = os.path.relpath(full, transfer_root)
                    zout.write(full, rel)
    os.chmod(dest_zip, 0o644)
    print(f"TRANSFER_ZIP:{zip_name}")
    sys.exit(0)

# Otherwise treat as OpenBot /data server directory / backup
data_src = unpacked
top = [e for e in os.listdir(unpacked) if e != "__MACOSX"]
if len(top) == 1:
    sub = os.path.join(unpacked, top[0])
    if os.path.isdir(sub) and (top[0] == "data" or os.path.isfile(os.path.join(sub, "openbot.db"))):
        data_src = sub

data_dest = os.path.join(ob_dir, "workspace", "data")
os.makedirs(data_dest, exist_ok=True)

existing_items = [e for e in os.listdir(data_dest) if e not in (".", "..")]
if existing_items:
    os.makedirs(archive_root, mode=0o700, exist_ok=True)
    os.chmod(archive_root, 0o700)
    ob_arch_dir = os.path.join(archive_root, "openbot")
    os.makedirs(ob_arch_dir, mode=0o700, exist_ok=True)
    os.chmod(ob_arch_dir, 0o700)
    ts = time.strftime("%Y%m%d%H%M%S")
    bak_tar = os.path.join(ob_arch_dir, f"data-pre-import-{ts}.tar.gz")
    fd = os.open(bak_tar, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as fobj:
        with tarfile.open(fileobj=fobj, mode="w:gz") as tf:
            tf.add(data_dest, arcname="data")

shutil.copytree(data_src, data_dest, dirs_exist_ok=True)
print("DATA_RESTORED")
PY
)"; then
    rm -rf "$tmp_work"
    return 1
  fi

  rm -rf "$tmp_work"

  if [[ "$result" == TRANSFER_ZIP:* ]]; then
    local zip_name="${result#TRANSFER_ZIP:}"
    if [[ "$(id -u)" -eq 0 ]]; then
      chown -R "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/imports" || return 1
    fi
    _OPENBOT_STAGED_TRANSFER_ZIP="/workspace/imports/${zip_name}"
    log_ok "Staged OpenBot transfer package at ${dir}/workspace/imports/${zip_name} (container path: ${_OPENBOT_STAGED_TRANSFER_ZIP})."
    return 0
  elif [[ "$result" == "DATA_RESTORED" ]]; then
    if [[ "$(id -u)" -eq 0 ]]; then
      chown -R "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/data" || return 1
    fi
    _OPENBOT_IMPORTED_DATA=1
    log_ok "Imported OpenBot server /data into ${dir}/workspace/data (owned by ${OPENBOT_UID}:${OPENBOT_GID})."
    return 0
  fi

  log_err "Unexpected OpenBot import result: ${result}"
  return 1
}

_openbot_prompt_and_stage_import() {
  local dir="$1"
  _OPENBOT_IMPORTED_DATA=0
  _OPENBOT_STAGED_TRANSFER_ZIP=""

  local import_toggle="${ENABLE_OPENBOT_IMPORT:-ask}"
  if [[ -n "${OPENBOT_IMPORT_SOURCE:-}" && ( -z "$import_toggle" || "${import_toggle,,}" == "ask" ) ]]; then
    import_toggle="yes"
  fi

  local prev_toggle="${ENABLE_OPENBOT_IMPORT:-}"
  export ENABLE_OPENBOT_IMPORT="$import_toggle"
  if ! prompt_yn_or_env \
    "ENABLE_OPENBOT_IMPORT" \
    "Do you want to import an existing OpenBot server (zipped/unzipped export, host path, URL, or curl command)?" \
    "Skip to start a fresh OpenBot server."; then
    export ENABLE_OPENBOT_IMPORT="$prev_toggle"
    return 0
  fi
  export ENABLE_OPENBOT_IMPORT="$prev_toggle"

  _openbot_import_attempt() {
    local src="${OPENBOT_IMPORT_SOURCE:-}"
    if [[ -z "$src" ]]; then
      if ! is_interactive || [[ "$DRY_RUN" == "1" ]]; then
        log_err "OPENBOT_IMPORT_SOURCE is empty in non-interactive mode."
        return 1
      fi
      printf 'OpenBot server export path (local .zip/folder), URL, or curl command: '
      if ! IFS= read -r src; then
        printf '\n'
        return 1
      fi
    fi

    if _openbot_stage_or_extract_import "$src" "$dir"; then
      return 0
    fi

    if is_interactive && [[ "$DRY_RUN" != "1" ]]; then
      OPENBOT_IMPORT_SOURCE=""
    fi
    return 1
  }

  if ! run_with_retry "OpenBot server import" _openbot_import_attempt; then
    log_warn "OpenBot server import was not completed (continuing with OpenBot setup)."
  fi
  return 0
}

_openbot_apply_staged_transfer_in_container() {
  local dir="$1"
  [[ -n "${_OPENBOT_STAGED_TRANSFER_ZIP:-}" ]] || return 0

  local host_zip=""
  host_zip="${dir}/workspace/imports/$(basename "$_OPENBOT_STAGED_TRANSFER_ZIP")"
  if cmd_exists docker && docker info >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot'; then
    local help_out=""
    help_out="$(docker exec openbot openbot --help 2>&1 || true)"
    if printf '%s\n' "$help_out" | grep -Eq '^[[:space:]]+import([[:space:]]|$)'; then
      log_run "Importing OpenBot transfer package inside container (${_OPENBOT_STAGED_TRANSFER_ZIP})"
      if run_with_retry "OpenBot CLI import" docker exec openbot openbot import "$_OPENBOT_STAGED_TRANSFER_ZIP"; then
        log_ok "Imported OpenBot server via container CLI (${_OPENBOT_STAGED_TRANSFER_ZIP})."
        return 0
      fi
      log_warn "OpenBot CLI import did not complete — package remains staged at ${host_zip}."
      return 0
    elif printf '%s\n' "$help_out" | grep -Eq '^[[:space:]]+transfer([[:space:]]|$)'; then
      log_run "Importing OpenBot transfer package via 'openbot transfer import' (${_OPENBOT_STAGED_TRANSFER_ZIP})"
      if run_with_retry "OpenBot CLI transfer import" docker exec openbot openbot transfer import "$_OPENBOT_STAGED_TRANSFER_ZIP"; then
        log_ok "Imported OpenBot server via 'openbot transfer import'."
        return 0
      fi
      log_warn "OpenBot CLI transfer import did not complete — package remains staged at ${host_zip}."
      return 0
    fi
  fi

  log_ok "OpenBot transfer package ready at ${host_zip} (container path: ${_OPENBOT_STAGED_TRANSFER_ZIP})."
  log_info "Finish importing via OpenBot UI: Server settings -> Transfer / Import."
  return 0
}

_openbot_dind_enabled() {
  local val="${OPENBOT_ENABLE_DIND:-}"
  if [[ -z "$val" || "${val,,}" == "ask" ]]; then
    local dir=""
    dir="$(openbot_dir)"
    if [[ -f "${dir}/.env" ]]; then
      val="$(load_env_var "OPENBOT_ENABLE_DIND" "${dir}/.env" 2>/dev/null || true)"
    fi
  fi
  case "${val:-false}" in
    true|TRUE|yes|YES|1) return 0 ;;
    *) return 1 ;;
  esac
}

_openbot_expected_domain() {
  resolve_service_domain "${OPENBOT_DOMAIN:-}" "openbot"
}

_openbot_expected_cert_resolver() {
  local dom="$1"
  resolve_traefik_cert_resolver "$dom"
}

_openbot_expected_entrypoint() {
  printf 'websecure\n'
}

openbot_check() {
  local dir
  dir="$(openbot_dir)"
  [[ -f "${dir}/docker-compose.yml" ]] || return 1
  [[ -f "${dir}/.env" ]] || return 1
  [[ -s "${dir}/seccomp.json" ]] || return 1
  if [[ "${OPENBOT_EXPOSE_TRAEFIK:-false}" == "true" ]]; then
    grep -Fq 'traefik.enable=true' "${dir}/docker-compose.yml" || return 1
    local exp_dom="" exp_res="" exp_ep="" cur_dom="" cur_res="" cur_ep=""
    exp_dom="$(_openbot_expected_domain)"
    exp_res="$(_openbot_expected_cert_resolver "$exp_dom")"
    exp_ep="$(_openbot_expected_entrypoint "$exp_dom")"
    cur_dom="$(load_env_var "OPENBOT_DOMAIN" "${dir}/.env" 2>/dev/null || true)"
    cur_res="$(load_env_var "TRAEFIK_CERT_RESOLVER" "${dir}/.env" 2>/dev/null || printf 'letsencrypt')"
    cur_ep="$(load_env_var "OPENBOT_TRAEFIK_ENTRYPOINT" "${dir}/.env" 2>/dev/null || printf 'websecure')"
    [[ "$cur_dom" == "$exp_dom" && "$cur_res" == "$exp_res" && "$cur_ep" == "$exp_ep" ]] || return 1
  else
    ! grep -Fq 'traefik.enable=true' "${dir}/docker-compose.yml" || return 1
  fi
  if _openbot_dind_enabled; then
    grep -Eq '^[[:space:]]*openbot_dind:' "${dir}/docker-compose.yml" || return 1
    grep -Fq "${dir}/dind/certs/client:/certs/client:ro" "${dir}/docker-compose.yml" || return 1
    grep -Fq '/workspace/.dind:ro,size=1m,mode=0000' "${dir}/docker-compose.yml" || return 1
  else
    ! grep -Eq '^[[:space:]]*openbot_dind:' "${dir}/docker-compose.yml" || return 1
  fi
  if cmd_exists docker && docker info >/dev/null 2>&1; then
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot' || return 1
    if _openbot_dind_enabled; then
      docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot-dind' || return 1
    fi
  fi
  return 0
}

openbot_status() {
  local dir
  dir="$(openbot_dir)"
  if [[ ! -s "${dir}/seccomp.json" ]]; then
    log_info "OpenBot seccomp profile (${dir}/seccomp.json) is not yet downloaded."
  fi
  log_info "OpenBot stack is not yet deployed in ${dir}."
}

openbot_fetch_seccomp() {
  local dir="$1"
  local seccomp_file="${dir}/seccomp.json"

  if [[ -s "$seccomp_file" && "${VPS_RECONFIGURING:-0}" != "1" ]]; then
    log_ok "OpenBot seccomp profile already present at ${seccomp_file}."
    return 0
  fi

  if (! cmd_exists curl && ! cmd_exists wget) || ([[ "$OPENBOT_SECCOMP_URL" == https://* ]] && [[ ! -f /etc/ssl/certs/ca-certificates.crt ]]); then
    log_info "Installing curl and ca-certificates to fetch OpenBot seccomp profile..."
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || return 1
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates || return 1
  fi

  local tmp_file=""
  tmp_file="$(mktemp "${dir}/.seccomp.json.XXXXXX")" || return 1

  log_info "Downloading OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL}..."
  local dl_ok=0
  if cmd_exists curl; then
    curl -fsSL --max-time 30 "$OPENBOT_SECCOMP_URL" -o "$tmp_file" && dl_ok=1
  else
    wget -qO "$tmp_file" --timeout=30 "$OPENBOT_SECCOMP_URL" && dl_ok=1
  fi
  if [[ "$dl_ok" -ne 1 ]]; then
    rm -f "$tmp_file"
    if [[ "${VPS_RECONFIGURING:-0}" == "1" && -s "$seccomp_file" ]]; then
      log_warn "Could not refresh seccomp profile from ${OPENBOT_SECCOMP_URL}; keeping existing valid ${seccomp_file}."
      return 0
    fi
    log_err "Failed to download OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL}."
    return 1
  fi

  local valid_json=0
  if [[ -s "$tmp_file" ]]; then
    if cmd_exists python3; then
      python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$tmp_file" >/dev/null 2>&1 && valid_json=1
    elif cmd_exists jq; then
      jq empty "$tmp_file" >/dev/null 2>&1 && valid_json=1
    else
      local first_char=""
      first_char="$(sed -n '/[^[:space:]]/{s/^[[:space:]]*//;p;q;}' "$tmp_file" | cut -c1)"
      [[ "$first_char" == "{" ]] && valid_json=1
    fi
  fi

  if [[ "$valid_json" -ne 1 ]]; then
    rm -f "$tmp_file"
    log_err "Downloaded OpenBot seccomp profile from ${OPENBOT_SECCOMP_URL} is empty or invalid JSON."
    return 1
  fi

  if [[ -s "$seccomp_file" && "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "$seccomp_file" "openbot" || true
  fi
  chmod 644 "$tmp_file" || { rm -f "$tmp_file"; return 1; }
  mv "$tmp_file" "$seccomp_file" || { rm -f "$tmp_file"; return 1; }
  log_ok "Downloaded OpenBot seccomp profile to ${seccomp_file}."
  return 0
}

_openbot_reconcile_postgres_db() {
  if ! (cmd_exists docker && docker info >/dev/null 2>&1); then
    return 0
  fi
  local pg_state=""
  pg_state="$(docker inspect --format '{{.State.Status}}' postgres 2>/dev/null || true)"
  if [[ "$pg_state" != "running" ]]; then
    return 0
  fi

  local pg_super="${POSTGRES_SUPERUSER:-}"
  if [[ -z "$pg_super" && -f "${SRV_ROOT:-/srv}/data/postgres/.env" ]]; then
    pg_super="$(load_env_var "POSTGRES_SUPERUSER" "${SRV_ROOT:-/srv}/data/postgres/.env" 2>/dev/null || true)"
  fi
  pg_super="${pg_super:-postgres}"

  local app_pw_sql="${APP_DB_PASSWORD//\'/\'\'}"
  log_info "Reconciling OpenBot PostgreSQL role (${APP_DB_USER}), password & database (${APP_DB_NAME})..."
  if ! docker exec -i postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres >/dev/null 2>&1 <<EOSQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = '${APP_DB_USER}') THEN
    CREATE ROLE ${APP_DB_USER} LOGIN PASSWORD '${app_pw_sql}';
  ELSE
    ALTER ROLE ${APP_DB_USER} LOGIN PASSWORD '${app_pw_sql}';
  END IF;
END
\$\$;
EOSQL
  then
    log_warn "Could not reconcile OpenBot role '${APP_DB_USER}' on running postgres container."
    return 1
  fi

  if ! docker exec postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${APP_DB_NAME}'" --username "$pg_super" --dbname postgres 2>/dev/null | grep -q 1; then
    docker exec postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres -c "CREATE DATABASE ${APP_DB_NAME} OWNER ${APP_DB_USER};" >/dev/null 2>&1 || return 1
  else
    docker exec postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname postgres -c "ALTER DATABASE ${APP_DB_NAME} OWNER TO ${APP_DB_USER};" >/dev/null 2>&1 || true
  fi

  docker exec -i postgres psql -v ON_ERROR_STOP=1 --username "$pg_super" --dbname "${APP_DB_NAME}" >/dev/null 2>&1 <<EOSQL || true
CREATE EXTENSION IF NOT EXISTS vector;
GRANT ALL PRIVILEGES ON DATABASE ${APP_DB_NAME} TO ${APP_DB_USER};
EOSQL

  log_ok "OpenBot PostgreSQL role and database reconciled."
  return 0
}

openbot_apply() {
  local dir srv_root default_image
  dir="$(openbot_dir)"
  srv_root="${SRV_ROOT:-/srv}"
  default_image="ghcr.io/nightly-labs/openbot:0.88.0"
  export OPENBOT_UID="${OPENBOT_UID:-1000}"
  export OPENBOT_GID="${OPENBOT_GID:-1000}"
  mkdir -p "${dir}/workspace" "${dir}/workspace/data" || return 1
  if [[ "$(id -u)" -eq 0 ]]; then
    if [[ "$(stat -c '%u:%g' "${dir}/workspace/data" 2>/dev/null || true)" == "0:0" ]]; then
      chown -R "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/data" || return 1
    fi
    chown "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace" "${dir}/workspace/data" || return 1
  fi

  _openbot_prompt_and_stage_import "$dir"

  export VPS_TIMEZONE="${VPS_TIMEZONE:-UTC}"
  export INTERNAL_NET_NAME="${INTERNAL_NET_NAME:-internal-net}"
  export TRAEFIK_NET_NAME="${TRAEFIK_NET_NAME:-traefik-net}"

  export OPENBOT_IMAGE="${OPENBOT_IMAGE:-${default_image}}"
  if [[ "$OPENBOT_IMAGE" == "openbot:latest" ]] && ! (cmd_exists docker && docker image inspect openbot:latest >/dev/null 2>&1); then
    log_warn "OPENBOT_IMAGE is set to legacy placeholder 'openbot:latest' (not found locally); updating to ${default_image}."
    export OPENBOT_IMAGE="$default_image"
    if [[ -f "${ENV_FILE:-}" ]] && grep -Eq '^[[:space:]]*OPENBOT_IMAGE=openbot:latest([[:space:]]|$)' "$ENV_FILE"; then
      set_env_var "OPENBOT_IMAGE" "$default_image" "$ENV_FILE" || true
    fi
  fi

  export OPENBOT_SECCOMP_URL="${OPENBOT_SECCOMP_URL:-https://raw.githubusercontent.com/nightly-labs/openbot/v0.88.0/docker/seccomp.json}"
  export OPENBOT_SHM_SIZE="${OPENBOT_SHM_SIZE:-1g}"
  export OPENBOT_STOP_GRACE_PERIOD="${OPENBOT_STOP_GRACE_PERIOD:-60s}"
  export OPENBOT_GIT_NAME="${OPENBOT_GIT_NAME:-openbot}"
  export OPENBOT_GIT_EMAIL="${OPENBOT_GIT_EMAIL:-openbot@users.noreply.github.com}"

  export APP_DB_NAME="${APP_DB_NAME:-openbot_memory}"
  export APP_DB_USER="${APP_DB_USER:-openbot_app}"
  resolve_existing_or_generate_secret "APP_DB_PASSWORD" "${srv_root}/data/postgres/.env" "${dir}/.env"
  resolve_existing_or_generate_secret "REDIS_PASSWORD" "${srv_root}/data/redis/.env" "${dir}/.env"

  export OPENBOT_MEM_LIMIT="${OPENBOT_MEM_LIMIT:-4g}"
  export OPENBOT_SWAP_ADD="${OPENBOT_SWAP_ADD:-2g}"
  export OPENBOT_MEMSWAP_LIMIT
  OPENBOT_MEMSWAP_LIMIT="$(calc_memswap_limit "$OPENBOT_MEM_LIMIT" "$OPENBOT_SWAP_ADD")" || return 1
  export OPENBOT_CPUS="${OPENBOT_CPUS:-}"
  export OPENBOT_EXPOSE_TRAEFIK="${OPENBOT_EXPOSE_TRAEFIK:-false}"
  export OPENBOT_ENABLE_DIND="${OPENBOT_ENABLE_DIND:-ask}"
  export OPENBOT_DIND_IMAGE="${OPENBOT_DIND_IMAGE:-docker:29.10.2-dind}"
  export OPENBOT_DIND_MEM_LIMIT="${OPENBOT_DIND_MEM_LIMIT:-2g}"
  export OPENBOT_DIND_SWAP_ADD="${OPENBOT_DIND_SWAP_ADD:-1g}"
  export OPENBOT_DIND_MEMSWAP_LIMIT
  OPENBOT_DIND_MEMSWAP_LIMIT="$(calc_memswap_limit "$OPENBOT_DIND_MEM_LIMIT" "$OPENBOT_DIND_SWAP_ADD")" || return 1
  export OPENBOT_DIND_CPUS="${OPENBOT_DIND_CPUS:-}"

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    if prompt_yes_no "Expose OpenBot via Traefik (Tailscale-only) (currently: ${OPENBOT_EXPOSE_TRAEFIK})?" "Skip (default) to keep OpenBot on internal-net only."; then
      export OPENBOT_EXPOSE_TRAEFIK="true"
    else
      export OPENBOT_EXPOSE_TRAEFIK="false"
    fi
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "OPENBOT_EXPOSE_TRAEFIK" "$OPENBOT_EXPOSE_TRAEFIK" "$ENV_FILE" || true

    if prompt_yes_no "Enable isolated Docker-in-Docker sidecar (openbot-dind) so OpenBot can run its own containers without seeing host containers (currently: ${OPENBOT_ENABLE_DIND})?" "Skip to run OpenBot without container creation."; then
      export OPENBOT_ENABLE_DIND="true"
    else
      export OPENBOT_ENABLE_DIND="false"
    fi
    [[ -f "${ENV_FILE:-}" ]] && set_env_var "OPENBOT_ENABLE_DIND" "$OPENBOT_ENABLE_DIND" "$ENV_FILE" || true
  else
    case "${OPENBOT_ENABLE_DIND,,}" in
      true|yes|y|1)
        export OPENBOT_ENABLE_DIND="true"
        ;;
      false|no|n|0)
        export OPENBOT_ENABLE_DIND="false"
        ;;
      *)
        if prompt_yn_or_env \
          "OPENBOT_ENABLE_DIND" \
          "Enable optional Docker-in-Docker sidecar (openbot-dind, privileged: true) so OpenBot can run nested containers?" \
          "Skip (default) to run OpenBot without DinD container creation."; then
          export OPENBOT_ENABLE_DIND="true"
        else
          export OPENBOT_ENABLE_DIND="false"
        fi
        if [[ "$DRY_RUN" != "1" && -f "${ENV_FILE:-}" ]]; then
          set_env_var "OPENBOT_ENABLE_DIND" "$OPENBOT_ENABLE_DIND" "$ENV_FILE" || true
        fi
        ;;
    esac
  fi

  if _openbot_dind_enabled; then
    mkdir -p \
      "${dir}/workspace/.dind/docker" \
      "${dir}/dind/certs/client" \
      "${dir}/dind/cli/bin" \
      "${dir}/dind/cli/cli-plugins" \
      "${dir}/workspace/data/.local/bin" || return 1
    chmod 755 \
      "${dir}/dind" \
      "${dir}/dind/certs" \
      "${dir}/dind/certs/client" \
      "${dir}/dind/cli" \
      "${dir}/dind/cli/bin" \
      "${dir}/dind/cli/cli-plugins" || return 1
    chmod 700 "${dir}/workspace/.dind" "${dir}/workspace/.dind/docker" || return 1
    ln -sfn /opt/docker-cli/docker "${dir}/workspace/data/.local/bin/docker" || return 1
    if [[ "$(id -u)" -eq 0 ]]; then
      chown "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/data/.local" "${dir}/workspace/data/.local/bin" || return 1
      chown -h "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/data/.local/bin/docker" 2>/dev/null || true
    fi
  else
    if [[ -L "${dir}/workspace/data/.local/bin/docker" && "$(readlink "${dir}/workspace/data/.local/bin/docker" 2>/dev/null || true)" == "/opt/docker-cli/docker" ]]; then
      rm -f "${dir}/workspace/data/.local/bin/docker" || true
    fi
  fi

  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    archive_config_file "${dir}/docker-compose.yml" "openbot" || true
    archive_config_file "${dir}/.env" "openbot" || true
  fi
  export OPENBOT_DOMAIN
  OPENBOT_DOMAIN="$(_openbot_expected_domain)"
  export TRAEFIK_CERT_RESOLVER
  TRAEFIK_CERT_RESOLVER="$(_openbot_expected_cert_resolver "$OPENBOT_DOMAIN")"
  export OPENBOT_TRAEFIK_ENTRYPOINT
  OPENBOT_TRAEFIK_ENTRYPOINT="$(_openbot_expected_entrypoint "$OPENBOT_DOMAIN")"

  openbot_fetch_seccomp "$dir" || return 1

  render_env_file "${dir}/.env" \
    VPS_TIMEZONE INTERNAL_NET_NAME TRAEFIK_NET_NAME \
    OPENBOT_IMAGE OPENBOT_SECCOMP_URL OPENBOT_SHM_SIZE OPENBOT_STOP_GRACE_PERIOD \
    OPENBOT_GIT_NAME OPENBOT_GIT_EMAIL \
    APP_DB_NAME APP_DB_USER APP_DB_PASSWORD REDIS_PASSWORD \
    OPENBOT_MEM_LIMIT OPENBOT_MEMSWAP_LIMIT OPENBOT_CPUS \
    OPENBOT_ENABLE_DIND OPENBOT_DIND_IMAGE OPENBOT_DIND_MEM_LIMIT OPENBOT_DIND_MEMSWAP_LIMIT OPENBOT_DIND_CPUS \
    OPENBOT_DOMAIN TRAEFIK_CERT_RESOLVER OPENBOT_TRAEFIK_ENTRYPOINT || return 1

  set_compose_env_var "APP_DB_PASSWORD" "$APP_DB_PASSWORD" "${dir}/.env" || return 1
  set_compose_env_var "REDIS_PASSWORD" "$REDIS_PASSWORD" "${dir}/.env" || return 1
  set_compose_env_var "OPENBOT_ENABLE_DIND" "$OPENBOT_ENABLE_DIND" "${dir}/.env" || return 1

  _openbot_reconcile_postgres_db || true

  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    set_compose_env_var "OPENBOT_DOMAIN" "$OPENBOT_DOMAIN" "${dir}/.env" || return 1
    set_compose_env_var "TRAEFIK_CERT_RESOLVER" "$TRAEFIK_CERT_RESOLVER" "${dir}/.env" || return 1
    set_compose_env_var "OPENBOT_TRAEFIK_ENTRYPOINT" "$OPENBOT_TRAEFIK_ENTRYPOINT" "${dir}/.env" || return 1
  fi

  if [[ -f "${dir}/.env" && "$OPENBOT_IMAGE" != "openbot:latest" ]] && grep -Eq '^[[:space:]]*OPENBOT_IMAGE=openbot:latest([[:space:]]|$)' "${dir}/.env"; then
    set_compose_env_var "OPENBOT_IMAGE" "$OPENBOT_IMAGE" "${dir}/.env" || return 1
  fi

  local compose_file="${dir}/docker-compose.yml"
  cat > "$compose_file" <<EOF
services:
  openbot:
    image: \${OPENBOT_IMAGE}
    container_name: openbot
    restart: unless-stopped
    security_opt:
      - seccomp=${srv_root}/openbot/seccomp.json
      - no-new-privileges:true
    shm_size: \${OPENBOT_SHM_SIZE}
    stop_grace_period: \${OPENBOT_STOP_GRACE_PERIOD}
    environment:
      TZ: \${VPS_TIMEZONE}
      DATABASE_URL: postgres://\${APP_DB_USER}:\${APP_DB_PASSWORD}@postgres:5432/\${APP_DB_NAME}?sslmode=disable
      REDIS_URL: redis://:\${REDIS_PASSWORD}@redis:6379/1
      GIT_AUTHOR_NAME: \${OPENBOT_GIT_NAME}
      GIT_AUTHOR_EMAIL: \${OPENBOT_GIT_EMAIL}
EOF

  if _openbot_dind_enabled; then
    cat >> "$compose_file" <<'EOF'
      DOCKER_HOST: tcp://openbot-dind:2376
      DOCKER_TLS_VERIFY: "1"
      DOCKER_CERT_PATH: /certs/client
    depends_on:
      openbot_dind:
        condition: service_healthy
    extra_hosts:
      - "host.docker.internal:host-gateway"
EOF
  fi

  cat >> "$compose_file" <<EOF
    volumes:
      - ${srv_root}/openbot/workspace/data:/data
      - ${srv_root}/openbot/workspace:/workspace
EOF

  if _openbot_dind_enabled; then
    cat >> "$compose_file" <<EOF
      - ${srv_root}/openbot/dind/certs/client:/certs/client:ro
      - ${srv_root}/openbot/dind/cli/bin:/opt/docker-cli:ro
      - ${srv_root}/openbot/dind/cli/cli-plugins:/usr/local/libexec/docker/cli-plugins:ro
EOF
  fi

  if _openbot_gdrive_bind_enabled; then
    local gdrive_mount="${GDRIVE_MOUNT_PATH:-${srv_root}/gdrive}"
    mkdir -p "${dir}/workspace/gdrive" || return 1
    if [[ "$(id -u)" -eq 0 ]]; then
      chown "${OPENBOT_UID}:${OPENBOT_GID}" "${dir}/workspace/gdrive" 2>/dev/null || true
    fi
    printf '      - %s:/workspace/gdrive:rslave\n' "$gdrive_mount" >> "$compose_file"
  fi

  if _openbot_dind_enabled; then
    cat >> "$compose_file" <<'EOF'
    tmpfs:
      - /workspace/.dind:ro,size=1m,mode=0000
EOF
  fi

  cat >> "$compose_file" <<'EOF'
    networks:
      - internal-net
EOF

  if _openbot_dind_enabled; then
    printf '      - openbot-dind-net\n' >> "$compose_file"
  fi
  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    printf '      - traefik-net\n' >> "$compose_file"
  fi
  if [[ -n "$OPENBOT_CPUS" ]]; then
    printf '    cpus: %s\n' "$OPENBOT_CPUS" >> "$compose_file"
  fi

  cat >> "$compose_file" <<'EOF'
    mem_limit: ${OPENBOT_MEM_LIMIT}
    memswap_limit: ${OPENBOT_MEMSWAP_LIMIT}
EOF

  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.openbot.rule=Host(`${OPENBOT_DOMAIN}`)"
      - "traefik.http.routers.openbot.entrypoints=${OPENBOT_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.openbot.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.openbot.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.openbot.loadbalancer.server.port=8000"
EOF
  fi

  if _openbot_dind_enabled; then
    cat >> "$compose_file" <<'EOF'

  openbot_dind:
    image: ${OPENBOT_DIND_IMAGE}
    container_name: openbot-dind
    hostname: openbot-dind
    restart: unless-stopped
    privileged: true
    environment:
      TZ: ${VPS_TIMEZONE}
      DOCKER_TLS_CERTDIR: /certs
      DOCKER_TLS_SAN: DNS:openbot-dind,DNS:openbot_dind
    entrypoint:
      - /bin/sh
      - -ec
      - |
        mkdir -p /dind-cli/bin /dind-cli/cli-plugins
        cp -f /usr/local/bin/docker /dind-cli/bin/docker
        if [ -d /usr/local/libexec/docker/cli-plugins ]; then
          cp -f /usr/local/libexec/docker/cli-plugins/* /dind-cli/cli-plugins/ 2>/dev/null || true
        fi
        chmod -R a+rX /dind-cli
        exec dockerd-entrypoint.sh "$$@"
      - --
    command:
      - --log-driver=local
      - --log-opt
      - max-size=10m
      - --log-opt
      - max-file=3
    volumes:
EOF
    cat >> "$compose_file" <<EOF
      - ${srv_root}/openbot/workspace/.dind/docker:/var/lib/docker
      - ${srv_root}/openbot/dind/certs:/certs
      - ${srv_root}/openbot/dind/cli:/dind-cli
      - ${srv_root}/openbot/workspace:/workspace
EOF
    cat >> "$compose_file" <<'EOF'
    extra_hosts:
      - "host.docker.internal:host-gateway"
    healthcheck:
      test: ["CMD-SHELL", "test -f /certs/client/cert.pem && test -x /dind-cli/bin/docker && DOCKER_HOST= docker info >/dev/null 2>&1"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 5s
    networks:
      - openbot-dind-net
    mem_limit: ${OPENBOT_DIND_MEM_LIMIT}
    memswap_limit: ${OPENBOT_DIND_MEMSWAP_LIMIT}
EOF
    if [[ -n "$OPENBOT_DIND_CPUS" ]]; then
      printf '    cpus: %s\n' "$OPENBOT_DIND_CPUS" >> "$compose_file"
    fi
  fi

  cat >> "$compose_file" <<'EOF'

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
EOF
  if _openbot_dind_enabled; then
    cat >> "$compose_file" <<'EOF'
  openbot-dind-net:
    driver: bridge
EOF
  fi
  if [[ "$OPENBOT_EXPOSE_TRAEFIK" == "true" ]]; then
    cat >> "$compose_file" <<'EOF'
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
EOF
  fi
  chmod 644 "$compose_file"

  if ! _openbot_dind_enabled && cmd_exists docker && docker info >/dev/null 2>&1 \
    && docker ps -a --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot-dind'; then
    COMPOSE_REMOVE_ORPHANS=1 compose_up_stack "$dir" "OpenBot" || return 1
  else
    compose_up_stack "$dir" "OpenBot" || return 1
  fi
  if _openbot_dind_enabled; then
    local legacy_sub=""
    for legacy_sub in certs cli; do
      if [[ -d "${dir}/workspace/.dind/${legacy_sub}" && ! -L "${dir}/workspace/.dind/${legacy_sub}" ]]; then
        rm -rf "${dir}/workspace/.dind/${legacy_sub}" 2>/dev/null || true
      fi
    done
  fi
  _openbot_apply_staged_transfer_in_container "$dir"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]]; then
    prune_old_archives "openbot" || true
    cleanup_stale_temp_files "$dir" || true
  fi

  if cmd_exists docker && docker info >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'openbot'; then
    if is_interactive && [[ -t 0 && -t 1 ]]; then
      if prompt_yes_no "Run interactive 'openbot login' inside the openbot container now?" "You can run it later anytime with: docker exec -it openbot openbot login"; then
        run_with_retry "OpenBot login" docker exec -it openbot openbot login || \
          log_warn "OpenBot login was not completed. Run manually later: docker exec -it openbot openbot login"
      fi
    else
      log_info "Complete OpenBot authentication with: docker exec -it openbot openbot login"
    fi
  else
    log_info "After starting OpenBot, authenticate with: docker exec -it openbot openbot login"
  fi

  return 0
}

run_block_openbot() {
  log_section "Phase 4 Block 2: OpenBot"

  run_check_or_prompt_env \
    "ENABLE_OPENBOT" \
    "OpenBot ($(openbot_dir))" \
    openbot_check \
    openbot_status \
    "Deploy OpenBot container (4 GB max RAM + 2 GB max swap)?" \
    "Skip if OpenBot is managed separately." \
    openbot_apply
}
