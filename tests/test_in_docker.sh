#!/usr/bin/env bash
# Automated test suite for Debian 13 VPS bootstrap script, executed inside a fresh debian:13 container.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ "${1:-}" != "--inside-container" ]]; then
  exec docker run --rm \
    -v "${REPO_ROOT}:/src:ro" \
    debian:13 \
    bash /src/tests/test_in_docker.sh --inside-container
fi

# ---------------------------------------------------------------------------
# Inside debian:13 container
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0

assert_ok() {
  local desc="$1"
  shift
  if "$@"; then
    printf '[PASS] %s\n' "$desc"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf '[FAIL] %s\n' "$desc" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_grep() {
  local desc="$1"
  local pattern="$2"
  local file="$3"
  if grep -Eq "$pattern" "$file"; then
    printf '[PASS] %s\n' "$desc"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf '[FAIL] %s (pattern "%s" not found in %s)\n' "$desc" "$pattern" "$file" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

assert_not_grep() {
  local desc="$1"
  local pattern="$2"
  local file="$3"
  if ! grep -Eq "$pattern" "$file"; then
    printf '[PASS] %s\n' "$desc"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    printf '[FAIL] %s (unexpected pattern "%s" found in %s)\n' "$desc" "$pattern" "$file" >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

echo "=== Preparing Debian 13 test environment ==="
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq openssh-server e2fsprogs util-linux python3 iproute2 procps curl ca-certificates >/dev/null

rm -rf /work/vps
mkdir -p /work
cp -a /src /work/vps
chmod +x /work/vps/install.sh

# ---------------------------------------------------------------------------
# Suite 0: Syntax check
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite 0: bash -n syntax checks ==="
for f in /work/vps/install.sh /work/vps/lib/common.sh /work/vps/phases/phase1/*.sh /work/vps/phases/phase2/*.sh; do
  assert_ok "bash -n $f" bash -n "$f"
done

# ---------------------------------------------------------------------------
# Suite A: Clean non-interactive run
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite A: Clean non-interactive run ==="
OUT_A="/tmp/out_a.log"
/work/vps/install.sh --non-interactive >"$OUT_A" 2>&1
RC_A=$?
assert_ok "bootstrap.sh --non-interactive exits 0" test "$RC_A" -eq 0
assert_grep "Suite A logs [SKIP] for unconfigured prompts" '\[SKIP\]' "$OUT_A"

# ---------------------------------------------------------------------------
# Suite B: Dry-run makes zero mutations
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite B: Dry-run mode ==="
rm -rf /srv/infra /srv/data /srv/windmill /srv/hermes /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf /root/.ssh/authorized_keys
OUT_B="/tmp/out_b.log"
/work/vps/install.sh --dry-run >"$OUT_B" 2>&1
RC_B=$?
assert_ok "bootstrap.sh --dry-run exits 0" test "$RC_B" -eq 0
assert_ok "dry-run did not create /srv/infra" test ! -d /srv/infra
assert_ok "dry-run did not create ssh hardening conf" test ! -f /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf

# ---------------------------------------------------------------------------
# Suite C1: Block 1 (SSH) anti-lockout guard + GitHub key import + idempotent re-run
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C1: Block 1 (SSH) ==="
rm -f /root/.ssh/authorized_keys /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf
service ssh restart >/dev/null 2>&1 || true

# 1) Anti-lockout guard: decline GitHub key import -> must refuse PasswordAuthentication no
OUT_C1_GUARD="/tmp/out_c1_guard.log"
printf 'n\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_GUARD" 2>&1
assert_grep "Anti-lockout guard refuses disabling PasswordAuthentication" '\[WARN\] Refusing to disable PasswordAuthentication' "$OUT_C1_GUARD"
assert_ok "Anti-lockout guard did not create ssh hardening conf" test ! -f /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf

# 2) Invalid GitHub username guard
OUT_C1_BAD="/tmp/out_c1_bad.log"
printf 'y\nbad/user\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_BAD" 2>&1
assert_grep "Invalid GitHub username rejected" '\[ERR\] Invalid GitHub username' "$OUT_C1_BAD"
assert_grep "Anti-lockout guard still blocks hardening after failed import" '\[WARN\] Refusing to disable PasswordAuthentication' "$OUT_C1_BAD"

# 3) GitHub multi-key import + SSH hardening
rm -rf /tmp/mock_github /tmp/test_id_ed25519_1* /tmp/test_id_ed25519_2*
mkdir -p /tmp/mock_github
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_1
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_2
cat /tmp/test_id_ed25519_1.pub /tmp/test_id_ed25519_2.pub > /tmp/mock_github/octocat.keys

OUT_C1="/tmp/out_c1.log"
GITHUB_KEYS_BASE_URL=file:///tmp/mock_github \
  bash -c 'printf "y\noctocat\n\ny\n" | /work/vps/install.sh --only ssh --force-interactive' >"$OUT_C1" 2>&1
RC_C1=$?
assert_ok "SSH block exits 0" test "$RC_C1" -eq 0
assert_ok "/root/.ssh/authorized_keys exists" test -f /root/.ssh/authorized_keys
assert_ok "/root/.ssh/authorized_keys has chmod 600" test "$(stat -c '%a' /root/.ssh/authorized_keys)" = "600"
assert_ok "authorized_keys has 2 imported keys" test "$(wc -l < /root/.ssh/authorized_keys)" -eq 2
assert_ok "sshd -t passes" sshd -t
assert_ok "sshd -T reports passwordauthentication no" bash -c "sshd -T | grep -qx 'passwordauthentication no'"
assert_ok "sshd -T reports pubkeyauthentication yes" bash -c "sshd -T | grep -qx 'pubkeyauthentication yes'"

# 4) Idempotent re-run
OUT_C1_RE="/tmp/out_c1_re.log"
/work/vps/install.sh --only ssh --non-interactive >"$OUT_C1_RE" 2>&1
assert_grep "SSH re-run logs [OK] authorized_keys" '\[OK\] SSH public key\(s\) already present in authorized_keys\.' "$OUT_C1_RE"
assert_grep "SSH re-run logs [OK] hardening already configured" '\[OK\] SSH access & key-only hardening' "$OUT_C1_RE"
assert_ok "authorized_keys still has exactly 2 keys" test "$(wc -l < /root/.ssh/authorized_keys)" -eq 2

# 5) Overwrite failure safety: bad GitHub user preserves existing 2 keys
OUT_C1_OW_BAD="/tmp/out_c1_ow_bad.log"
printf 'y\nbad/user\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_OW_BAD" 2>&1
assert_grep "Overwrite with invalid GitHub user rejected" '\[ERR\] Invalid GitHub username' "$OUT_C1_OW_BAD"
assert_ok "Existing 2 keys preserved after failed overwrite" test "$(wc -l < /root/.ssh/authorized_keys)" -eq 2

# 6) Overwrite success: replaces existing keys with new GitHub user's keys + backup
rm -f /root/.ssh/authorized_keys.bak.* /tmp/test_id_ed25519_3*
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_3
cat /tmp/test_id_ed25519_3.pub > /tmp/mock_github/newuser.keys

OUT_C1_OW="/tmp/out_c1_ow.log"
GITHUB_KEYS_BASE_URL=file:///tmp/mock_github \
  bash -c 'printf "y\nnewuser\n\n" | /work/vps/install.sh --only ssh --force-interactive' >"$OUT_C1_OW" 2>&1
assert_grep "Overwrite success logged" '\[OK\] Overwrote /root/\.ssh/authorized_keys with 1 SSH public key' "$OUT_C1_OW"
assert_ok "authorized_keys has chmod 600 after overwrite" test "$(stat -c '%a' /root/.ssh/authorized_keys)" = "600"
assert_ok "authorized_keys now has exactly 1 key" test "$(wc -l < /root/.ssh/authorized_keys)" -eq 1
assert_ok "authorized_keys matches newuser key" grep -Fqx "$(cat /tmp/test_id_ed25519_3.pub)" /root/.ssh/authorized_keys
assert_ok "Backup file authorized_keys.bak.* created" bash -c 'ls /root/.ssh/authorized_keys.bak.* >/dev/null 2>&1'

# ---------------------------------------------------------------------------
# Suite C2: Block 2 (Tailscale + DNS + UFW) with mocked binaries
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C2: Block 2 (Network & UFW) ==="
MOCK_NET="/tmp/mock_net_bin"
mkdir -p "$MOCK_NET"
UFW_LOG="/tmp/ufw_calls.log"
TS_LOG="/tmp/ts_calls.log"
: > "$UFW_LOG"
: > "$TS_LOG"

cat > "${MOCK_NET}/tailscale" <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >> /tmp/ts_calls.log
case "${1:-}" in
  status)
    if [[ "${2:-}" == "--json" ]]; then
      if [[ -f /tmp/ts_connected ]]; then
        echo '{"BackendState":"Running"}'
      else
        echo '{"BackendState":"NeedsLogin"}'
      fi
    else
      echo "Logged out."
    fi
    ;;
  ip)
    [[ -f /tmp/ts_connected ]]
    ;;
  up)
    touch /tmp/ts_connected
    ;;
  debug)
    if [[ -f /tmp/ts_corpdns ]]; then
      echo '{"CorpDNS": true}'
    else
      echo '{"CorpDNS": false}'
    fi
    ;;
  set)
    if [[ "$*" == *"--accept-dns=true"* ]]; then
      touch /tmp/ts_corpdns
    fi
    ;;
esac
EOF

cat > "${MOCK_NET}/ufw" <<'EOF'
#!/usr/bin/env bash
echo "ufw $*" >> /tmp/ufw_calls.log
case "${1:-}" in
  status)
    if [[ -f /tmp/ufw_active ]]; then
      echo "Status: active"
    else
      echo "Status: inactive"
    fi
    ;;
  --force)
    if [[ "${2:-}" == "enable" ]]; then
      touch /tmp/ufw_active
    fi
    ;;
esac
EOF
chmod +x "${MOCK_NET}/tailscale" "${MOCK_NET}/ufw"

rm -f /tmp/ts_connected /tmp/ts_corpdns /tmp/ufw_active
OUT_C2="/tmp/out_c2.log"
PATH="${MOCK_NET}:${PATH}" bash -c 'printf "y\ny\ny\n" | /work/vps/install.sh --only network --force-interactive' >"$OUT_C2" 2>&1
assert_grep "UFW default deny incoming called" '^ufw default deny incoming$' "$UFW_LOG"
assert_grep "UFW default allow outgoing called" '^ufw default allow outgoing$' "$UFW_LOG"
assert_grep "UFW allow 80/tcp called" '^ufw allow 80/tcp ' "$UFW_LOG"
assert_grep "UFW allow 443/tcp called" '^ufw allow 443/tcp ' "$UFW_LOG"
assert_grep "UFW allow tailscale0 called" '^ufw allow in on tailscale0 ' "$UFW_LOG"
assert_grep "UFW allow 41641/udp called" '^ufw allow 41641/udp ' "$UFW_LOG"
assert_grep "UFW allow SSH 22/tcp called" '^ufw allow 22/tcp ' "$UFW_LOG"
assert_not_grep "UFW port 53 is NOT opened publicly" '53/' "$UFW_LOG"

OUT_C2_RE="/tmp/out_c2_re.log"
PATH="${MOCK_NET}:${PATH}" /work/vps/install.sh --only network --non-interactive >"$OUT_C2_RE" 2>&1
assert_grep "Network re-run logs [OK] Tailscale connection" '\[OK\] Tailscale connection' "$OUT_C2_RE"
assert_grep "Network re-run logs [OK] Tailscale DNS" '\[OK\] Tailscale DNS' "$OUT_C2_RE"
assert_grep "Network re-run logs [OK] UFW" '\[OK\] Firewall \(UFW allow-list\)' "$OUT_C2_RE"

# ---------------------------------------------------------------------------
# Suite C3: Block 3 (Swap) RAM detection, 1/4, 1/2, and [OK] skip
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C3: Block 3 (Swap) ==="
MOCK_SWAP="/tmp/mock_swap_bin"
mkdir -p "$MOCK_SWAP"
printf 'MemTotal:        8388608 kB\n' > /tmp/test_meminfo
: > /tmp/test_fstab_swap
rm -f /tmp/test_sysctl_swap.conf /tmp/active_swap_bytes /tmp/test_swapfile

cat > "${MOCK_SWAP}/swapon" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--show=SIZE" ]]; then
  if [[ -f /tmp/active_swap_bytes ]]; then
    cat /tmp/active_swap_bytes
  fi
  exit 0
elif [[ "${1:-}" == "--show=NAME" ]]; then
  if [[ -f /tmp/active_swap_bytes ]]; then
    echo "/tmp/test_swapfile"
  fi
  exit 0
fi
# Activate swapfile -> record its byte size
stat -c '%s' "$1" > /tmp/active_swap_bytes
EOF

cat > "${MOCK_SWAP}/swapoff" <<'EOF'
#!/usr/bin/env bash
rm -f /tmp/active_swap_bytes
EOF

cat > "${MOCK_SWAP}/mkswap" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "${MOCK_SWAP}/fallocate" <<'EOF'
#!/usr/bin/env bash
# Usage: fallocate -l <size>M <path>
size_arg="${2%M}"
truncate -s "${size_arg}M" "$3"
EOF
chmod +x "${MOCK_SWAP}/swapon" "${MOCK_SWAP}/swapoff" "${MOCK_SWAP}/mkswap" "${MOCK_SWAP}/fallocate"

# Quarter RAM (2048M)
OUT_C3_Q="/tmp/out_c3_q.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  bash -c 'printf "2\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_C3_Q" 2>&1
assert_grep "Quarter RAM swap sets 2048 MiB" '2048 MiB' "$OUT_C3_Q"
assert_grep "Sysctl swappiness=10 written" '^vm\.swappiness=10$' /tmp/test_sysctl_swap.conf
assert_ok "fstab has exactly 1 swap entry" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# Upgrade to Half RAM (4096M)
OUT_C3_H="/tmp/out_c3_h.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  bash -c 'printf "1\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_C3_H" 2>&1
assert_grep "Half RAM swap sets 4096 MiB" '4096 MiB' "$OUT_C3_H"
assert_ok "fstab still has exactly 1 swap entry (no duplicate)" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# Re-run when already ~1/2 RAM -> [OK] skip
OUT_C3_RE="/tmp/out_c3_re.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  /work/vps/install.sh --only swap --non-interactive >"$OUT_C3_RE" 2>&1
assert_grep "Swap re-run at 1/2 RAM logs [OK] and skips" '\[OK\] Swap is already active' "$OUT_C3_RE"

# ---------------------------------------------------------------------------
# Suite C4: Block 4 (Disk Isolation, /srv Layout, .env)
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C4: Block 4 (Disk, Dirs & .env) ==="
MOCK_DISK="/tmp/mock_disk_bin"
mkdir -p "$MOCK_DISK"
rm -rf /tmp/srv /tmp/hermes-imgs /tmp/mounted_paths /tmp/test_fstab_disk
: > /tmp/mounted_paths
: > /tmp/test_fstab_disk

cat > "${MOCK_DISK}/mountpoint" <<'EOF'
#!/usr/bin/env bash
target="${2:-$1}"
grep -Fxq "$target" /tmp/mounted_paths
EOF

cat > "${MOCK_DISK}/mount" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-a" ]]; then
  awk '!/^[[:space:]]*#/ && NF>=2 {print $2}' /tmp/test_fstab_disk > /tmp/mounted_paths
  exit 0
fi
exit 0
EOF
chmod +x "${MOCK_DISK}/mountpoint" "${MOCK_DISK}/mount"

OUT_C4="/tmp/out_c4.log"
PATH="${MOCK_DISK}:${PATH}" \
SRV_ROOT=/tmp/srv \
HERMES_IMG_DIR=/tmp/hermes-imgs \
HERMES_DISK_SIZE=16M \
ENV_FILE=/tmp/srv/infra/.env \
FSTAB_FILE=/tmp/test_fstab_disk \
  bash -c 'printf "y\ny\ny\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4" 2>&1

assert_ok "hermes-1.img created" test -f /tmp/hermes-imgs/hermes-1.img
assert_ok "hermes-2.img created" test -f /tmp/hermes-imgs/hermes-2.img
assert_ok "hermes-3.img created" test -f /tmp/hermes-imgs/hermes-3.img
assert_ok "hermes-1.img formatted as ext4" bash -c "blkid /tmp/hermes-imgs/hermes-1.img | grep -q 'ext4'"
assert_ok "fstab has 3 hermes entries" test "$(grep -c '/tmp/srv/hermes/' /tmp/test_fstab_disk)" -eq 3
assert_ok "/tmp/srv/windmill exists" test -d /tmp/srv/windmill
assert_ok "/tmp/srv/data/postgres exists" test -d /tmp/srv/data/postgres
assert_ok ".env created with chmod 600" test "$(stat -c '%a' /tmp/srv/infra/.env)" = "600"

printf 'CUSTOM_SECRET=keepme\n' >> /tmp/srv/infra/.env
OUT_C4_RE="/tmp/out_c4_re.log"
PATH="${MOCK_DISK}:${PATH}" \
SRV_ROOT=/tmp/srv \
HERMES_IMG_DIR=/tmp/hermes-imgs \
HERMES_DISK_SIZE=16M \
ENV_FILE=/tmp/srv/infra/.env \
FSTAB_FILE=/tmp/test_fstab_disk \
  /work/vps/install.sh --only disk --non-interactive >"$OUT_C4_RE" 2>&1

assert_grep "Disk re-run logs [OK] hermes-1" '\[OK\] Hermes isolated disk \(hermes-1' "$OUT_C4_RE"
assert_ok "fstab still has exactly 3 hermes entries" test "$(grep -c '/tmp/srv/hermes/' /tmp/test_fstab_disk)" -eq 3
assert_grep "Existing .env content preserved" '^CUSTOM_SECRET=keepme$' /tmp/srv/infra/.env

# ---------------------------------------------------------------------------
# Suite C5: Block 5 (Docker daemon.json & networks)
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C5: Block 5 (Docker) ==="
MOCK_DOCKER="/tmp/mock_docker_bin"
mkdir -p "$MOCK_DOCKER"
rm -f /tmp/daemon.json /tmp/daemon2.json /tmp/docker_nets

cat > "${MOCK_DOCKER}/docker" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  compose)
    echo "Docker Compose version v5.8.1"
    exit 0
    ;;
  info)
    exit 0
    ;;
  ps)
    exit 0
    ;;
  network)
    if [[ "${2:-}" == "inspect" ]]; then
      grep -Fxq "${3:-}" /tmp/docker_nets 2>/dev/null
      exit $?
    elif [[ "${2:-}" == "create" ]]; then
      echo "${3:-}" >> /tmp/docker_nets
      exit 0
    fi
    ;;
esac
exit 0
EOF
chmod +x "${MOCK_DOCKER}/docker"

OUT_C5="/tmp/out_c5.log"
PATH="${MOCK_DOCKER}:${PATH}" \
DOCKER_DAEMON_JSON=/tmp/daemon.json \
  bash -c 'printf "y\nn\ny\ny\n" | /work/vps/install.sh --only docker --force-interactive' >"$OUT_C5" 2>&1

assert_grep "daemon.json sets log-driver=local" '"log-driver": "local"' /tmp/daemon.json
assert_grep "Docker restart prompt deferred cleanly" 'Docker service restart deferred' "$OUT_C5"
assert_grep "traefik-net created" '^traefik-net$' /tmp/docker_nets
assert_grep "internal-net created" '^internal-net$' /tmp/docker_nets

# Merge into pre-existing daemon.json preserving custom keys + creating backup
rm -f /tmp/daemon2.json.bak.*
printf '{"ipv6": true, "log-driver": "json-file"}\n' > /tmp/daemon2.json
PATH="${MOCK_DOCKER}:${PATH}" \
DOCKER_DAEMON_JSON=/tmp/daemon2.json \
  bash -c 'printf "y\nn\n" | /work/vps/install.sh --only docker --force-interactive' >/dev/null 2>&1
assert_grep "daemon2.json preserves ipv6: true" '"ipv6": true' /tmp/daemon2.json
assert_grep "daemon2.json updates log-driver to local" '"log-driver": "local"' /tmp/daemon2.json
assert_ok "daemon2.json backup created" bash -c 'ls /tmp/daemon2.json.bak.* >/dev/null 2>&1'

OUT_C5_RE="/tmp/out_c5_re.log"
PATH="${MOCK_DOCKER}:${PATH}" \
DOCKER_DAEMON_JSON=/tmp/daemon.json \
  /work/vps/install.sh --only docker --non-interactive >"$OUT_C5_RE" 2>&1
assert_grep "Docker re-run logs [OK] daemon.json" '\[OK\] Docker daemon log-driver=local' "$OUT_C5_RE"
assert_grep "Docker re-run logs [OK] traefik-net" "\[OK\] Docker network 'traefik-net'" "$OUT_C5_RE"
assert_grep "Docker re-run logs [OK] internal-net" "\[OK\] Docker network 'internal-net'" "$OUT_C5_RE"

# ---------------------------------------------------------------------------
# Suite C6: Block 6 / Phase 2 Block 4 (Traefik scaffold + Do Not Touch)
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C6: Block 6 (Traefik) ==="
rm -rf /tmp/srv/traefik /tmp/srv/traefik_port80
OUT_C6="/tmp/out_c6.log"
PATH="${MOCK_DOCKER}:${PATH}" \
TRAEFIK_DIR=/tmp/srv/traefik \
TRAEFIK_ENV_FILE=/tmp/srv/traefik/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
  bash -c 'printf "y\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_C6" 2>&1

assert_ok "conf/traefik.yml created" test -f /tmp/srv/traefik/conf/traefik.yml
assert_ok "docker-compose.yml created" test -f /tmp/srv/traefik/docker-compose.yml
assert_ok "acme/acme.json created with chmod 600" test "$(stat -c '%a' /tmp/srv/traefik/acme/acme.json)" = "600"
assert_ok "traefik .env created with chmod 600" test "$(stat -c '%a' /tmp/srv/traefik/.env)" = "600"
assert_grep "traefik .env has ACME_EMAIL placeholder" '^ACME_EMAIL=$' /tmp/srv/traefik/.env

printf '# custom-user-edit\n' >> /tmp/srv/traefik/conf/traefik.yml
OUT_C6_RE="/tmp/out_c6_re.log"
PATH="${MOCK_DOCKER}:${PATH}" \
TRAEFIK_DIR=/tmp/srv/traefik \
TRAEFIK_ENV_FILE=/tmp/srv/traefik/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
  /work/vps/install.sh --only traefik --non-interactive >"$OUT_C6_RE" 2>&1

assert_grep "Traefik re-run logs exact do-not-touch message" '\[OK\] Traefik already detected — leaving existing configuration untouched\.' "$OUT_C6_RE"
assert_grep "Traefik custom edit preserved" '^# custom-user-edit$' /tmp/srv/traefik/conf/traefik.yml

# Port 80/443 listener detection via ss
MOCK_SS="/tmp/mock_ss_bin"
mkdir -p "$MOCK_SS"
cat > "${MOCK_SS}/ss" <<'EOF'
#!/usr/bin/env bash
echo 'tcp LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=123,fd=6))'
EOF
chmod +x "${MOCK_SS}/ss"
OUT_C6_PORT="/tmp/out_c6_port.log"
PATH="${MOCK_SS}:${MOCK_DOCKER}:${PATH}" \
TRAEFIK_DIR=/tmp/srv/traefik_port80 \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_port80/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
  /work/vps/install.sh --only traefik --non-interactive >"$OUT_C6_PORT" 2>&1
assert_grep "Port 80 listener triggers do-not-touch detection" '\[OK\] Traefik already detected — leaving existing configuration untouched\.' "$OUT_C6_PORT"
assert_ok "Port 80 listener did not scaffold traefik_port80" test ! -d /tmp/srv/traefik_port80

# ---------------------------------------------------------------------------
# Suite D: Phase selection & --list
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite D: install.sh --list and --phase ==="
OUT_D_LIST="/tmp/out_d_list.log"
/work/vps/install.sh --list >"$OUT_D_LIST" 2>&1
assert_ok "install.sh --list exits 0" test "$?" -eq 0
assert_grep "install.sh --list shows phase1 and phase2" 'phase2' "$OUT_D_LIST"

OUT_D_P1="/tmp/out_d_p1.log"
/work/vps/install.sh --phase 1 --dry-run >"$OUT_D_P1" 2>&1
assert_ok "install.sh --phase 1 --dry-run exits 0" test "$?" -eq 0
assert_grep "install.sh --phase 1 runs PHASE 1" 'PHASE 1:' "$OUT_D_P1"
assert_not_grep "install.sh --phase 1 skips PHASE 2" 'PHASE 2:' "$OUT_D_P1"

OUT_D_P2="/tmp/out_d_p2.log"
/work/vps/install.sh --phase 2 --dry-run >"$OUT_D_P2" 2>&1
assert_ok "install.sh --phase 2 --dry-run exits 0" test "$?" -eq 0
assert_grep "install.sh --phase 2 runs PHASE 2" 'PHASE 2:' "$OUT_D_P2"
assert_not_grep "install.sh --phase 2 skips PHASE 1" 'PHASE 1:' "$OUT_D_P2"

OUT_D_NONINT="/tmp/out_d_nonint.log"
/work/vps/install.sh --phase 2 --non-interactive >"$OUT_D_NONINT" 2>&1
assert_ok "install.sh --phase 2 --non-interactive exits 0" test "$?" -eq 0

# ---------------------------------------------------------------------------
# Final Summary
# ---------------------------------------------------------------------------
echo ""
echo "=== Test Summary: PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT} ==="
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
exit 0
