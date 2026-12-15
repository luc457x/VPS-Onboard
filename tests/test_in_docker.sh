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
  if grep -Eq -- "$pattern" "$file"; then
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
  if ! grep -Eq -- "$pattern" "$file"; then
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
apt-get install -y -qq openssh-server e2fsprogs util-linux python3 python3-yaml openssl iproute2 procps curl ca-certificates >/dev/null

rm -rf /work/vps
mkdir -p /work
cp -a /src /work/vps
chmod +x /work/vps/install.sh

# ---------------------------------------------------------------------------
# Suite 0: Syntax check
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite 0: bash -n syntax checks ==="
for f in /work/vps/install.sh /work/vps/bootstrap.sh /work/vps/install-keys.sh /work/vps/lib/*.sh /work/vps/phases/*/*.sh; do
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
assert_ok "install.sh --non-interactive exits 0" test "$RC_A" -eq 0
assert_grep "Suite A logs [SKIP] for unconfigured prompts" '\[SKIP\]' "$OUT_A"

# ---------------------------------------------------------------------------
# Suite B: Dry-run makes zero mutations
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite B: Dry-run mode ==="
rm -rf /srv/infra /srv/data /srv/windmill /srv/openbot /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf /root/.ssh/authorized_keys
OUT_B="/tmp/out_b.log"
/work/vps/install.sh --dry-run >"$OUT_B" 2>&1
RC_B=$?
assert_ok "install.sh --dry-run exits 0" test "$RC_B" -eq 0
assert_ok "dry-run did not create /srv/infra" test ! -d /srv/infra
assert_ok "dry-run did not create ssh hardening conf" test ! -f /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf

# ---------------------------------------------------------------------------
# Suite C1: Phase 1 Block 7 (Admin user → SSH keys → hardening → root lock) + idempotent re-run
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C1: Phase 1 Block 7 (Admin User, SSH Keys & Hardening) ==="
cleanup_ssh_state() {
  userdel -r deploy >/dev/null 2>&1 || true
  rm -f /etc/sudoers.d/90-vps-onboard-deploy \
        /etc/ssh/sshd_config.d/01-vps-onboard-root.conf \
        /etc/ssh/sshd_config.d/99-vps-onboard-root.conf \
        /etc/ssh/sshd_config.d/50-cloud-init.conf \
        /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf \
        /root/.ssh/authorized_keys
  service ssh restart >/dev/null 2>&1 || true
}
cleanup_ssh_state

rm -rf /tmp/mock_github /tmp/test_id_ed25519_1* /tmp/test_id_ed25519_2* /tmp/test_id_ed25519_3*
mkdir -p /tmp/mock_github
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_1
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_2
ssh-keygen -q -t ed25519 -N "" -f /tmp/test_id_ed25519_3
cat /tmp/test_id_ed25519_1.pub /tmp/test_id_ed25519_2.pub > /tmp/mock_github/octocat.keys
cat /tmp/test_id_ed25519_3.pub > /tmp/mock_github/newuser.keys

# 1) Anti-lockout guard: decline admin user + GitHub key import -> refuse PasswordAuthentication no, skip root lock
OUT_C1_GUARD="/tmp/out_c1_guard.log"
printf 'n\nn\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_GUARD" 2>&1
assert_grep "Anti-lockout guard refuses disabling PasswordAuthentication" '\[WARN\] Refusing to disable PasswordAuthentication' "$OUT_C1_GUARD"
assert_ok "Anti-lockout guard did not create ssh hardening conf" test ! -f /etc/ssh/sshd_config.d/00-bootstrap-hardening.conf
assert_ok "Root lock skipped without non-root user (no 01 conf)" test ! -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf
assert_ok "Admin user not created when declined" bash -c '! id -u deploy >/dev/null 2>&1'

# 2) Create admin user (default name, password-required sudo, no docker group) + invalid GitHub username
OUT_C1_BAD="/tmp/out_c1_bad.log"
printf 'y\n\nStrongSudoPass123!\nStrongSudoPass123!\ny\nbad/user\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_BAD" 2>&1
assert_ok "Admin user deploy created before keys" id -u deploy >/dev/null 2>&1
assert_ok "Admin user deploy in sudo group and NOT in root-equivalent docker group by default" bash -c 'id -nG deploy | grep -qw sudo && ! id -nG deploy | grep -qw docker'
assert_ok "Sudoers drop-in created with chmod 440" test "$(stat -c '%a' /etc/sudoers.d/90-vps-onboard-deploy)" = "440"
assert_grep "Sudoers drop-in requires password (ALL=(ALL:ALL) ALL)" '^deploy ALL=\(ALL:ALL\) ALL$' /etc/sudoers.d/90-vps-onboard-deploy
assert_not_grep "Sudoers drop-in does NOT grant NOPASSWD by default" 'NOPASSWD' /etc/sudoers.d/90-vps-onboard-deploy
assert_ok "Admin user deploy has usable sudo password set" bash -c 'test "$(passwd -S deploy | awk "{print \$2}")" = "P"'
assert_grep "Invalid GitHub username rejected" '\[ERR\] Invalid GitHub username' "$OUT_C1_BAD"
assert_grep "Anti-lockout guard still blocks hardening after failed import" '\[WARN\] Refusing to disable PasswordAuthentication' "$OUT_C1_BAD"
assert_ok "Root lock skipped while admin user has no keys" test ! -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf

# 3) Admin user exists -> misspelled GitHub user -> interactive retry -> octocat import + hardening + root lock
OUT_C1="/tmp/out_c1.log"
GITHUB_KEYS_BASE_URL=file:///tmp/mock_github \
  bash -c 'printf "n\ny\nnonexistent_typo_user\ny\noctocat\ny\ny\n" | /work/vps/install.sh --only ssh --force-interactive' >"$OUT_C1" 2>&1
RC_C1=$?
assert_ok "SSH block exits 0" test "$RC_C1" -eq 0
assert_grep "Misspelled GitHub user prompted for retry" 'GitHub SSH public key import failed\. Retry\?' "$OUT_C1"
assert_grep "Retry succeeded after re-entering valid GitHub user" '\[RUN\] Retrying: GitHub SSH public key import' "$OUT_C1"
assert_ok "/home/deploy/.ssh/authorized_keys exists" test -f /home/deploy/.ssh/authorized_keys
assert_ok "deploy authorized_keys has chmod 600" test "$(stat -c '%a' /home/deploy/.ssh/authorized_keys)" = "600"
assert_ok "deploy authorized_keys owned by deploy" test "$(stat -c '%U' /home/deploy/.ssh/authorized_keys)" = "deploy"
assert_ok "deploy authorized_keys has 2 imported keys" test "$(wc -l < /home/deploy/.ssh/authorized_keys)" -eq 2
assert_ok "Keys were NOT written to /root/.ssh/authorized_keys" test ! -f /root/.ssh/authorized_keys
assert_ok "sshd -t passes" sshd -t
assert_ok "sshd -T reports passwordauthentication no" bash -c "sshd -T | grep -qx 'passwordauthentication no'"
assert_ok "sshd -T reports pubkeyauthentication yes" bash -c "sshd -T | grep -qx 'pubkeyauthentication yes'"
assert_ok "01-vps-onboard-root.conf created after keys verified" test -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf
assert_ok "sshd -T reports permitrootlogin no" bash -c "sshd -T | grep -qx 'permitrootlogin no'"

# 4) Idempotent re-run
OUT_C1_RE="/tmp/out_c1_re.log"
/work/vps/install.sh --only ssh --non-interactive >"$OUT_C1_RE" 2>&1
assert_grep "SSH re-run logs [OK] admin user" "\[OK\] Admin user 'deploy'" "$OUT_C1_RE"
assert_grep "SSH re-run logs [OK] authorized_keys" '\[OK\] SSH public key\(s\) already present in /home/deploy/\.ssh/authorized_keys\.' "$OUT_C1_RE"
assert_grep "SSH re-run logs [OK] hardening already configured" '\[OK\] SSH access & key-only hardening' "$OUT_C1_RE"
assert_grep "SSH re-run logs [OK] root lock already configured" '\[OK\] Root SSH login lockdown' "$OUT_C1_RE"
assert_ok "deploy authorized_keys still has exactly 2 keys" test "$(wc -l < /home/deploy/.ssh/authorized_keys)" -eq 2

# 5) Overwrite failure safety: bad GitHub user preserves existing 2 keys
OUT_C1_OW_BAD="/tmp/out_c1_ow_bad.log"
printf 'n\ny\nbad/user\nn\nn\nn\n' | /work/vps/install.sh --only ssh --force-interactive >"$OUT_C1_OW_BAD" 2>&1
assert_grep "Overwrite with invalid GitHub user rejected" '\[ERR\] Invalid GitHub username' "$OUT_C1_OW_BAD"
assert_ok "Existing 2 keys preserved after failed overwrite" test "$(wc -l < /home/deploy/.ssh/authorized_keys)" -eq 2

# 6) Overwrite success: replaces deploy's keys with the new GitHub user's keys + backup
rm -f /home/deploy/.ssh/authorized_keys.bak.*
OUT_C1_OW="/tmp/out_c1_ow.log"
GITHUB_KEYS_BASE_URL=file:///tmp/mock_github \
  bash -c 'printf "n\ny\nnewuser\nn\nn\n" | /work/vps/install.sh --only ssh --force-interactive' >"$OUT_C1_OW" 2>&1
assert_grep "Overwrite success logged" '\[OK\] Overwrote /home/deploy/\.ssh/authorized_keys with 1 SSH public key' "$OUT_C1_OW"
assert_ok "authorized_keys has chmod 600 after overwrite" test "$(stat -c '%a' /home/deploy/.ssh/authorized_keys)" = "600"
assert_ok "authorized_keys now has exactly 1 key" test "$(wc -l < /home/deploy/.ssh/authorized_keys)" -eq 1
assert_ok "authorized_keys matches newuser key" grep -Fqx "$(cat /tmp/test_id_ed25519_3.pub)" /home/deploy/.ssh/authorized_keys
assert_ok "Backup file authorized_keys.bak.* created" bash -c 'ls /home/deploy/.ssh/authorized_keys.bak.* >/dev/null 2>&1'

# 7) Root-only fallback: declining the non-root user imports keys into root, hardens SSH, but never locks root
cleanup_ssh_state
OUT_C1_ROOT="/tmp/out_c1_root.log"
GITHUB_KEYS_BASE_URL=file:///tmp/mock_github \
  bash -c 'printf "n\ny\noctocat\n\ny\n" | /work/vps/install.sh --only ssh --force-interactive' >"$OUT_C1_ROOT" 2>&1
assert_ok "Root fallback imports 2 keys into /root/.ssh/authorized_keys" test "$(wc -l < /root/.ssh/authorized_keys)" -eq 2
assert_ok "Root fallback still sets passwordauthentication no" bash -c "sshd -T | grep -qx 'passwordauthentication no'"
assert_ok "Root fallback never writes PermitRootLogin no conf" test ! -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf

# 8) Cloud-init drop-in precedence (50-cloud-init.conf) & legacy 99- migration
cleanup_ssh_state
DEPLOY_PW_C1_HASH="$(openssl passwd -6 'StrongSudoPass123!')"
printf 'PermitRootLogin yes\n' > /etc/ssh/sshd_config.d/50-cloud-init.conf
printf 'PermitRootLogin no\n' > /etc/ssh/sshd_config.d/99-vps-onboard-root.conf
mkdir -p /home/deploy/.ssh
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy ADMIN_PASSWORD_HASH="$DEPLOY_PW_C1_HASH" LOCK_ROOT_SSH=no GITHUB_USER="" \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >/dev/null 2>&1
cat /tmp/test_id_ed25519_1.pub > /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys
chown -R deploy:deploy /home/deploy/.ssh
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy LOCK_ROOT_SSH=yes \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >/dev/null 2>&1
assert_ok "01-vps-onboard-root.conf overrides 50-cloud-init.conf" test -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf
assert_ok "Legacy 99-vps-onboard-root.conf migrated and removed" test ! -f /etc/ssh/sshd_config.d/99-vps-onboard-root.conf
assert_ok "sshd -T enforces permitrootlogin no over 50-cloud-init.conf" bash -c "sshd -T | grep -qx 'permitrootlogin no'"
cleanup_ssh_state

# ---------------------------------------------------------------------------
# Suite C2: Phase 1 Block 8 (Tailscale + DNS + UFW) with mocked binaries
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C2: Phase 1 Block 8 (Network & UFW) ==="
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

rm -f /tmp/ufw_rules
: > /tmp/ufw_rules
cat > "${MOCK_NET}/ufw" <<'EOF'
#!/usr/bin/env bash
echo "ufw $*" >> /tmp/ufw_calls.log
case "${1:-}" in
  status)
    if [[ -f /tmp/ufw_active ]]; then
      echo "Status: active"
      if [[ -f /tmp/ufw_rules ]]; then
        while IFS= read -r spec; do
          [[ -n "$spec" ]] && printf '%-27s ALLOW       Anywhere\n' "$spec"
        done < /tmp/ufw_rules
      fi
    else
      echo "Status: inactive"
    fi
    ;;
  allow)
    rule_spec="${2:-}"
    if [[ "$rule_spec" == "in" && "${3:-}" == "on" ]]; then
      rule_spec="Anywhere on ${4:-}"
    fi
    if [[ -n "$rule_spec" ]] && ! grep -Fxq "$rule_spec" /tmp/ufw_rules 2>/dev/null; then
      printf '%s\n' "$rule_spec" >> /tmp/ufw_rules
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
PATH="${MOCK_NET}:${PATH}" bash -c 'printf "n\ny\ny\ny\n" | /work/vps/install.sh --only network --force-interactive' >"$OUT_C2" 2>&1
assert_grep "UFW default deny incoming called" '^ufw default deny incoming$' "$UFW_LOG"
assert_grep "UFW default allow outgoing called" '^ufw default allow outgoing$' "$UFW_LOG"
assert_grep "UFW allow 80/tcp called" '^ufw allow 80/tcp ' "$UFW_LOG"
assert_grep "UFW allow 443/tcp called" '^ufw allow 443/tcp ' "$UFW_LOG"
assert_grep "UFW allow tailscale0 called" '^ufw allow in on tailscale0 ' "$UFW_LOG"
assert_grep "UFW allow 41641/udp called" '^ufw allow 41641/udp ' "$UFW_LOG"
assert_grep "UFW allow SSH 22/tcp called" '^ufw allow 22/tcp ' "$UFW_LOG"
assert_not_grep "UFW port 53 is NOT opened publicly" '53/' "$UFW_LOG"
assert_grep "Tailscale disables subnet SNAT on connection" '^tailscale set --snat-subnet-routes=false$' "$TS_LOG"

OUT_C2_RE="/tmp/out_c2_re.log"
PATH="${MOCK_NET}:${PATH}" /work/vps/install.sh --only network --non-interactive >"$OUT_C2_RE" 2>&1
assert_grep "Network re-run logs [OK] Tailscale connection" '\[OK\] Tailscale connection' "$OUT_C2_RE"
assert_grep "Network re-run logs [OK] Tailscale DNS" '\[OK\] Tailscale DNS' "$OUT_C2_RE"
assert_grep "Network re-run logs [OK] UFW" '\[OK\] Firewall \(UFW allow-list\)' "$OUT_C2_RE"

# UFW detects unallowed custom SSH_PORT and adds it on apply
assert_ok "ufw_check detects missing custom SSH_PORT=2222 and ufw_apply allows it" bash -c '
  export PATH="/tmp/mock_net_bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase1/08_network_firewall.sh
  SSH_PORT=2222
  ! ufw_check &&
  ufw_apply >/dev/null &&
  ufw_check
'
assert_grep "UFW allow custom SSH 2222/tcp called" '^ufw allow 2222/tcp ' "$UFW_LOG"

# Tailscale signed APT repository installation (no curl | sh)
assert_not_grep "08_network_firewall.sh does NOT pipe curl into sh" 'tailscale\.com/install\.sh|curl.*\|[[:space:]]*sh' /work/vps/phases/phase1/08_network_firewall.sh
rm -rf /tmp/mock_ts_apt /tmp/mock_ts_repo /tmp/ts_keyring.gpg /tmp/ts.sources /tmp/ts.list /tmp/mock_ts_apt.log
mkdir -p /tmp/mock_ts_apt /tmp/mock_ts_repo
printf 'MOCK-TAILSCALE-GPG-KEYRING-BYTES\n' > /tmp/mock_ts_repo/trixie.noarmor.gpg
printf 'deb https://pkgs.tailscale.com/stable/debian trixie main\n' > /tmp/ts.list
cat > /tmp/mock_ts_apt/apt-get <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /tmp/mock_ts_apt.log
if [[ "$*" == *"install"* && "$*" == *"tailscale"* ]]; then
  printf '#!/bin/sh\nexit 0\n' > /tmp/mock_ts_apt/tailscale
  chmod +x /tmp/mock_ts_apt/tailscale
fi
exit 0
EOF
chmod +x /tmp/mock_ts_apt/apt-get
assert_ok "tailscale_install_apply installs via signed APT keyring + DEB822 .sources" bash -c '
  export PATH="/tmp/mock_ts_apt:${PATH}"
  export TAILSCALE_APT_BASE_URL="file:///tmp/mock_ts_repo"
  export TAILSCALE_KEYRING_FILE="/tmp/ts_keyring.gpg"
  export TAILSCALE_SOURCES_FILE="/tmp/ts.sources"
  export TAILSCALE_LEGACY_LIST_FILE="/tmp/ts.list"
  export TAILSCALE_DEBIAN_CODENAME="trixie"
  export TAILSCALE_DEBIAN_ARCH="amd64"
  export VPS_ARCHIVE_DIR="/tmp/mock_ts_apt/archives"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase1/08_network_firewall.sh
  tailscale_install_apply >/dev/null 2>&1
'
assert_ok "Tailscale keyring downloaded with chmod 644" test "$(stat -c '%a' /tmp/ts_keyring.gpg)" = "644"
assert_grep "Tailscale .sources enforces Signed-By keyring" '^Signed-By: /tmp/ts_keyring\.gpg$' /tmp/ts.sources
assert_grep "Tailscale .sources targets trixie suite" '^Suites: trixie$' /tmp/ts.sources
assert_ok "Legacy tailscale.list cleaned up after DEB822 migration" test ! -f /tmp/ts.list
assert_grep "Tailscale install runs apt-get update" '^update ' /tmp/mock_ts_apt.log
assert_grep "Tailscale install runs apt-get install tailscale" 'install -y -qq tailscale' /tmp/mock_ts_apt.log

# Non-interactive guard: bare 'tailscale up' must NOT hang when TAILSCALE_AUTHKEY is empty
assert_ok "tailscale_connected_apply skips without hanging when non-interactive and TAILSCALE_AUTHKEY empty" bash -c '
  export NON_INTERACTIVE=1 FORCE_INTERACTIVE=0 TAILSCALE_AUTHKEY=""
  export PATH="/tmp/mock_ts_apt:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase1/08_network_firewall.sh
  ! tailscale_connected_apply >/dev/null 2>&1
'

# ---------------------------------------------------------------------------
# Suite C3: Phase 1 Block 5 (Swap) RAM detection, 1/4, 1/2, and [OK] skip
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C3: Phase 1 Block 5 (Swap) ==="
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

# Quarter RAM (2048M) -> menu option 3
OUT_C3_Q="/tmp/out_c3_q.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  bash -c 'printf "3\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_C3_Q" 2>&1
assert_grep "Quarter RAM swap sets 2048 MiB" '2048 MiB' "$OUT_C3_Q"
assert_grep "Sysctl swappiness=10 written" '^vm\.swappiness=10$' /tmp/test_sysctl_swap.conf
assert_ok "fstab has exactly 1 swap entry" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# Upgrade to Half RAM (4096M) -> menu option 2
OUT_C3_H="/tmp/out_c3_h.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  bash -c 'printf "2\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_C3_H" 2>&1
assert_grep "Half RAM swap sets 4096 MiB" '4096 MiB' "$OUT_C3_H"
assert_ok "fstab still has exactly 1 swap entry (no duplicate)" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# Upgrade to Full RAM (8192M = 1x RAM, recommended) -> menu option 1
OUT_C3_F="/tmp/out_c3_f.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  bash -c 'printf "1\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_C3_F" 2>&1
assert_grep "Full RAM swap sets 8192 MiB" '8192 MiB' "$OUT_C3_F"
assert_ok "fstab still has exactly 1 swap entry after full swap" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# Re-run when already ~1x RAM -> [OK] skip
OUT_C3_RE="/tmp/out_c3_re.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
  /work/vps/install.sh --only swap --non-interactive >"$OUT_C3_RE" 2>&1
assert_grep "Swap re-run at 1x RAM logs [OK] and skips" '\[OK\] Swap is already active' "$OUT_C3_RE"

# Non-interactive SWAP_MODE=full override
rm -f /tmp/active_swap_bytes
OUT_C3_ENV="/tmp/out_c3_env.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
SWAP_MODE=full \
  /work/vps/install.sh --only swap --non-interactive >"$OUT_C3_ENV" 2>&1
assert_grep "SWAP_MODE=full non-interactive configures 8192 MiB" '8192 MiB' "$OUT_C3_ENV"

# ---------------------------------------------------------------------------
# Suite C4: Phase 1 Block 6 (Disk Isolation, /srv Layout, .env)
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite C4: Phase 1 Block 6 (Disk, Dirs & .env) ==="
MOCK_DISK="/tmp/mock_disk_bin"
mkdir -p "$MOCK_DISK"
rm -rf /tmp/srv /tmp/openbot-imgs /tmp/mounted_paths /tmp/test_fstab_disk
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
OPENBOT_IMG_DIR=/tmp/openbot-imgs \
OPENBOT_DISK_SIZE=16M \
ENV_FILE=/tmp/srv/infra/.env \
FSTAB_FILE=/tmp/test_fstab_disk \
  bash -c 'printf "y\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4" 2>&1

assert_ok "openbot.img created" test -f /tmp/openbot-imgs/openbot.img
assert_ok "openbot.img formatted as ext4" bash -c "blkid /tmp/openbot-imgs/openbot.img | grep -q 'ext4'"
assert_ok "fstab has 1 openbot entry" test "$(grep -c '/tmp/srv/openbot/workspace' /tmp/test_fstab_disk)" -eq 1
assert_ok "/tmp/srv/openbot/workspace exists" test -d /tmp/srv/openbot/workspace
assert_ok "/tmp/srv/windmill exists" test -d /tmp/srv/windmill
assert_ok "/tmp/srv/data/postgres exists" test -d /tmp/srv/data/postgres
assert_ok ".env created with chmod 600" test "$(stat -c '%a' /tmp/srv/infra/.env)" = "600"

printf 'CUSTOM_SECRET=keepme\n' >> /tmp/srv/infra/.env
OUT_C4_RE="/tmp/out_c4_re.log"
PATH="${MOCK_DISK}:${PATH}" \
SRV_ROOT=/tmp/srv \
OPENBOT_IMG_DIR=/tmp/openbot-imgs \
OPENBOT_DISK_SIZE=16M \
ENV_FILE=/tmp/srv/infra/.env \
FSTAB_FILE=/tmp/test_fstab_disk \
  /work/vps/install.sh --only disk --non-interactive >"$OUT_C4_RE" 2>&1

assert_grep "Disk re-run logs [OK] openbot" '\[OK\] OpenBot isolated disk' "$OUT_C4_RE"
assert_ok "fstab still has exactly 1 openbot entry" test "$(grep -c '/tmp/srv/openbot/workspace' /tmp/test_fstab_disk)" -eq 1
assert_grep "Existing .env content preserved" '^CUSTOM_SECRET=keepme$' /tmp/srv/infra/.env

# Auto remainder calculation (OPENBOT_DISK_GB=auto with LINUX_RESERVE_GB=45) & explicit GB override
assert_ok "OPENBOT_DISK_GB=auto resolves 92G avail - 45G reserve = 47G" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase1/06_disk_layout.sh
  OPENBOT_IMG_DIR=/tmp/nonexistent_openbot_imgs
  OPENBOT_DISK_GB=auto
  LINUX_RESERVE_GB=45
  OPENBOT_ROOT_AVAIL_GB=92
  test "$(_resolve_openbot_disk_size)" = "47G"
'
assert_ok "OPENBOT_DISK_GB=30 resolves explicit 30G" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase1/06_disk_layout.sh
  OPENBOT_IMG_DIR=/tmp/nonexistent_openbot_imgs
  OPENBOT_DISK_GB=30
  test "$(_resolve_openbot_disk_size)" = "30G"
'

# Insufficient space guard: 40G available <= 45G reserve -> skips safely without creating openbot.img
rm -rf /tmp/srv_low /tmp/openbot-imgs-low /tmp/test_fstab_low
: > /tmp/test_fstab_low
OUT_C4_LOW="/tmp/out_c4_low.log"
PATH="${MOCK_DISK}:${PATH}" \
SRV_ROOT=/tmp/srv_low \
OPENBOT_IMG_DIR=/tmp/openbot-imgs-low \
OPENBOT_DISK_GB=auto \
LINUX_RESERVE_GB=45 \
OPENBOT_ROOT_AVAIL_GB=40 \
ENV_FILE=/tmp/srv_low/infra/.env \
FSTAB_FILE=/tmp/test_fstab_low \
  bash -c 'printf "y\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4_LOW" 2>&1
assert_grep "Insufficient space logs warning and refuses to starve /" 'Insufficient free space on /' "$OUT_C4_LOW"
assert_ok "Insufficient space did NOT create openbot.img" test ! -f /tmp/openbot-imgs-low/openbot.img

# Resize shrink guard + DinD container stop/start ordering + rebuild
MOCK_DISK_RESIZE="/tmp/mock_disk_resize"
rm -rf "$MOCK_DISK_RESIZE" /tmp/srv_rsz /tmp/openbot-imgs-rsz /tmp/test_fstab_rsz /tmp/mounted_rsz /tmp/rsz_calls.log
mkdir -p "$MOCK_DISK_RESIZE" /tmp/srv_rsz/openbot/workspace /tmp/openbot-imgs-rsz
/usr/bin/truncate -s 2G /tmp/openbot-imgs-rsz/openbot.img
printf '%s\n' '/tmp/srv_rsz/openbot/workspace' > /tmp/mounted_rsz
printf '/tmp/openbot-imgs-rsz/openbot.img /tmp/srv_rsz/openbot/workspace ext4 loop,defaults,nofail 0 2\n' > /tmp/test_fstab_rsz

cat > "${MOCK_DISK_RESIZE}/mountpoint" <<'EOF'
#!/usr/bin/env bash
target="${2:-$1}"
grep -Fxq "$target" /tmp/mounted_rsz
EOF
cat > "${MOCK_DISK_RESIZE}/mount" <<'EOF'
#!/usr/bin/env bash
echo "mount $*" >> /tmp/rsz_calls.log
if [[ "${1:-}" == "-a" ]]; then
  awk '!/^[[:space:]]*#/ && NF>=2 {print $2}' /tmp/test_fstab_rsz > /tmp/mounted_rsz
fi
exit 0
EOF
cat > "${MOCK_DISK_RESIZE}/umount" <<'EOF'
#!/usr/bin/env bash
echo "umount $*" >> /tmp/rsz_calls.log
: > /tmp/mounted_rsz
exit 0
EOF
cat > "${MOCK_DISK_RESIZE}/truncate" <<'EOF'
#!/usr/bin/env bash
echo "truncate $*" >> /tmp/rsz_calls.log
/usr/bin/truncate "$@"
EOF
cat > "${MOCK_DISK_RESIZE}/e2fsck" <<'EOF'
#!/usr/bin/env bash
echo "e2fsck $*" >> /tmp/rsz_calls.log
exit 0
EOF
cat > "${MOCK_DISK_RESIZE}/resize2fs" <<'EOF'
#!/usr/bin/env bash
echo "resize2fs $*" >> /tmp/rsz_calls.log
exit 0
EOF
cat > "${MOCK_DISK_RESIZE}/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> /tmp/rsz_calls.log
if [[ "${1:-}" == "ps" ]]; then
  printf 'openbot\nopenbot-dind\n'
fi
exit 0
EOF
chmod +x "${MOCK_DISK_RESIZE}/"{mountpoint,mount,umount,truncate,e2fsck,resize2fs,docker}

OUT_C4_SHRINK="/tmp/out_c4_shrink.log"
: > /tmp/rsz_calls.log
PATH="${MOCK_DISK_RESIZE}:${PATH}" \
SRV_ROOT=/tmp/srv_rsz \
OPENBOT_IMG_DIR=/tmp/openbot-imgs-rsz \
OPENBOT_ROOT_AVAIL_GB=20 \
ENV_FILE=/tmp/srv_rsz/infra/.env \
FSTAB_FILE=/tmp/test_fstab_rsz \
  bash -c 'printf "y\n1\n1\nn\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4_SHRINK" 2>&1
assert_grep "Disk grow rejects shrink attempt (1G <= 2G)" 'Refusing to shrink or keep same size' "$OUT_C4_SHRINK"
assert_ok "Shrink attempt kept openbot.img at 2 GiB" test "$(stat -c '%s' /tmp/openbot-imgs-rsz/openbot.img)" -eq $((2 * 1073741824))
assert_not_grep "Shrink attempt did NOT invoke truncate or docker stop" 'truncate|docker stop' /tmp/rsz_calls.log

OUT_C4_SAME="/tmp/out_c4_same.log"
: > /tmp/rsz_calls.log
PATH="${MOCK_DISK_RESIZE}:${PATH}" \
SRV_ROOT=/tmp/srv_rsz \
OPENBOT_IMG_DIR=/tmp/openbot-imgs-rsz \
OPENBOT_ROOT_AVAIL_GB=20 \
ENV_FILE=/tmp/srv_rsz/infra/.env \
FSTAB_FILE=/tmp/test_fstab_rsz \
  bash -c 'printf "y\n1\n2\nn\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4_SAME" 2>&1
assert_grep "Disk grow rejects equal size attempt (2G <= 2G)" 'Refusing to shrink or keep same size' "$OUT_C4_SAME"

OUT_C4_GROW="/tmp/out_c4_grow.log"
: > /tmp/rsz_calls.log
PATH="${MOCK_DISK_RESIZE}:${PATH}" \
SRV_ROOT=/tmp/srv_rsz \
OPENBOT_IMG_DIR=/tmp/openbot-imgs-rsz \
OPENBOT_ROOT_AVAIL_GB=20 \
ENV_FILE=/tmp/srv_rsz/infra/.env \
FSTAB_FILE=/tmp/test_fstab_rsz \
  bash -c 'printf "y\n1\n4\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4_GROW" 2>&1
assert_grep "Disk grow 2G -> 4G succeeds" 'Resized OpenBot loop image to 4G safely' "$OUT_C4_GROW"
assert_ok "Disk grow updated openbot.img to 4 GiB" test "$(stat -c '%s' /tmp/openbot-imgs-rsz/openbot.img)" -eq $((4 * 1073741824))
assert_ok "Disk grow stopped openbot & openbot-dind before umount and restarted them in reverse" python3 -c '
with open("/tmp/rsz_calls.log", "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
assert lines.index("docker stop openbot") < lines.index("docker stop openbot-dind") < lines.index("umount /tmp/srv_rsz/openbot/workspace"), lines
assert lines.index("umount /tmp/srv_rsz/openbot/workspace") < lines.index("truncate -s 4G /tmp/openbot-imgs-rsz/openbot.img") < lines.index("resize2fs /tmp/openbot-imgs-rsz/openbot.img"), lines
assert lines.index("mount -a") < lines.index("docker start openbot-dind") < lines.index("docker start openbot"), lines
'

OUT_C4_REBUILD="/tmp/out_c4_rebuild.log"
: > /tmp/rsz_calls.log
PATH="${MOCK_DISK_RESIZE}:${PATH}" \
SRV_ROOT=/tmp/srv_rsz \
OPENBOT_IMG_DIR=/tmp/openbot-imgs-rsz \
OPENBOT_DISK_SIZE=16M \
ENV_FILE=/tmp/srv_rsz/infra/.env \
FSTAB_FILE=/tmp/test_fstab_rsz \
  bash -c 'printf "y\n2\nREBUILD\n" | /work/vps/install.sh --only disk --force-interactive' >"$OUT_C4_REBUILD" 2>&1
assert_ok "Disk rebuild stopped both openbot and openbot-dind before umount" python3 -c '
with open("/tmp/rsz_calls.log", "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
assert lines.index("docker stop openbot") < lines.index("umount /tmp/srv_rsz/openbot/workspace"), lines
assert lines.index("docker stop openbot-dind") < lines.index("umount /tmp/srv_rsz/openbot/workspace"), lines
'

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
  bash -c 'printf "n\ny\nn\ny\ny\n" | /work/vps/install.sh --only docker --force-interactive' >"$OUT_C5" 2>&1

assert_grep "daemon.json sets log-driver=local" '"log-driver": "local"' /tmp/daemon.json
assert_grep "daemon.json sets userland-proxy=false" '"userland-proxy": false' /tmp/daemon.json
assert_grep "Docker restart prompt deferred cleanly" 'Docker service restart deferred' "$OUT_C5"
assert_grep "traefik-net created" '^traefik-net$' /tmp/docker_nets
assert_grep "internal-net created" '^internal-net$' /tmp/docker_nets

# Merge into pre-existing daemon.json preserving custom keys + creating backup
rm -f /tmp/daemon2.json.bak.*
printf '{"ipv6": true, "log-driver": "json-file"}\n' > /tmp/daemon2.json
PATH="${MOCK_DOCKER}:${PATH}" \
DOCKER_DAEMON_JSON=/tmp/daemon2.json \
  bash -c 'printf "n\ny\nn\nn\nn\n" | /work/vps/install.sh --only docker --force-interactive' >/dev/null 2>&1
assert_grep "daemon2.json preserves ipv6: true" '"ipv6": true' /tmp/daemon2.json
assert_grep "daemon2.json updates log-driver to local" '"log-driver": "local"' /tmp/daemon2.json
assert_grep "daemon2.json sets userland-proxy=false" '"userland-proxy": false' /tmp/daemon2.json
assert_ok "daemon2.json backup created" bash -c 'ls /tmp/daemon2.json.bak.* >/dev/null 2>&1'
assert_ok "daemon_json_has_local_driver detects missing userland-proxy=false" bash -c '
  printf "{\"log-driver\": \"local\"}\n" > /tmp/daemon_missing_up.json
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase2/01_docker.sh
  DOCKER_DAEMON_JSON=/tmp/daemon_missing_up.json
  ! daemon_json_has_local_driver
'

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
  bash -c 'printf "y\n3\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_C6" 2>&1

assert_ok "conf/traefik.yml created" test -f /tmp/srv/traefik/conf/traefik.yml
assert_ok "docker-compose.yml created" test -f /tmp/srv/traefik/docker-compose.yml
assert_ok "acme/acme.json created with chmod 600" test "$(stat -c '%a' /tmp/srv/traefik/acme/acme.json)" = "600"
assert_ok "traefik .env created with chmod 600" test "$(stat -c '%a' /tmp/srv/traefik/.env)" = "600"
assert_grep "traefik .env has ACME_EMAIL placeholder" '^ACME_EMAIL=$' /tmp/srv/traefik/.env
assert_grep "traefik .env defines TRAEFIK_DASHBOARD_DOMAIN" '^TRAEFIK_DASHBOARD_DOMAIN=' /tmp/srv/traefik/.env
assert_grep "traefik docker-compose defines tailscale-only dashboard router" 'traefik-dashboard\.middlewares=tailscale-only@file,sec-headers@file' /tmp/srv/traefik/docker-compose.yml
assert_grep "traefik docker-compose routes dashboard to api@internal" 'traefik-dashboard\.service=api@internal' /tmp/srv/traefik/docker-compose.yml
assert_not_grep "traefik docker-compose omits conflicting CLI acme.email command" '--certificatesresolvers\.letsencrypt\.acme\.email' /tmp/srv/traefik/docker-compose.yml
assert_grep "traefik.yml uses read-only docker-socket-proxy endpoint" 'endpoint: "tcp://traefik-socket-proxy:2375"' /tmp/srv/traefik/conf/traefik.yml
assert_ok "traefik compose isolates docker.sock behind read-only socket-proxy on internal network" python3 - <<'PY'
import yaml
with open("/tmp/srv/traefik/docker-compose.yml", "r", encoding="utf-8") as f:
    doc = yaml.safe_load(f)
svcs = doc["services"]
assert set(svcs.keys()) == {"traefik-socket-proxy", "traefik"}, f"Unexpected services: {set(svcs.keys())}"
sp = svcs["traefik-socket-proxy"]
tr = svcs["traefik"]
assert sp["image"] == "tecnativa/docker-socket-proxy:v0.5.0", f"Unexpected socket-proxy image: {sp['image']}"
assert tr["image"] == "traefik:v3.6.25", f"Unexpected traefik image: {tr['image']}"
assert sp.get("read_only") is True
assert "no-new-privileges:true" in sp.get("security_opt", [])
assert "no-new-privileges:true" in tr.get("security_opt", [])
assert "0.0.0.0:80:80" in tr.get("ports", []), f"port 80 must bind IPv4-only: {tr.get('ports')}"
assert "0.0.0.0:443:443" in tr.get("ports", []), f"port 443 must bind IPv4-only: {tr.get('ports')}"
assert "ports" not in sp, "socket-proxy must never publish host ports"
assert "/var/run/docker.sock:/var/run/docker.sock:ro" in sp.get("volumes", [])
assert not any("docker.sock" in v for v in tr.get("volumes", [])), f"traefik must NOT mount docker.sock: {tr.get('volumes')}"
assert sp["networks"] == ["socket-proxy-net"], f"socket-proxy must only join socket-proxy-net: {sp['networks']}"
assert "socket-proxy-net" in tr["networks"]
assert sp.get("healthcheck", {}).get("test"), "socket-proxy must define a healthcheck"
assert tr.get("depends_on", {}).get("traefik-socket-proxy", {}).get("condition") == "service_healthy", f"traefik must wait for healthy socket-proxy: {tr.get('depends_on')}"
env = sp["environment"]
for k in ("CONTAINERS", "NETWORKS", "EVENTS", "INFO", "PING", "VERSION"):
    assert env[k] == 1, f"Expected {k}=1, got {env.get(k)}"
for k in ("POST", "EXEC", "SECRETS", "IMAGES", "VOLUMES", "BUILD", "SYSTEM"):
    assert env[k] == 0, f"Expected {k}=0, got {env.get(k)}"
assert doc["networks"]["socket-proxy-net"].get("internal") is True
PY

# Test Case C6b: Interactive Custom Domain + Cloudflare DNS-01 valid HTTPS certs
rm -rf /tmp/srv/traefik_custom /tmp/test_custom_master.env
OUT_C6B="/tmp/out_c6b.log"
PATH="${MOCK_DOCKER}:${PATH}" \
ENV_FILE=/tmp/test_custom_master.env \
TRAEFIK_DIR=/tmp/srv/traefik_custom \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_custom/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
  bash -c 'printf "y\n2\nmyvps.dev\n3\nops@myvps.dev\ncf_secret_tok\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_C6B" 2>&1
assert_ok "Custom domain + Cloudflare DNS-01 interactive setup exits 0" test "$?" -eq 0
assert_grep "Custom domain persists BASE_DOMAIN=myvps.dev" '^BASE_DOMAIN=myvps\.dev$' /tmp/test_custom_master.env
assert_grep "Custom domain derives PIHOLE_DOMAIN=pihole.myvps.dev" '^PIHOLE_DOMAIN=pihole\.myvps\.dev$' /tmp/test_custom_master.env
assert_grep "Custom domain derives WINDMILL_DOMAIN=windmill.myvps.dev" '^WINDMILL_DOMAIN=windmill\.myvps\.dev$' /tmp/test_custom_master.env
assert_grep "Custom domain persists TRAEFIK_ACME_MODE=dns01" '^TRAEFIK_ACME_MODE=dns01$' /tmp/test_custom_master.env
assert_grep "Custom domain persists TRAEFIK_DNS_PROVIDER=cloudflare" '^TRAEFIK_DNS_PROVIDER=cloudflare$' /tmp/test_custom_master.env
assert_grep "Custom domain persists CF_DNS_API_TOKEN in traefik .env" '^CF_DNS_API_TOKEN=cf_secret_tok$' /tmp/srv/traefik_custom/.env
assert_ok "Custom traefik .env has chmod 600" test "$(stat -c '%a' /tmp/srv/traefik_custom/.env)" = "600"
assert_grep "Custom traefik.yml writes email in static config" 'email: "ops@myvps\.dev"' /tmp/srv/traefik_custom/conf/traefik.yml
assert_grep "Custom traefik.yml configures cloudflare dnsChallenge" 'provider: cloudflare' /tmp/srv/traefik_custom/conf/traefik.yml
assert_not_grep "Custom traefik compose omits conflicting CLI acme.email" '--certificatesresolvers\.letsencrypt\.acme\.email' /tmp/srv/traefik_custom/docker-compose.yml

# Test Case C6b2: Interactive Custom Domain + Hostinger DNS-01 + Automatic Hostinger A Record Provisioning
rm -rf /tmp/srv/traefik_hst /tmp/test_hst_master.env /tmp/mock_dns_api
mkdir -p /tmp/mock_dns_api
cat > /tmp/mock_dns_api/hst_zone.json <<'EOF'
[
  {"name": "@", "type": "A", "ttl": 14400, "records": [{"content": "203.0.113.10", "is_disabled": false}]},
  {"name": "traefik", "type": "A", "ttl": 300, "records": [{"content": "100.80.90.100", "is_disabled": false}]}
]
EOF
cat > /tmp/mock_dns_api/curl <<'EOF'
#!/usr/bin/env bash
echo "ARGV: $*" >> /tmp/mock_dns_api/curl_calls.log
method="GET"
out_file=""
data_file=""
cfg_file=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -o) out_file="$2"; shift 2 ;;
    -K) cfg_file="$2"; shift 2 ;;
    --data-binary) data_file="${2#@}"; shift 2 ;;
    -w) shift 2 ;;
    --max-time) shift 2 ;;
    -sS) shift ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ -n "$cfg_file" && -f "$cfg_file" ]]; then
  cat "$cfg_file" >> /tmp/mock_dns_api/curl_headers.log
fi
echo "${method} ${url}" >> /tmp/mock_dns_api/requests.log
if [[ "$url" == *"hostinger"* ]]; then
  if [[ "$method" == "GET" ]]; then
    cp /tmp/mock_dns_api/hst_zone.json "$out_file"
  elif [[ "$method" == "POST" && "$url" == *"/validate" ]]; then
    cp "$data_file" /tmp/mock_dns_api/hst_validated.json
    printf '{"message":"ok"}' > "$out_file"
  elif [[ "$method" == "PUT" ]]; then
    cp "$data_file" /tmp/mock_dns_api/hst_put.json
    printf '{"message":"updated"}' > "$out_file"
  fi
  printf '200'
  exit 0
elif [[ "$url" == *"cloudflare"* ]]; then
  if [[ "$url" == *"/zones?name="* ]]; then
    printf '{"success":true,"result":[{"id":"zone_cf_123"}]}' > "$out_file"
  elif [[ "$method" == "GET" && "$url" == *"type=A&name=traefik."* ]]; then
    printf '{"success":true,"result":[{"id":"rec_tr","content":"100.80.90.100","proxied":false}]}' > "$out_file"
  elif [[ "$method" == "GET" && "$url" == *"type=A&name=pihole."* ]]; then
    printf '{"success":true,"result":[{"id":"rec_pi","content":"100.80.90.99","proxied":true}]}' > "$out_file"
  elif [[ "$method" == "GET" ]]; then
    printf '{"success":true,"result":[]}' > "$out_file"
  elif [[ "$method" == "PUT" ]]; then
    cp "$data_file" /tmp/mock_dns_api/cf_put.json
    printf '{"success":true,"result":{"id":"rec_pi"}}' > "$out_file"
  elif [[ "$method" == "POST" ]]; then
    cp "$data_file" /tmp/mock_dns_api/cf_post.json
    cat "$data_file" >> /tmp/mock_dns_api/cf_posts.jsonl
    printf '\n' >> /tmp/mock_dns_api/cf_posts.jsonl
    printf '{"success":true,"result":{"id":"rec_wm"}}' > "$out_file"
  fi
  printf '200'
  exit 0
fi
printf '404'
exit 0
EOF
chmod +x /tmp/mock_dns_api/curl

OUT_C6B2="/tmp/out_c6b2.log"
PATH="/tmp/mock_dns_api:${MOCK_DOCKER}:${PATH}" \
TAILSCALE_IP=100.80.90.100 \
ENV_FILE=/tmp/test_hst_master.env \
TRAEFIK_DIR=/tmp/srv/traefik_hst \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_hst/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
  bash -c 'printf "y\n2\nlucas7x.cloud\n2\nadmin@lucas7x.cloud\nhst_secret_token_999\ny\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_C6B2" 2>&1
assert_ok "Hostinger DNS-01 + auto A records interactive setup exits 0" test "$?" -eq 0
assert_grep "Hostinger persists TRAEFIK_DNS_PROVIDER=hostinger" '^TRAEFIK_DNS_PROVIDER=hostinger$' /tmp/test_hst_master.env
assert_grep "Hostinger persists HOSTINGER_API_TOKEN in traefik .env" '^HOSTINGER_API_TOKEN=hst_secret_token_999$' /tmp/srv/traefik_hst/.env
assert_grep "Hostinger traefik.yml sets provider: hostinger" 'provider: hostinger' /tmp/srv/traefik_hst/conf/traefik.yml
assert_not_grep "API token is NOT leaked on curl CLI argv" 'hst_secret_token_999' /tmp/mock_dns_api/curl_calls.log
assert_ok "Hostinger PUT updates only drifted/missing pihole & windmill (skips traefik & untouched @)" python3 - <<'PY'
import json
with open("/tmp/mock_dns_api/hst_put.json") as f:
    d = json.load(f)
assert d["overwrite"] is True
names = [item["name"] for item in d["zone"]]
assert names == ["pihole", "windmill", "prometheus", "postgres"], f"Unexpected Hostinger zone names: {names}"
for item in d["zone"]:
    assert item["type"] == "A"
    assert item["records"] == [{"content": "100.80.90.100"}]
PY

# Re-run --only dns-records idempotently -> skips API calls via state stamp
: > /tmp/mock_dns_api/requests.log
PATH="/tmp/mock_dns_api:${PATH}" \
TAILSCALE_IP=100.80.90.100 \
ENV_FILE=/tmp/test_hst_master.env \
TRAEFIK_DIR=/tmp/srv/traefik_hst \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_hst/.env \
  /work/vps/install.sh --phase 2 --only dns-records --non-interactive >/tmp/out_c6b2_re.log 2>&1
assert_grep "dns-records re-run logs [OK] and skips API" '\[OK\] Tailscale DNS A records on Hostinger .* — already configured\.' /tmp/out_c6b2_re.log
assert_ok "dns-records idempotent re-run made zero HTTP requests" test ! -s /tmp/mock_dns_api/requests.log

# Test Case C6b3: Standalone Cloudflare --only dns-records (skips matching traefik, PUTs stale/proxied pihole, POSTs missing windmill)
: > /tmp/mock_dns_api/cf_posts.jsonl
PATH="/tmp/mock_dns_api:${PATH}" \
TAILSCALE_IP=100.80.90.100 \
ENABLE_DNS_AUTO_RECORDS=yes \
ENV_FILE=/tmp/test_custom_master.env \
TRAEFIK_DIR=/tmp/srv/traefik_custom \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_custom/.env \
  /work/vps/install.sh --phase 2 --only dns-records --non-interactive >/tmp/out_c6b3.log 2>&1
assert_ok "Cloudflare standalone --only dns-records exits 0" test "$?" -eq 0
assert_ok "Cloudflare PUT & POST enforce proxied:false and Tailscale IP" python3 - <<'PY'
import json
with open("/tmp/mock_dns_api/cf_put.json") as f:
    put_d = json.load(f)
with open("/tmp/mock_dns_api/cf_posts.jsonl") as f:
    posts = [json.loads(line) for line in f if line.strip()]
assert put_d["name"] == "pihole.myvps.dev" and put_d["content"] == "100.80.90.100" and put_d["proxied"] is False
post_names = {p["name"] for p in posts}
assert post_names == {"windmill.myvps.dev", "prometheus.myvps.dev", "postgres.myvps.dev"}, f"Unexpected Cloudflare POSTs: {post_names}"
for post_d in posts:
    assert post_d["content"] == "100.80.90.100" and post_d["proxied"] is False
PY

# Test Case C6c: Interactive Tailscale MagicDNS + Native Tailscale TLS + downstream Pi-hole/Windmill
rm -rf /tmp/srv/traefik_ts /tmp/test_ts_srv /tmp/mock_ts_dns_bin
mkdir -p /tmp/mock_ts_dns_bin
cat > /tmp/mock_ts_dns_bin/tailscale <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  ip) echo "100.80.90.100" ;;
  status)
    echo '{"Self":{"DNSName":"hostinger-7f.tail12345.ts.net."},"Peer":{"p1":{"DNSName":"other.tail12345.ts.net."}}}'
    ;;
esac
EOF
chmod +x /tmp/mock_ts_dns_bin/tailscale

OUT_C6C="/tmp/out_c6c.log"
rm -rf /tmp/test_c6c_systemd
PATH="/tmp/mock_ts_dns_bin:${MOCK_DOCKER}:${PATH}" \
SRV_ROOT=/tmp/test_ts_srv \
ENV_FILE=/tmp/test_ts_srv/infra/.env \
TRAEFIK_DIR=/tmp/srv/traefik_ts \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_ts/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
SYSTEMD_UNIT_DIR=/tmp/test_c6c_systemd \
  bash -c 'printf "y\n\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_C6C" 2>&1
assert_ok "Tailscale MagicDNS interactive setup exits 0" test "$?" -eq 0
assert_grep "Tailscale mode strips trailing dot for BASE_DOMAIN" '^BASE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_ts_srv/infra/.env
assert_grep "Tailscale mode sets TRAEFIK_ACME_MODE=tailscale" '^TRAEFIK_ACME_MODE=tailscale$' /tmp/test_ts_srv/infra/.env
assert_grep "Tailscale mode sets TRAEFIK_CERT_RESOLVER=tailscale" '^TRAEFIK_CERT_RESOLVER=tailscale$' /tmp/test_ts_srv/infra/.env
assert_grep "Tailscale traefik.yml defines tailscale certResolver" 'tailscale: \{\}' /tmp/srv/traefik_ts/conf/traefik.yml
assert_grep "Tailscale traefik.yml defines pihole :8443 entrypoint" 'address: ":8443"' /tmp/srv/traefik_ts/conf/traefik.yml
assert_grep "Tailscale traefik.yml defines traefik-ui :8444 entrypoint" 'address: ":8444"' /tmp/srv/traefik_ts/conf/traefik.yml
assert_grep "Tailscale traefik.yml defines prometheus :8445 entrypoint" 'address: ":8445"' /tmp/srv/traefik_ts/conf/traefik.yml
assert_not_grep "Tailscale traefik.yml removes unused openbot entrypoint" '^[[:space:]]*openbot:' /tmp/srv/traefik_ts/conf/traefik.yml
assert_grep "Tailscale traefik compose mounts /var/run/tailscale:ro" '/var/run/tailscale:/var/run/tailscale:ro' /tmp/srv/traefik_ts/docker-compose.yml
assert_grep "Tailscale traefik compose runs as non-root UID:GID 65532:65532" 'user: "65532:65532"' /tmp/srv/traefik_ts/docker-compose.yml
assert_grep "Tailscale traefik compose drops all capabilities" 'cap_drop:' /tmp/srv/traefik_ts/docker-compose.yml
assert_grep "Tailscale traefik compose lowers ip_unprivileged_port_start=80" 'net\.ipv4\.ip_unprivileged_port_start=80' /tmp/srv/traefik_ts/docker-compose.yml
assert_ok "Tailscale traefik acme.json is chmod 600 and owned by UID 65532" bash -c '
  test "$(stat -c "%a %u %g" /tmp/srv/traefik_ts/acme/acme.json)" = "600 65532 65532"
'
assert_grep "Tailscale mode deploys TS_PERMIT_CERT_UID=65532 drop-in" 'Environment="TS_PERMIT_CERT_UID=65532"' /tmp/test_c6c_systemd/tailscaled.service.d/10-vps-onboard-cert-uid.conf
assert_grep "Tailscale traefik compose binds \${TAILSCALE_IP}:8443:8443" '\$\{TAILSCALE_IP\}:8443:8443' /tmp/srv/traefik_ts/docker-compose.yml
assert_grep "Tailscale traefik compose binds \${TAILSCALE_IP}:8445:8445" '\$\{TAILSCALE_IP\}:8445:8445' /tmp/srv/traefik_ts/docker-compose.yml

PATH="/tmp/mock_ts_dns_bin:${PATH}" \
SRV_ROOT=/tmp/test_ts_srv \
ENV_FILE=/tmp/test_ts_srv/infra/.env \
ENABLE_PIHOLE=yes \
ENABLE_PROMETHEUS=yes \
PROMETHEUS_REMOTE_WRITE_ENABLED=no \
ENABLE_WINDMILL=yes \
  /work/vps/install.sh --phase 3,4 --only pihole,prometheus,windmill --non-interactive >/tmp/out_c6c_p34.log 2>&1
assert_ok "Downstream Pi-hole, Prometheus & Windmill under Tailscale MagicDNS exit 0" test "$?" -eq 0
assert_grep "Pi-hole .env uses Tailscale MagicDNS domain" '^PIHOLE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_ts_srv/infra/pihole/.env
assert_grep "Pi-hole .env uses tailscale certResolver" '^TRAEFIK_CERT_RESOLVER=tailscale$' /tmp/test_ts_srv/infra/pihole/.env
assert_grep "Pi-hole .env uses pihole entrypoint" '^PIHOLE_TRAEFIK_ENTRYPOINT=pihole$' /tmp/test_ts_srv/infra/pihole/.env
assert_grep "Prometheus .env uses Tailscale MagicDNS domain" '^PROMETHEUS_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_ts_srv/infra/prometheus/.env
assert_grep "Prometheus .env uses tailscale certResolver" '^TRAEFIK_CERT_RESOLVER=tailscale$' /tmp/test_ts_srv/infra/prometheus/.env
assert_grep "Prometheus .env uses prometheus entrypoint" '^PROMETHEUS_TRAEFIK_ENTRYPOINT=prometheus$' /tmp/test_ts_srv/infra/prometheus/.env
assert_grep "Windmill .env uses Tailscale MagicDNS domain" '^WINDMILL_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_ts_srv/windmill/.env
assert_grep "Windmill .env uses tailscale certResolver" '^TRAEFIK_CERT_RESOLVER=tailscale$' /tmp/test_ts_srv/windmill/.env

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
assert_ok "install.sh --phase 1 runs all 9 blocks in exact order" bash -c '
  f="'"$OUT_D_P1"'"
  l1="$(grep -n "Phase 1 Block 1: System APT Update & Upgrade" "$f" | head -n1 | cut -d: -f1)"
  l2="$(grep -n "Phase 1 Block 2: Unattended Security Upgrades" "$f" | head -n1 | cut -d: -f1)"
  l3="$(grep -n "Phase 1 Block 3: Hostname Configuration" "$f" | head -n1 | cut -d: -f1)"
  l4="$(grep -n "Phase 1 Block 4: Timezone & NTP" "$f" | head -n1 | cut -d: -f1)"
  l5="$(grep -n "Phase 1 Block 5: Swap Configuration" "$f" | head -n1 | cut -d: -f1)"
  l6="$(grep -n "Phase 1 Block 6: Disk Isolation" "$f" | head -n1 | cut -d: -f1)"
  l7="$(grep -n "Phase 1 Block 7: Admin User, SSH Keys & Hardening" "$f" | head -n1 | cut -d: -f1)"
  l8="$(grep -n "Phase 1 Block 8: Tailscale" "$f" | head -n1 | cut -d: -f1)"
  l9="$(grep -n "Phase 1 Block 9: Fail2ban SSH Jail" "$f" | head -n1 | cut -d: -f1)"
  test -n "$l1" && test -n "$l9" && (( l1 < l2 && l2 < l3 && l3 < l4 && l4 < l5 && l5 < l6 && l6 < l7 && l7 < l8 && l8 < l9 ))
'
OUT_D_P1_ONLY="/tmp/out_d_p1_only.log"
/work/vps/install.sh --phase 1 --only hostname --dry-run >"$OUT_D_P1_ONLY" 2>&1
assert_ok "install.sh --phase 1 --only hostname --dry-run exits 0" test "$?" -eq 0
assert_grep "install.sh --phase 1 --only hostname runs Block 3" 'Phase 1 Block 3: Hostname Configuration' "$OUT_D_P1_ONLY"
assert_not_grep "install.sh --phase 1 --only hostname skips Block 1" 'Phase 1 Block 1: System APT Update & Upgrade' "$OUT_D_P1_ONLY"

OUT_D_P2="/tmp/out_d_p2.log"
/work/vps/install.sh --phase 2 --dry-run >"$OUT_D_P2" 2>&1
assert_ok "install.sh --phase 2 --dry-run exits 0" test "$?" -eq 0
assert_grep "install.sh --phase 2 runs PHASE 2" 'PHASE 2:' "$OUT_D_P2"
assert_not_grep "install.sh --phase 2 skips PHASE 1" 'PHASE 1:' "$OUT_D_P2"

OUT_D_NONINT="/tmp/out_d_nonint.log"
/work/vps/install.sh --phase 2 --non-interactive >"$OUT_D_NONINT" 2>&1
assert_ok "install.sh --phase 2 --non-interactive exits 0" test "$?" -eq 0

assert_grep "install.sh --list shows phase1..phase6" 'phase6' "$OUT_D_LIST"
OUT_D_P3="/tmp/out_d_p3.log"
/work/vps/install.sh --phase 3 --dry-run >"$OUT_D_P3" 2>&1
assert_ok "install.sh --phase 3 --dry-run exits 0" test "$?" -eq 0
assert_grep "install.sh --phase 3 runs PHASE 3" 'PHASE 3:' "$OUT_D_P3"
assert_not_grep "install.sh --phase 3 skips PHASE 4" 'PHASE 4:' "$OUT_D_P3"

# ---------------------------------------------------------------------------
# Suite E: Section 7.1 — Safe .env Parser, Auto-Provisioning & Prompt Overrides
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite E: Section 7.1 (.env Parser & Prompt Overrides) ==="
rm -f /tmp/test_malicious.env /tmp/pwned_marker /tmp/test_gen.env
cat > /tmp/test_malicious.env <<'EOF'
# Comment line
VALID_SIMPLE=hello_world
VALID_COMMENT=val123 # inline comment should be stripped
QUOTED_HASH="abc#def" # trailing comment
SINGLE_QUOTED='keep spaces # and hash'
ONCALENDAR_VAL=*-*-* 03:30:00
INJECT_CMD=$(touch /tmp/pwned_marker)
123_INVALID_KEY=should_ignore
BAD-KEY=should_ignore
CALLER_WINS=from_file
EOF

assert_ok "Safe .env parser does not execute command substitution & respects caller env" bash -c '
  source /work/vps/lib/common.sh
  export CALLER_WINS="from_caller"
  load_env_file /tmp/test_malicious.env
  test ! -f /tmp/pwned_marker &&
  test "$VALID_SIMPLE" = "hello_world" &&
  test "$VALID_COMMENT" = "val123" &&
  test "$QUOTED_HASH" = "abc#def" &&
  test "$SINGLE_QUOTED" = "keep spaces # and hash" &&
  test "$ONCALENDAR_VAL" = "*-*-* 03:30:00" &&
  test "$CALLER_WINS" = "from_caller" &&
  test "${INJECT_CMD}" = "\$(touch /tmp/pwned_marker)" &&
  test -z "${BAD-}"
'

# Auto-provisioning CHANGE_ME_* replacement + idempotent missing-key append
assert_ok "ensure_env_file replaces CHANGE_ME_* and appends missing keys idempotently" bash -c '
  source /work/vps/lib/common.sh
  DRY_RUN=0
  ensure_env_file /tmp/test_gen.env
  test "$(stat -c "%a" /tmp/test_gen.env)" = "600" &&
  ! grep -q "CHANGE_ME_" /tmp/test_gen.env &&
  sed -i "/^R2_BUCKET=/d" /tmp/test_gen.env &&
  ensure_env_file /tmp/test_gen.env &&
  grep -q "^R2_BUCKET=vps-onboard-backups" /tmp/test_gen.env
'

# Test Case 1.2: Prompt overrides in --non-interactive mode
assert_ok "prompt_yn_or_env handles yes/no/ask overrides in non-interactive mode" bash -c '
  source /work/vps/lib/common.sh
  NON_INTERACTIVE=1
  ENABLE_ADMIN_USER=yes
  LOCK_ROOT_SSH=no
  ENABLE_FAIL2BAN=ask
  prompt_yn_or_env ENABLE_ADMIN_USER "q1" >/dev/null &&
  ! prompt_yn_or_env LOCK_ROOT_SSH "q2" >/dev/null &&
  ! prompt_yn_or_env ENABLE_FAIL2BAN "q3" >/dev/null
'

# Test Case 1.3: Interactive retry-on-failure (retries on y, succeeds on 2nd attempt; never loops in non-interactive)
assert_ok "run_with_retry retries interactively and succeeds on 2nd attempt" bash -c '
  source /work/vps/lib/common.sh
  FORCE_INTERACTIVE=1
  DRY_RUN=0
  attempts=0
  flaky_fn() {
    attempts=$((attempts + 1))
    test "$attempts" -ge 2
  }
  run_with_retry "Flaky step" flaky_fn <<< "y" >/dev/null 2>&1 &&
  test "$attempts" -eq 2
'
assert_ok "run_with_retry does not retry in --non-interactive mode" bash -c '
  source /work/vps/lib/common.sh
  NON_INTERACTIVE=1
  FORCE_INTERACTIVE=0
  DRY_RUN=0
  attempts=0
  always_fail() {
    attempts=$((attempts + 1))
    return 1
  }
  ! run_with_retry "Fail step" always_fail >/dev/null 2>&1 &&
  test "$attempts" -eq 1
'

# Test Case 1.4: .env load ordering — .env overrides module defaults while caller env wins
rm -f /tmp/test_order.env
cat > /tmp/test_order.env <<'EOF'
TRAEFIK_DIR=/tmp/env_override_traefik
VPS_RECONFIG_KEEP_ARCHIVES=7
VPS_KEEP_INLINE_BACKUPS=4
EOF
chmod 600 /tmp/test_order.env
assert_ok "install.sh caller env wins over .env which wins over module defaults" bash -c '
  env -u TRAEFIK_ENV_FILE TRAEFIK_DIR=/tmp/caller_wins_traefik ENV_FILE=/tmp/test_order.env \
    /work/vps/install.sh --phase 2 --only traefik-hardening --dry-run 2>&1 \
    | grep -Fq "/tmp/caller_wins_traefik"
'
assert_ok "install.sh --dry-run uses TRAEFIK_DIR from .env when unset in caller" bash -c '
  env -u TRAEFIK_DIR -u TRAEFIK_ENV_FILE -u VPS_RECONFIG_KEEP_ARCHIVES -u VPS_KEEP_INLINE_BACKUPS \
    ENV_FILE=/tmp/test_order.env /work/vps/install.sh --phase 2 --only traefik-hardening --dry-run 2>&1 \
    | grep -Fq "/tmp/env_override_traefik"
'
assert_ok "cleanup.sh lazy retention defaults honor .env loaded after source" bash -c '
  rm -rf /tmp/test_order_arch /tmp/test_order_inline
  mkdir -p /tmp/test_order_arch/s /tmp/test_order_inline
  unset TRAEFIK_DIR TRAEFIK_ENV_FILE VPS_RECONFIG_KEEP_ARCHIVES VPS_KEEP_INLINE_BACKUPS
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  load_env_file /tmp/test_order.env
  test "$TRAEFIK_DIR" = "/tmp/env_override_traefik" &&
  test "$VPS_RECONFIG_KEEP_ARCHIVES" = "7" &&
  test "$VPS_KEEP_INLINE_BACKUPS" = "4" &&
  touch /tmp/test_order_inline/f &&
  for i in 1 2 3 4 5; do touch "/tmp/test_order_inline/f.bak.2026010100000${i}-001"; done &&
  prune_inline_backups /tmp/test_order_inline/f >/dev/null &&
  test "$(ls /tmp/test_order_inline/f.bak.* | wc -l)" -eq 4
'

# ---------------------------------------------------------------------------
# Suite F: Section 7.2 — Timezone & OS Fallback Verification
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite F: Section 7.2 (Timezone & OS Fallback) ==="
OUT_F1="/tmp/out_f1.log"
rm -f /tmp/tz_test.env
cp /work/vps/.env.example /tmp/tz_test.env
chmod 600 /tmp/tz_test.env
VPS_TIMEZONE=America/Sao_Paulo ENV_FILE=/tmp/tz_test.env \
  /work/vps/install.sh --phase 1 --only timezone --non-interactive >"$OUT_F1" 2>&1
assert_ok "Timezone explicit America/Sao_Paulo exits 0" test "$?" -eq 0
assert_grep "/etc/timezone set to America/Sao_Paulo" '^America/Sao_Paulo$' /etc/timezone
assert_ok "/etc/localtime points to America/Sao_Paulo" bash -c 'readlink -f /etc/localtime | grep -q "America/Sao_Paulo$"'

# Empty VPS_TIMEZONE in .env auto-detects OS timezone and exports it out of subshell (does NOT revert to UTC)
sed -i 's/^VPS_TIMEZONE=.*/VPS_TIMEZONE=/' /tmp/tz_test.env
OUT_F2="/tmp/out_f2.log"
env -u VPS_TIMEZONE ENV_FILE=/tmp/tz_test.env \
  /work/vps/install.sh --phase 1 --only timezone --non-interactive >"$OUT_F2" 2>&1
assert_ok "Empty VPS_TIMEZONE re-run exits 0" test "$?" -eq 0
assert_grep "Empty VPS_TIMEZONE resolves & keeps America/Sao_Paulo idempotently" '\[OK\] Timezone \(America/Sao_Paulo\) & NTP — already configured\.' "$OUT_F2"
assert_grep "/etc/timezone remains America/Sao_Paulo" '^America/Sao_Paulo$' /etc/timezone

# Symlink alias idempotency (UTC -> /usr/share/zoneinfo/Etc/UTC) + traversal guard
VPS_TIMEZONE=UTC ENV_FILE=/tmp/tz_test.env \
  /work/vps/install.sh --phase 1 --only timezone --non-interactive >/tmp/out_f3_set.log 2>&1
assert_ok "Timezone UTC apply exits 0" test "$?" -eq 0
OUT_F3_RE="/tmp/out_f3_re.log"
VPS_TIMEZONE=UTC ENV_FILE=/tmp/tz_test.env \
  /work/vps/install.sh --phase 1 --only timezone --non-interactive >"$OUT_F3_RE" 2>&1
assert_grep "Timezone UTC alias re-run reports [OK] idempotently" '\[OK\] Timezone \(UTC\) & NTP — already configured\.' "$OUT_F3_RE"
assert_ok "Invalid traversal timezone rejected cleanly" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase1/04_timezone_ntp.sh
  VPS_TIMEZONE="../../etc/passwd"
  ! timezone_ntp_apply >/dev/null 2>&1
'
# Restore America/Sao_Paulo for downstream suites (K1b reconfigures back to UTC)
VPS_TIMEZONE=America/Sao_Paulo ENV_FILE=/tmp/tz_test.env \
  /work/vps/install.sh --phase 1 --only timezone --non-interactive >/dev/null 2>&1

# Fallback logic when VPS_TIMEZONE is unset
assert_ok "resolve_vps_timezone reads /etc/timezone then falls back to UTC" bash -c '
  source /work/vps/lib/common.sh
  unset VPS_TIMEZONE
  printf "Europe/Berlin\n" > /tmp/mock_etc_tz
  TIMEZONE_FILE=/tmp/mock_etc_tz LOCALTIME_FILE=/tmp/missing_localtime DRY_RUN=1
  tz1="$(resolve_vps_timezone /tmp/nonexistent.env)"
  unset VPS_TIMEZONE
  TIMEZONE_FILE=/tmp/missing_etc_tz
  tz2="$(resolve_vps_timezone /tmp/nonexistent.env)"
  test "$tz1" = "Europe/Berlin" && test "$tz2" = "UTC"
'

# ---------------------------------------------------------------------------
# Suite G: Section 7.3 — Phase 1 Host Hardening Verification
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite G: Section 7.3 (Phase 1 Host Hardening) ==="
# Test Case 3.2 (Guard A): refuse PermitRootLogin no when admin user has no authorized_keys
userdel -r deploy >/dev/null 2>&1 || true
rm -f /etc/sudoers.d/90-vps-onboard-deploy /etc/ssh/sshd_config.d/01-vps-onboard-root.conf /etc/ssh/sshd_config.d/99-vps-onboard-root.conf
rm -f /root/.ssh/authorized_keys
OUT_G_GUARD="/tmp/out_g_guard.log"
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy LOCK_ROOT_SSH=yes GITHUB_USER="" \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >"$OUT_G_GUARD" 2>&1
assert_ok "Admin user deploy created" id -u deploy >/dev/null 2>&1
assert_ok "Admin user deploy in sudo group and NOT in docker group by default" bash -c 'id -nG deploy | grep -qw sudo && ! id -nG deploy | grep -qw docker'
assert_ok "Sudoers drop-in created with chmod 440" test "$(stat -c '%a' /etc/sudoers.d/90-vps-onboard-deploy)" = "440"
assert_not_grep "Sudoers drop-in has no NOPASSWD by default" 'NOPASSWD' /etc/sudoers.d/90-vps-onboard-deploy
assert_grep "Root SSH lock refused without valid admin key" 'Refusing to lock root SSH' "$OUT_G_GUARD"
assert_ok "01-vps-onboard-root.conf was NOT created when keys empty" test ! -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf

# Test Case 3.2 (Guard B): with valid key but NO sudo password (and ADMIN_SUDO_NOPASSWD=false), refuse root lock
mkdir -p /home/deploy/.ssh && chmod 700 /home/deploy/.ssh
cat /tmp/test_id_ed25519_3.pub > /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys
chown -R deploy:deploy /home/deploy/.ssh
OUT_G_NOPW="/tmp/out_g_nopw.log"
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy LOCK_ROOT_SSH=yes \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >"$OUT_G_NOPW" 2>&1
assert_grep "Root SSH lock refused when admin user has no sudo password" 'requires a sudo password .* has no password set yet' "$OUT_G_NOPW"
assert_ok "01-vps-onboard-root.conf NOT created without usable sudo password" test ! -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf

# Test Case 3.2 (Success): with valid key AND sudo password (via ADMIN_PASSWORD_HASH), root SSH lock succeeds
DEPLOY_PW_HASH="$(openssl passwd -6 'StrongSudoPass123!')"
userdel -r deploy >/dev/null 2>&1 || true
rm -f /etc/sudoers.d/90-vps-onboard-deploy
OUT_G_PW_SETUP="/tmp/out_g_pw_setup.log"
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy ADMIN_PASSWORD_HASH="$DEPLOY_PW_HASH" LOCK_ROOT_SSH=no GITHUB_USER="" \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >"$OUT_G_PW_SETUP" 2>&1
assert_ok "ADMIN_PASSWORD_HASH sets usable sudo password" bash -c 'test "$(passwd -S deploy | awk "{print \$2}")" = "P"'
cat /tmp/test_id_ed25519_3.pub > /home/deploy/.ssh/authorized_keys
chmod 600 /home/deploy/.ssh/authorized_keys
chown -R deploy:deploy /home/deploy/.ssh
OUT_G_LOCK="/tmp/out_g_lock.log"
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy LOCK_ROOT_SSH=yes \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >"$OUT_G_LOCK" 2>&1
assert_ok "01-vps-onboard-root.conf created" test -f /etc/ssh/sshd_config.d/01-vps-onboard-root.conf
assert_ok "sshd -t passes after root lock" sshd -t
assert_ok "sshd -T reports permitrootlogin no" bash -c "sshd -T | grep -qx 'permitrootlogin no'"

# Test Case 3.2 (Guard C): non-sudo user with password is rejected by _admin_user_can_sudo
assert_ok "_admin_user_can_sudo rejects passworded user without sudo grant" bash -c '
  userdel -r nosudouser >/dev/null 2>&1 || true
  useradd -m -s /bin/bash nosudouser &&
  printf "nosudouser:%s\n" "StrongPass123!" | chpasswd &&
  source /work/vps/lib/common.sh &&
  source /work/vps/lib/cleanup.sh &&
  source /work/vps/phases/phase1/07_ssh.sh &&
  ! _admin_user_can_sudo nosudouser
  rc=$?
  userdel -r nosudouser >/dev/null 2>&1 || true
  exit "$rc"
'

# Test Case 3.2 (Opt-in & downgrade): ADMIN_SUDO_NOPASSWD=true + ADMIN_DOCKER_GROUP=true works when opted in, and resets cleanly
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy ADMIN_SUDO_NOPASSWD=true ADMIN_DOCKER_GROUP=true LOCK_ROOT_SSH=no \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >/tmp/out_g_optin.log 2>&1
assert_ok "Opt-in ADMIN_DOCKER_GROUP=true adds deploy to docker group" bash -c 'id -nG deploy | grep -qw docker'
assert_grep "Opt-in ADMIN_SUDO_NOPASSWD=true writes NOPASSWD:ALL" 'NOPASSWD:ALL' /etc/sudoers.d/90-vps-onboard-deploy
ENABLE_ADMIN_USER=yes ADMIN_USER=deploy ADMIN_SUDO_NOPASSWD=false ADMIN_DOCKER_GROUP=false LOCK_ROOT_SSH=no \
  /work/vps/install.sh --phase 1 --only admin-user --non-interactive >/tmp/out_g_optout.log 2>&1
assert_ok "Resetting ADMIN_DOCKER_GROUP=false removes deploy from docker group" bash -c '! id -nG deploy | grep -qw docker'
assert_not_grep "Resetting ADMIN_SUDO_NOPASSWD=false removes NOPASSWD" 'NOPASSWD' /etc/sudoers.d/90-vps-onboard-deploy

# Test Case 3.2b: System APT update & upgrade (mocked apt-get + stamp idempotency)
MOCK_APT="/tmp/mock_apt_bin"
rm -rf "$MOCK_APT" /tmp/test_apt_stamp /tmp/mock_apt.log
mkdir -p "$MOCK_APT"
cat > "${MOCK_APT}/apt-get" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> /tmp/mock_apt.log
if [[ "$*" == *"-s upgrade"* ]]; then
  echo "0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded."
fi
exit 0
EOF
chmod +x "${MOCK_APT}/apt-get"
OUT_G_APT="/tmp/out_g_apt.log"
PATH="${MOCK_APT}:${PATH}" ENABLE_APT_UPGRADE=yes APT_UPGRADE_STAMP=/tmp/test_apt_stamp \
  /work/vps/install.sh --phase 1 --only apt-upgrade --non-interactive >"$OUT_G_APT" 2>&1
assert_ok "apt-upgrade exits 0" test "$?" -eq 0
assert_ok "apt-upgrade creates stamp file" test -f /tmp/test_apt_stamp
assert_grep "apt-upgrade ran apt-get update" '^update ' /tmp/mock_apt.log
assert_grep "apt-upgrade ran apt-get upgrade" '^upgrade ' /tmp/mock_apt.log
OUT_G_APT_RE="/tmp/out_g_apt_re.log"
PATH="${MOCK_APT}:${PATH}" ENABLE_APT_UPGRADE=yes APT_UPGRADE_STAMP=/tmp/test_apt_stamp \
  /work/vps/install.sh --phase 1 --only apt-upgrade --non-interactive >"$OUT_G_APT_RE" 2>&1
assert_grep "apt-upgrade re-run logs [OK] and skips" '\[OK\] System APT update & upgrade — already configured\.' "$OUT_G_APT_RE"

# Test Case 3.3: Debian 13 unattended-upgrades
OUT_G_UU="/tmp/out_g_uu.log"
ENABLE_UNATTENDED_UPGRADES=yes UNATTENDED_AUTO_REBOOT=false \
  /work/vps/install.sh --phase 1 --only unattended-upgrades --non-interactive >"$OUT_G_UU" 2>&1
assert_ok "unattended-upgrades package installed" dpkg -s unattended-upgrades >/dev/null 2>&1
assert_grep "52vps-onboard-security uses distro_codename-security" 'codename=\$\{distro_codename\}-security' /etc/apt/apt.conf.d/52vps-onboard-security

# Test Case 3.4: Fail2ban configuration
OUT_G_F2B="/tmp/out_g_f2b.log"
ENABLE_FAIL2BAN=yes \
  /work/vps/install.sh --phase 1 --only fail2ban --non-interactive >"$OUT_G_F2B" 2>&1
assert_grep "sshd.local sets backend = systemd" '^backend = systemd$' /etc/fail2ban/jail.d/sshd.local
assert_grep "sshd.local whitelists Tailscale CGNAT" '100\.64\.0\.0/10' /etc/fail2ban/jail.d/sshd.local
assert_ok "fail2ban-client -t passes cleanly" fail2ban-client -t
assert_ok "fail2ban_check detects SSH_PORT drift and fail2ban_apply reloads active service" bash -c '
  rm -rf /tmp/mock_f2b_sys
  mkdir -p /tmp/mock_f2b_sys
  : > /tmp/mock_f2b_sys/calls.log
  cat > /tmp/mock_f2b_sys/systemctl <<'\''EOF'\''
#!/usr/bin/env bash
printf "%s\n" "$*" >> /tmp/mock_f2b_sys/calls.log
if [[ "${1:-}" == "is-active" ]]; then
  exit 0
fi
exit 0
EOF
  chmod +x /tmp/mock_f2b_sys/systemctl
  export PATH="/tmp/mock_f2b_sys:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase1/09_fail2ban.sh
  has_systemd() { return 0; }
  SSH_PORT=2222
  ! fail2ban_check &&
  fail2ban_apply >/dev/null 2>&1 &&
  grep -qx "port = 2222" /etc/fail2ban/jail.d/sshd.local &&
  fail2ban_check &&
  grep -qx "reload fail2ban" /tmp/mock_f2b_sys/calls.log
'
# Restore default SSH_PORT=22 in sshd.local for clean state
SSH_PORT=22 ENABLE_FAIL2BAN=yes /work/vps/install.sh --phase 1 --only fail2ban --non-interactive >/dev/null 2>&1

# Test Case 3.5: Hostname configuration, interactive retry on invalid name, /etc/hosts sync & idempotent re-run
rm -f /tmp/test_hostname /tmp/test_hosts /tmp/test_host.env
printf 'srv-old\n' > /tmp/test_hostname
printf '127.0.0.1 localhost\n127.0.1.1 srv-old\n' > /tmp/test_hosts
cp /work/vps/.env.example /tmp/test_host.env
chmod 600 /tmp/test_host.env
OUT_G_HOST="/tmp/out_g_host.log"
HOSTNAME_FILE=/tmp/test_hostname \
HOSTS_FILE=/tmp/test_hosts \
ENV_FILE=/tmp/test_host.env \
ENABLE_HOSTNAME=ask \
VPS_HOSTNAME="" \
  bash -c 'printf "y\nbad_host!\ny\nvps-prod-01\n" | /work/vps/install.sh --phase 1 --only hostname --force-interactive' >"$OUT_G_HOST" 2>&1
assert_ok "Hostname block exits 0 after interactive retry" test "$?" -eq 0
assert_grep "Invalid hostname rejected and retried" 'Invalid hostname' "$OUT_G_HOST"
assert_grep "/tmp/test_hostname updated to vps-prod-01" '^vps-prod-01$' /tmp/test_hostname
assert_grep "/tmp/test_hosts maps 127.0.1.1 to vps-prod-01" '^127\.0\.1\.1 vps-prod-01$' /tmp/test_hosts
assert_ok "/tmp/test_hosts has exactly 1 127.0.1.1 entry" test "$(grep -c '^127\.0\.1\.1' /tmp/test_hosts)" -eq 1
assert_grep "VPS_HOSTNAME persisted to .env" '^VPS_HOSTNAME=vps-prod-01$' /tmp/test_host.env
assert_ok "Hostname .env remains chmod 600" test "$(stat -c '%a' /tmp/test_host.env)" = "600"

OUT_G_HOST_RE="/tmp/out_g_host_re.log"
HOSTNAME_FILE=/tmp/test_hostname \
HOSTS_FILE=/tmp/test_hosts \
ENV_FILE=/tmp/test_host.env \
  /work/vps/install.sh --phase 1 --only hostname --non-interactive >"$OUT_G_HOST_RE" 2>&1
assert_grep "Hostname re-run logs [OK] and skips" '\[OK\] Host hostname \(vps-prod-01\) — already configured\.' "$OUT_G_HOST_RE"
assert_ok "/tmp/test_hosts still has exactly 1 127.0.1.1 entry" test "$(grep -c '^127\.0\.1\.1' /tmp/test_hosts)" -eq 1

# ---------------------------------------------------------------------------
# Suite H: Section 7.4 — Traefik Hardening & Compose Topology / Limits
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite H: Section 7.4 (Compose Topology & Resource Limits) ==="
rm -rf /tmp/test_srv
mkdir -p /tmp/test_srv/traefik/conf /tmp/test_srv/traefik/dynamic /tmp/test_srv/traefik/acme
cat > /tmp/test_srv/traefik/conf/traefik.yml <<'EOF'
# Base Traefik v3 static configuration (generated by Debian 13 VPS bootstrap)
certificatesResolvers:
  letsencrypt:
    acme:
      httpChallenge:
        entryPoint: web
EOF
cat > /tmp/test_srv/traefik/docker-compose.yml <<'EOF'
# Managed by VPS-Onboard — legacy Traefik Compose without socket-proxy
services:
  traefik:
    image: traefik:v3.6
    container_name: traefik
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - ./conf/traefik.yml:/etc/traefik/traefik.yml:ro
EOF
: > /tmp/test_srv/traefik/.env
chmod 600 /tmp/test_srv/traefik/.env

ENABLE_TRAEFIK_HARDENING=yes \
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
VPS_ARCHIVE_DIR=/tmp/test_srv/infra/.reconfig-archives \
TRAEFIK_DIR=/tmp/test_srv/traefik \
TRAEFIK_ENV_FILE=/tmp/test_srv/traefik/.env \
TRAEFIK_ACME_MODE=dns01 \
CF_DNS_API_TOKEN=test_cf_token \
  /work/vps/install.sh --phase 2 --only traefik-hardening --non-interactive >/tmp/out_h_th.log 2>&1
assert_grep "middlewares.yml defines tailscale-only" 'tailscale-only:' /tmp/test_srv/traefik/dynamic/middlewares.yml
assert_grep "middlewares.yml defines tailscale-only-tcp" 'tailscale-only-tcp:' /tmp/test_srv/traefik/dynamic/middlewares.yml
assert_grep "middlewares.yml defines sec-headers" 'sec-headers:' /tmp/test_srv/traefik/dynamic/middlewares.yml
assert_ok "dns01 archives traefik.yml under .reconfig-archives/traefik" bash -c 'ls /tmp/test_srv/infra/.reconfig-archives/traefik/traefik.yml.*.bak >/dev/null 2>&1'
assert_ok "hardening migration archives docker-compose.yml under .reconfig-archives/traefik" bash -c 'ls /tmp/test_srv/infra/.reconfig-archives/traefik/docker-compose.yml.*.bak >/dev/null 2>&1'
assert_ok "hardening migration leaves zero stray .bak files in /srv/traefik" bash -c 'test ! -f /tmp/test_srv/traefik/conf/traefik.yml.bak && test ! -f /tmp/test_srv/traefik/docker-compose.yml.bak'
assert_grep "dns01 injects cloudflare provider" 'provider: cloudflare' /tmp/test_srv/traefik/conf/traefik.yml
assert_grep "traefik.yml enables addRoutersLabels metrics" 'addRoutersLabels: true' /tmp/test_srv/traefik/conf/traefik.yml
assert_grep "traefik.yml defines postgres TCP entrypoint" '^[[:space:]]*postgres:' /tmp/test_srv/traefik/conf/traefik.yml
assert_grep "hardening migration injects docker-socket-proxy endpoint" 'endpoint: "tcp://traefik-socket-proxy:2375"' /tmp/test_srv/traefik/conf/traefik.yml
assert_grep "hardening migration upgrades compose to traefik-socket-proxy" 'container_name: traefik-socket-proxy' /tmp/test_srv/traefik/docker-compose.yml
assert_grep "hardening migration sets non-root user 65532:65532" 'user: "65532:65532"' /tmp/test_srv/traefik/docker-compose.yml
assert_grep "hardening migration adds cap_drop ALL" 'cap_drop:' /tmp/test_srv/traefik/docker-compose.yml
assert_grep "hardening migration adds ip_unprivileged_port_start=80" 'net\.ipv4\.ip_unprivileged_port_start=80' /tmp/test_srv/traefik/docker-compose.yml
assert_grep "hardening migration binds 0.0.0.0:80:80" '"0\.0\.0\.0:80:80"' /tmp/test_srv/traefik/docker-compose.yml
assert_grep "hardening migration binds 0.0.0.0:443:443" '"0\.0\.0\.0:443:443"' /tmp/test_srv/traefik/docker-compose.yml
assert_ok "hardening migration sets acme.json chmod 600 and UID 65532" bash -c '
  test "$(stat -c "%a %u %g" /tmp/test_srv/traefik/acme/acme.json)" = "600 65532 65532"
'
assert_ok "dynamic/postgres-tcp.yml exists and routes postgres:5432 behind tailscale-only-tcp@file" python3 - <<'PY'
import yaml
with open("/tmp/test_srv/traefik/dynamic/postgres-tcp.yml") as f:
    pg = yaml.safe_load(f)
r = pg["tcp"]["routers"]["postgres"]
assert r["entryPoints"] == ["postgres"]
assert r["middlewares"] == ["tailscale-only-tcp@file"]
assert pg["tcp"]["services"]["postgres"]["loadBalancer"]["servers"][0]["address"] == "postgres:5432"
PY

# Test Case H1b: Split-horizon apex redirect (lucas7x.cloud -> lucas7x.win outside VPN, Traefik services inside VPN) + Pi-hole split DNS
rm -rf /tmp/test_apex_srv
mkdir -p /tmp/test_apex_srv/traefik/conf /tmp/test_apex_srv/traefik/dynamic /tmp/test_apex_srv/infra
cat > /tmp/test_apex_srv/traefik/conf/traefik.yml <<'EOF'
# Managed by VPS-Onboard
certificatesResolvers:
  letsencrypt:
    acme:
      httpChallenge:
        entryPoint: web
EOF
printf 'ACME_EMAIL=admin@lucas7x.cloud\n' > /tmp/test_apex_srv/traefik/.env && chmod 600 /tmp/test_apex_srv/traefik/.env
PATH="/tmp/mock_ts_dns_bin:${PATH}" \
SRV_ROOT=/tmp/test_apex_srv \
ENV_FILE=/tmp/test_apex_srv/infra/.env \
TRAEFIK_DIR=/tmp/test_apex_srv/traefik \
TRAEFIK_ENV_FILE=/tmp/test_apex_srv/traefik/.env \
TRAEFIK_DOMAIN_MODE=custom \
BASE_DOMAIN=lucas7x.cloud \
TRAEFIK_DASHBOARD_DOMAIN=traefik.lucas7x.cloud \
TRAEFIK_ACME_MODE=dns01 \
TRAEFIK_DNS_PROVIDER=hostinger \
HOSTINGER_API_TOKEN=test_hst_tok \
TRAEFIK_APEX_EXTERNAL_REDIRECT_URL=https://lucas7x.win \
ENABLE_TRAEFIK_HARDENING=yes \
ENABLE_PIHOLE=yes \
TAILSCALE_IP=100.80.90.100 \
  /work/vps/install.sh --phase 2,3 --only traefik-hardening,pihole --non-interactive >/tmp/out_h1b_apex.log 2>&1
assert_ok "Split-horizon apex redirect + Pi-hole split DNS exits 0" test "$?" -eq 0
assert_ok "dynamic/apex-redirect.yml defines apex-vpn and apex-public routers cleanly" python3 - <<'PY'
import yaml
with open("/tmp/test_apex_srv/traefik/dynamic/apex-redirect.yml") as f:
    doc = yaml.safe_load(f)
routers = doc["http"]["routers"]
mws = doc["http"]["middlewares"]
assert routers["apex-vpn"]["priority"] == 200
assert "ClientIP(`100.64.0.0/10`" in routers["apex-vpn"]["rule"]
assert routers["apex-vpn"]["service"] == "noop@internal"
assert routers["apex-public"]["priority"] == 100
assert routers["apex-public"]["rule"] == "Host(`lucas7x.cloud`)"
assert routers["apex-public"]["service"] == "noop@internal"
assert mws["apex-to-traefik-services"]["redirectRegex"]["replacement"] == "https://traefik.lucas7x.cloud/dashboard/#/http/services"
assert mws["apex-to-traefik-services"]["redirectRegex"]["permanent"] is False
assert mws["apex-to-external"]["redirectRegex"]["replacement"] == "https://lucas7x.win${1}"
assert mws["apex-to-external"]["redirectRegex"]["permanent"] is False
PY
assert_grep "Pi-hole defines FTLCONF_dns_hosts for apex split-horizon DNS" 'FTLCONF_dns_hosts: "\$\{TAILSCALE_IP\} \$\{PIHOLE_APEX_SPLIT_HOST\}"' /tmp/test_apex_srv/infra/pihole/docker-compose.yml
assert_grep "Pi-hole .env sets PIHOLE_APEX_SPLIT_HOST=lucas7x.cloud" '^PIHOLE_APEX_SPLIT_HOST=lucas7x\.cloud$' /tmp/test_apex_srv/infra/pihole/.env

# Test Case H2: Traefik hardening upgrade from example.com placeholder + Pi-hole drift sync
rm -rf /tmp/test_upgrade_srv
mkdir -p /tmp/test_upgrade_srv/traefik/conf /tmp/test_upgrade_srv/traefik/dynamic
cat > /tmp/test_upgrade_srv/traefik/conf/traefik.yml <<'EOF'
# Base Traefik v3 static configuration (generated by Debian 13 VPS bootstrap)
certificatesResolvers:
  letsencrypt:
    acme:
      httpChallenge:
        entryPoint: web
EOF
printf 'ACME_EMAIL=\nTRAEFIK_DASHBOARD_DOMAIN=traefik.example.com\n' > /tmp/test_upgrade_srv/traefik/.env
chmod 600 /tmp/test_upgrade_srv/traefik/.env
SRV_ROOT=/tmp/test_upgrade_srv ENV_FILE=/tmp/test_upgrade_srv/infra/.env \
TAILSCALE_IP=100.80.90.100 ENABLE_PIHOLE=yes \
  /work/vps/install.sh --phase 3 --only pihole --non-interactive >/tmp/out_h2_pi_init.log 2>&1
assert_grep "Initial Pi-hole uses placeholder pihole.example.com" '^PIHOLE_DOMAIN=pihole\.example\.com$' /tmp/test_upgrade_srv/infra/pihole/.env

rm -rf /tmp/test_h2_systemd
PATH="/tmp/mock_ts_dns_bin:${PATH}" \
SRV_ROOT=/tmp/test_upgrade_srv \
ENV_FILE=/tmp/test_upgrade_srv/infra/.env \
TRAEFIK_DIR=/tmp/test_upgrade_srv/traefik \
TRAEFIK_ENV_FILE=/tmp/test_upgrade_srv/traefik/.env \
SYSTEMD_UNIT_DIR=/tmp/test_h2_systemd \
ENABLE_TRAEFIK_HARDENING=yes \
  bash -c 'printf "\n" | /work/vps/install.sh --phase 2 --only traefik-hardening --force-interactive' >/tmp/out_h2_th.log 2>&1
assert_ok "Traefik hardening upgrade to Tailscale MagicDNS exits 0" test "$?" -eq 0
assert_grep "Upgraded traefik.yml switches to tailscale certResolver" 'tailscale: \{\}' /tmp/test_upgrade_srv/traefik/conf/traefik.yml
assert_grep "Upgraded master .env updates PIHOLE_DOMAIN to MagicDNS" '^PIHOLE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_upgrade_srv/infra/.env
assert_grep "H2 hardening upgrade deploys TS_PERMIT_CERT_UID=65532 drop-in" 'Environment="TS_PERMIT_CERT_UID=65532"' /tmp/test_h2_systemd/tailscaled.service.d/10-vps-onboard-cert-uid.conf

PATH="/tmp/mock_ts_dns_bin:${PATH}" \
SRV_ROOT=/tmp/test_upgrade_srv \
ENV_FILE=/tmp/test_upgrade_srv/infra/.env \
TAILSCALE_IP=100.80.90.100 ENABLE_PIHOLE=yes \
  /work/vps/install.sh --phase 3 --only pihole --non-interactive >/tmp/out_h2_pi_sync.log 2>&1
assert_ok "Pi-hole re-run after domain upgrade exits 0" test "$?" -eq 0
assert_grep "Pi-hole .env synced from stale example.com to MagicDNS" '^PIHOLE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_upgrade_srv/infra/pihole/.env
assert_grep "Pi-hole .env synced certResolver to tailscale" '^TRAEFIK_CERT_RESOLVER=tailscale$' /tmp/test_upgrade_srv/infra/pihole/.env
assert_grep "Pi-hole .env synced Tailscale revServers with tailnet domain" '^PIHOLE_REV_SERVERS=true,100\.64\.0\.0/10,100\.100\.100\.100,tail12345\.ts\.net$' /tmp/test_upgrade_srv/infra/pihole/.env

PATH="/tmp/mock_ts_dns_bin:${PATH}" \
SRV_ROOT=/tmp/test_upgrade_srv \
ENV_FILE=/tmp/test_upgrade_srv/infra/.env \
TAILSCALE_IP=100.80.90.100 ENABLE_PIHOLE=yes \
  /work/vps/install.sh --phase 3 --only pihole --non-interactive >/tmp/out_h2_pi_idem.log 2>&1
assert_grep "Pi-hole subsequent re-run logs [OK] idempotently" '\[OK\] Pi-hole DNS .* — already configured\.' /tmp/out_h2_pi_idem.log

# Test Case 4.3 (Negative): Pi-hole must abort when TAILSCALE_IP is unset/invalid
OUT_H_PI_FAIL="/tmp/out_h_pihole_fail.log"
SRV_ROOT=/tmp/test_srv ENABLE_PIHOLE=yes TAILSCALE_IP="" \
  bash -c 'PATH=/usr/sbin:/usr/bin:/sbin:/bin /work/vps/install.sh --phase 3 --only pihole --non-interactive' >"$OUT_H_PI_FAIL" 2>&1
RC_PI_FAIL=$?
assert_ok "Pi-hole aborts (non-zero exit) when TAILSCALE_IP is unset" test "$RC_PI_FAIL" -ne 0
assert_ok "Pi-hole did NOT write docker-compose.yml without valid Tailscale IP" test ! -f /tmp/test_srv/infra/pihole/docker-compose.yml

# Deploy Phase 3 & Phase 4 compose blueprints with valid mock TAILSCALE_IP
printf '{"defaultAction":"SCMP_ACT_ERRNO","syscalls":[]}\n' > /tmp/mock_openbot_seccomp.json
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
TAILSCALE_IP=100.80.90.100 \
ENABLE_POSTGRES=yes \
ENABLE_REDIS=yes \
ENABLE_PIHOLE=yes \
ENABLE_PROMETHEUS=yes \
PROMETHEUS_REMOTE_WRITE_ENABLED=no \
PROMETHEUS_BIND_TAILSCALE_PORT=false \
ENABLE_WINDMILL=yes \
WINDMILL_PUBLIC_WEBHOOKS=true \
ENABLE_OPENBOT=yes \
OPENBOT_ENABLE_DIND=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 3,4 --non-interactive >/tmp/out_h_p34.log 2>&1
assert_ok "Phase 3 & 4 blueprint generation exits 0" test "$?" -eq 0

# Test Case 4.1 - 4.6: YAML schema, zero public DB ports, strict Pi-hole binding, memswap math, OpenBot resource caps, Traefik labels
assert_ok "Phase 3 & 4 YAML schema, ports, memswap math, resource caps, and Traefik labels pass" python3 - <<'PY'
import json, os, re, sys, yaml

srv = "/tmp/test_srv"
stacks = [
    f"{srv}/data/postgres",
    f"{srv}/data/redis",
    f"{srv}/infra/pihole",
    f"{srv}/infra/prometheus",
    f"{srv}/windmill",
    f"{srv}/openbot",
]

def load_env(path):
    env = {}
    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            v = v.strip()
            if len(v) >= 2 and v[0] in ('"', "'") and v[0] in v[1:]:
                v = v[1:v.index(v[0], 1)]
            else:
                v = re.split(r"\s+#", v, maxsplit=1)[0].strip()
                if v.startswith("#"):
                    v = ""
            env[k.strip()] = v
    return env

def subst(obj, env):
    if isinstance(obj, dict):
        return {k: subst(v, env) for k, v in obj.items()}
    if isinstance(obj, list):
        return [subst(v, env) for v in obj]
    if isinstance(obj, str):
        return re.sub(r"\$\{([A-Za-z0-9_]+)\}", lambda m: env.get(m.group(1), m.group(0)), obj)
    return obj

def to_mib(s):
    s = str(s).strip().lower()
    if s.endswith("g"):
        return int(float(s[:-1]) * 1024 + 0.5)
    if s.endswith("m"):
        return int(float(s[:-1]) + 0.5)
    raise ValueError(f"Unexpected mem unit: {s}")

master_env = load_env(f"{srv}/infra/.env")

compiled = {}
for sdir in stacks:
    cfile = f"{sdir}/docker-compose.yml"
    efile = f"{sdir}/.env"
    assert os.path.isfile(cfile), f"Missing {cfile}"
    assert os.path.isfile(efile), f"Missing {efile}"
    assert (os.stat(efile).st_mode & 0o777) == 0o600, f"{efile} is not chmod 600"
    with open(cfile, "r", encoding="utf-8") as f:
        raw = yaml.safe_load(f)
    env = {**master_env, **load_env(efile)}
    compiled[sdir] = subst(raw, env)

# 4.2 Zero public DB ports, zero Traefik labels, and no CPU caps on postgres
for sdir, svc in [
    (f"{srv}/data/postgres", "postgres"),
    (f"{srv}/data/redis", "redis"),
]:
    sdef = compiled[sdir]["services"][svc]
    assert "ports" not in sdef, f"{svc} must not define ports"
    assert "labels" not in sdef, f"{svc} must not define Traefik labels"
assert "cpus" not in compiled[f"{srv}/data/postgres"]["services"]["postgres"], "postgres must not define cpus cap"

# 4.3 Strict Pi-hole binding & Pi-hole v6 FTLCONF_* environment variables
pi_svc = compiled[f"{srv}/infra/pihole"]["services"]["pihole"]
pi_ports = pi_svc["ports"]
assert "100.80.90.100:53:53/tcp" in pi_ports and "100.80.90.100:53:53/udp" in pi_ports, f"Bad pihole ports: {pi_ports}"
pi_env = pi_svc["environment"]
assert pi_env.get("FTLCONF_dns_listeningMode") == "ALL", f"Expected Pi-hole v6 FTLCONF_dns_listeningMode=ALL, got {pi_env}"
assert str(pi_env.get("FTLCONF_dns_dnssec")).lower() == "true", f"Expected FTLCONF_dns_dnssec=true, got {pi_env}"
assert str(pi_env.get("FTLCONF_dns_domainNeeded")).lower() == "true", f"Expected FTLCONF_dns_domainNeeded=true, got {pi_env}"
assert str(pi_env.get("FTLCONF_dns_bogusPriv")).lower() == "true", f"Expected FTLCONF_dns_bogusPriv=true, got {pi_env}"
assert str(pi_env.get("FTLCONF_dns_rateLimit_count")) == "2000", f"Expected FTLCONF_dns_rateLimit_count=2000, got {pi_env}"
assert str(pi_env.get("FTLCONF_dns_rateLimit_interval")) == "60", f"Expected FTLCONF_dns_rateLimit_interval=60, got {pi_env}"
assert pi_env.get("FTLCONF_dns_revServers") == "true,100.64.0.0/10,100.100.100.100", f"Expected Tailscale FTLCONF_dns_revServers, got {pi_env}"
assert "FTLCONF_webserver_api_password" in pi_env and pi_env["FTLCONF_webserver_api_password"], "Missing Pi-hole v6 FTLCONF_webserver_api_password"
assert pi_env.get("FTLCONF_dns_upstreams") == "1.1.1.1;9.9.9.9", f"Unexpected FTLCONF_dns_upstreams: {pi_env.get('FTLCONF_dns_upstreams')}"
for legacy_k in ("WEBPASSWORD", "PIHOLE_DNS_", "DNSMASQ_LISTENING"):
    assert legacy_k not in pi_env, f"Legacy Pi-hole v5 env var {legacy_k} must not be used with v6"

# 4.4 Memory + swap ceiling math (mem_limit + SWAP_ADD == memswap_limit)
expected_swap = {
    "postgres": master_env.get("POSTGRES_SWAP_ADD", "512m"),
    "redis": master_env.get("REDIS_SWAP_ADD", "128m"),
    "pihole": master_env.get("PIHOLE_SWAP_ADD", "128m"),
    "prometheus": master_env.get("PROMETHEUS_SWAP_ADD", "256m"),
    "node_exporter": master_env.get("NODE_EXPORTER_SWAP_ADD", "64m"),
    "cadvisor": master_env.get("CADVISOR_SWAP_ADD", "64m"),
    "postgres_exporter": master_env.get("POSTGRES_EXPORTER_SWAP_ADD", "64m"),
    "redis_exporter": master_env.get("REDIS_EXPORTER_SWAP_ADD", "64m"),
    "windmill_server": master_env.get("WINDMILL_SERVER_SWAP_ADD", "512m"),
    "windmill_worker": master_env.get("WINDMILL_WORKER_SWAP_ADD", "1024m"),
    "windmill_lsp": master_env.get("WINDMILL_LSP_SWAP_ADD", "256m"),
    "openbot": master_env.get("OPENBOT_SWAP_ADD", "2g"),
    "openbot_dind": master_env.get("OPENBOT_DIND_SWAP_ADD", "1g"),
}
for sdir, doc in compiled.items():
    for sname, sdef in doc["services"].items():
        mem = to_mib(sdef["mem_limit"])
        memswap = to_mib(sdef["memswap_limit"])
        add = to_mib(expected_swap[sname])
        assert memswap == mem + add, f"{sname}: {memswap} != {mem} + {add}"

# 4.5 OpenBot resource caps (4 GB RAM + 2 GB swap, uncapped CPU) + isolated openbot_dind sidecar (2 GB RAM + 1 GB swap)
openbot_doc = compiled[f"{srv}/openbot"]
openbot_svcs = openbot_doc["services"]
assert set(openbot_svcs.keys()) == {"openbot", "openbot_dind"}, f"Expected openbot + openbot_dind, got {set(openbot_svcs.keys())}"
ob_svc = openbot_svcs["openbot"]
dind_svc = openbot_svcs["openbot_dind"]
assert ob_svc["image"] == "ghcr.io/nightly-labs/openbot:0.88.0", f"Unexpected openbot image: {ob_svc['image']}"
assert dind_svc["image"] == "docker:29.10.2-dind", f"Unexpected openbot_dind image: {dind_svc['image']}"

# 4.5a All generated service images across Phases 3 & 4 must be explicitly pinned (no :latest, :main, or :dind)
for sdir, doc in compiled.items():
    for sname, sdef in doc["services"].items():
        img = sdef["image"]
        assert not img.endswith(":latest") and not img.endswith(":main") and not img.endswith(":dind"), f"Unpinned moving image tag on {sname}: {img}"
seccomp_path = f"{srv}/openbot/seccomp.json"
assert os.path.isfile(seccomp_path), f"Missing {seccomp_path}"
with open(seccomp_path, "r", encoding="utf-8") as f:
    assert isinstance(json.load(f), dict), "seccomp.json must be a valid JSON object"
assert f"seccomp={seccomp_path}" in ob_svc.get("security_opt", []), f"Missing seccomp security_opt: {ob_svc.get('security_opt')}"
assert "no-new-privileges:true" in ob_svc.get("security_opt", []), f"Missing no-new-privileges: {ob_svc.get('security_opt')}"
assert ob_svc.get("shm_size") == "1g", f"Unexpected openbot shm_size: {ob_svc.get('shm_size')}"
assert ob_svc.get("stop_grace_period") == "60s", f"Unexpected openbot stop_grace_period: {ob_svc.get('stop_grace_period')}"
assert to_mib(ob_svc["mem_limit"]) == 4096, "openbot must have 4 GB (4096 MiB) mem_limit"
assert to_mib(ob_svc["memswap_limit"]) == 6144, "openbot must have 6 GB (6144 MiB) memswap_limit"
assert "cpus" not in ob_svc, "openbot must have uncapped CPU by default"
assert f"{srv}/openbot/workspace/data:/data" in ob_svc["volumes"], f"Missing isolated /data bind mount: {ob_svc['volumes']}"
assert f"{srv}/openbot/workspace:/workspace" in ob_svc["volumes"]
assert "volumes" not in openbot_doc, "openbot compose must not declare uncapped named volumes on root /"
assert os.path.isdir(f"{srv}/openbot/workspace/data"), "Missing /srv/openbot/workspace/data directory"
st = os.stat(f"{srv}/openbot/workspace/data")
assert (st.st_uid, st.st_gid) == (1000, 1000), f"Expected 1000:1000 on workspace/data, got {st.st_uid}:{st.st_gid}"
ob_env = ob_svc["environment"]
assert "EMBEDDINGS_URL" not in ob_env
assert "EMBEDDINGS_MODEL" not in ob_env
assert "EMBEDDINGS_DIM" not in ob_env
assert ob_env.get("DOCKER_HOST") == "tcp://openbot-dind:2376", f"Bad DOCKER_HOST: {ob_env.get('DOCKER_HOST')}"
assert str(ob_env.get("DOCKER_TLS_VERIFY")) == "1", f"Bad DOCKER_TLS_VERIFY: {ob_env.get('DOCKER_TLS_VERIFY')}"
assert ob_env.get("DOCKER_CERT_PATH") == "/certs/client", f"Bad DOCKER_CERT_PATH: {ob_env.get('DOCKER_CERT_PATH')}"
assert ob_svc.get("depends_on", {}).get("openbot_dind", {}).get("condition") == "service_healthy"
assert "host.docker.internal:host-gateway" in ob_svc.get("extra_hosts", [])
assert os.path.islink(f"{srv}/openbot/workspace/data/.local/bin/docker")
assert os.readlink(f"{srv}/openbot/workspace/data/.local/bin/docker") == "/opt/docker-cli/docker"
assert (os.stat(f"{srv}/openbot/workspace/.dind/docker").st_mode & 0o777) == 0o700
assert (os.stat(f"{srv}/openbot/workspace/.dind").st_mode & 0o777) == 0o700
assert f"{srv}/openbot/dind/certs/client:/certs/client:ro" in ob_svc["volumes"]
assert f"{srv}/openbot/dind/cli/bin:/opt/docker-cli:ro" in ob_svc["volumes"]
assert f"{srv}/openbot/dind/cli/cli-plugins:/usr/local/libexec/docker/cli-plugins:ro" in ob_svc["volumes"]
assert "/workspace/.dind:ro,size=1m,mode=0000" in ob_svc.get("tmpfs", []), f"Missing /workspace/.dind tmpfs mask: {ob_svc.get('tmpfs')}"
assert dind_svc.get("hostname") == "openbot-dind"
assert dind_svc.get("privileged") is True
assert "ports" not in dind_svc
assert dind_svc.get("networks") == ["openbot-dind-net"], f"openbot_dind must stay only on openbot-dind-net, got {dind_svc.get('networks')}"
assert to_mib(dind_svc["mem_limit"]) == 2048
assert to_mib(dind_svc["memswap_limit"]) == 3072
assert dind_svc["environment"].get("DOCKER_TLS_CERTDIR") == "/certs"
assert "openbot-dind" in dind_svc["environment"].get("DOCKER_TLS_SAN", "")
assert "host.docker.internal:host-gateway" in dind_svc.get("extra_hosts", [])
assert f"{srv}/openbot/workspace/.dind/docker:/var/lib/docker" in dind_svc["volumes"]
assert f"{srv}/openbot/dind/certs:/certs" in dind_svc["volumes"]
assert f"{srv}/openbot/dind/cli:/dind-cli" in dind_svc["volumes"]
assert "/var/run/docker.sock" not in yaml.safe_dump(openbot_doc), "Host docker.sock must NEVER appear in openbot compose"

# 4.6 Traefik middleware isolation, Pi-hole traefik-net-only & root -> /admin/ redirect
pi_svc_doc = compiled[f"{srv}/infra/pihole"]["services"]["pihole"]
assert pi_svc_doc.get("networks") == ["traefik-net"], f"Pi-hole must attach only to traefik-net, got {pi_svc_doc.get('networks')}"
pi_labels = "\n".join(pi_svc_doc["labels"])
assert "tailscale-only@file" in pi_labels
assert "traefik.http.middlewares.pihole-root-redirect.redirectregex.regex=^(https?://[^/]+)/?$" in pi_labels
assert "traefik.http.middlewares.pihole-root-redirect.redirectregex.replacement=$${1}/admin/" in pi_labels
assert "traefik.http.routers.pihole.middlewares=tailscale-only@file,sec-headers@file,pihole-root-redirect@docker" in pi_labels
wm_labels = "\n".join(compiled[f"{srv}/windmill"]["services"]["windmill_server"]["labels"])
assert "windmill-admin.middlewares=tailscale-only@file,sec-headers@file" in wm_labels
assert "windmill-webhooks.rule=" in wm_labels

# 4.7 Prometheus + exporters topology, Traefik UI routing (prometheus only), 60s scrape, 3d/2GB retention, zero public ports, no CPU caps, pg_monitor
prom_svcs = compiled[f"{srv}/infra/prometheus"]["services"]
assert set(prom_svcs.keys()) == {"prometheus", "node_exporter", "cadvisor", "postgres_exporter", "redis_exporter"}
for sname, sdef in prom_svcs.items():
    assert "ports" not in sdef, f"{sname} must not define ports when PROMETHEUS_BIND_TAILSCALE_PORT=false"
    assert "cpus" not in sdef, f"{sname} must not define cpus limit"
    assert "TZ" in sdef.get("environment", {}), f"{sname} must set TZ"
    assert "no-new-privileges:true" in sdef.get("security_opt", []), f"{sname} missing no-new-privileges:true"
    if sname != "prometheus":
        assert "labels" not in sdef, f"{sname} must not have Traefik labels"
        assert sdef.get("networks") == ["internal-net"], f"{sname} must stay on internal-net only, got {sdef.get('networks')}"
cadv_vols = prom_svcs["cadvisor"].get("volumes", [])
assert "/var/run:/var/run:ro" not in cadv_vols, f"cadvisor must not mount full /var/run: {cadv_vols}"
assert "/var/run/docker.sock:/var/run/docker.sock:ro" in cadv_vols, f"cadvisor missing narrowed docker.sock mount: {cadv_vols}"
prom_labels = "\n".join(prom_svcs["prometheus"].get("labels", []))
assert "traefik.enable=true" in prom_labels
assert "tailscale-only@file,sec-headers@file" in prom_labels
assert "traefik.http.services.prometheus.loadbalancer.server.port=9090" in prom_labels
assert set(prom_svcs["prometheus"].get("networks", [])) == {"internal-net", "traefik-net"}
prom_cmd = " ".join(prom_svcs["prometheus"]["command"])
assert "--storage.tsdb.retention.time=3d" in prom_cmd
assert "--storage.tsdb.retention.size=2GB" in prom_cmd
assert "--storage.tsdb.wal-compression" in prom_cmd
cadv_cmd = " ".join(prom_svcs["cadvisor"]["command"])
assert "--housekeeping_interval=60s" in cadv_cmd
with open(f"{srv}/infra/prometheus/prometheus.yml", "r", encoding="utf-8") as f:
    prom_cfg = yaml.safe_load(f)
assert prom_cfg["global"]["scrape_interval"] == "60s"
assert prom_cfg["global"]["scrape_timeout"] == "15s"
jobs = {j["job_name"] for j in prom_cfg["scrape_configs"]}
assert {"prometheus", "node_exporter", "cadvisor", "postgres_exporter", "redis_exporter", "traefik"}.issubset(jobs)
with open(f"{srv}/data/postgres/initdb/01-init-databases.sh", "r", encoding="utf-8") as f:
    init_sql = f.read()
for wm_tok in [
    "GRANT pg_monitor TO",
    "CREATE ROLE windmill_user;",
    "CREATE ROLE windmill_admin WITH BYPASSRLS;",
    "GRANT windmill_admin TO",
    "ALTER DEFAULT PRIVILEGES",
    "CREATE EXTENSION IF NOT EXISTS pgcrypto;",
    'CREATE EXTENSION IF NOT EXISTS "uuid-ossp";',
    "CREATE EXTENSION IF NOT EXISTS pg_trgm;",
]:
    assert wm_tok in init_sql, f"Missing Windmill init SQL token: {wm_tok}"
pg_exp_user = compiled[f"{srv}/data/postgres"]["services"]["postgres"]["environment"]["POSTGRES_EXPORTER_USER"]
assert pg_exp_user == "postgres_exporter" and not pg_exp_user.startswith("pg_"), f"Reserved pg_ role prefix used: {pg_exp_user}"
assert compiled[f"{srv}/infra/prometheus"]["services"]["postgres_exporter"]["environment"]["DATA_SOURCE_USER"] == pg_exp_user

wm_svcs = compiled[f"{srv}/windmill"]["services"]
assert wm_svcs["windmill_server"]["environment"]["BASE_URL"].startswith("https://")
assert "/api/version" in " ".join(wm_svcs["windmill_server"]["healthcheck"]["test"])
assert wm_svcs["windmill_worker"]["depends_on"]["windmill_server"]["condition"] == "service_healthy"
assert str(wm_svcs["windmill_worker"]["environment"]["NUM_WORKERS"]) == "2"
assert to_mib(wm_svcs["windmill_worker"]["mem_limit"]) == 2048
assert to_mib(wm_svcs["windmill_worker"]["memswap_limit"]) == 3072
assert "windmill_lsp" not in wm_svcs, "windmill_lsp must be disabled by default (WINDMILL_ENABLE_LSP=false)"
assert not os.path.exists(f"{srv}/data/postgres/initdb/02-jev-hybrid-schema.sh"), "02-jev-hybrid-schema.sh must not exist"
assert "JEV_MODEL_ID" not in compiled[f"{srv}/data/postgres"]["services"]["postgres"]["environment"]
PY

assert_ok "01-init-databases.sh passes bash -n" bash -n /tmp/test_srv/data/postgres/initdb/01-init-databases.sh

# 4.8 Opt-out toggles: OPENBOT_ENABLE_DIND=false and PROMETHEUS_EXPOSE_TRAEFIK=false
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
OPENBOT_ENABLE_DIND=false \
PROMETHEUS_EXPOSE_TRAEFIK=false \
ENABLE_OPENBOT=yes \
ENABLE_PROMETHEUS=yes \
PROMETHEUS_REMOTE_WRITE_ENABLED=no \
PROMETHEUS_BIND_TAILSCALE_PORT=false \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 3,4 --only prometheus,openbot --non-interactive >/tmp/out_h_optout.log 2>&1
assert_ok "Opt-out OPENBOT_ENABLE_DIND=false & PROMETHEUS_EXPOSE_TRAEFIK=false exit 0" test "$?" -eq 0
assert_not_grep "OPENBOT_ENABLE_DIND=false omits openbot_dind service" '^[[:space:]]*openbot_dind:' /tmp/test_srv/openbot/docker-compose.yml
assert_not_grep "OPENBOT_ENABLE_DIND=false omits DOCKER_HOST" 'DOCKER_HOST:' /tmp/test_srv/openbot/docker-compose.yml
assert_ok "OPENBOT_ENABLE_DIND=false removes /opt/docker-cli/docker symlink" test ! -L /tmp/test_srv/openbot/workspace/data/.local/bin/docker
assert_not_grep "PROMETHEUS_EXPOSE_TRAEFIK=false omits traefik.enable=true" 'traefik\.enable=true' /tmp/test_srv/infra/prometheus/docker-compose.yml
assert_not_grep "PROMETHEUS_EXPOSE_TRAEFIK=false omits traefik-net" 'traefik-net' /tmp/test_srv/infra/prometheus/docker-compose.yml

# 4.5c Default OPENBOT_ENABLE_DIND=ask (false by default on Enter or --non-interactive; opt-in on y)
rm -rf /tmp/test_ob_dind_default /tmp/test_ob_dind_enter /tmp/test_ob_dind_yes
SRV_ROOT=/tmp/test_ob_dind_default \
ENV_FILE=/tmp/test_ob_dind_default/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >/tmp/out_h_ob_dind_nonint.log 2>&1
assert_ok "4.5c: OpenBot --non-interactive with default OPENBOT_ENABLE_DIND=ask exits 0" test "$?" -eq 0
assert_not_grep "4.5c: --non-interactive default omits openbot_dind" '^[[:space:]]*openbot_dind:' /tmp/test_ob_dind_default/openbot/docker-compose.yml
assert_not_grep "4.5c: --non-interactive default omits DOCKER_HOST" 'DOCKER_HOST:' /tmp/test_ob_dind_default/openbot/docker-compose.yml
assert_grep "4.5c: --non-interactive default persists OPENBOT_ENABLE_DIND=false" '^OPENBOT_ENABLE_DIND=false$' /tmp/test_ob_dind_default/openbot/.env

SRV_ROOT=/tmp/test_ob_dind_enter \
ENV_FILE=/tmp/test_ob_dind_enter/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  bash -c 'printf "n\n\n" | /work/vps/install.sh --phase 4 --only openbot --force-interactive' >/tmp/out_h_ob_dind_enter.log 2>&1
assert_ok "4.5c: Interactive Enter on DinD prompt exits 0" test "$?" -eq 0
assert_not_grep "4.5c: Interactive Enter (default N) omits openbot_dind" '^[[:space:]]*openbot_dind:' /tmp/test_ob_dind_enter/openbot/docker-compose.yml
assert_grep "4.5c: Interactive Enter persists OPENBOT_ENABLE_DIND=false in master .env" '^OPENBOT_ENABLE_DIND=false$' /tmp/test_ob_dind_enter/infra/.env

SRV_ROOT=/tmp/test_ob_dind_yes \
ENV_FILE=/tmp/test_ob_dind_yes/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  bash -c 'printf "n\ny\n" | /work/vps/install.sh --phase 4 --only openbot --force-interactive' >/tmp/out_h_ob_dind_yes.log 2>&1
assert_ok "4.5c: Interactive y on DinD prompt exits 0" test "$?" -eq 0
assert_grep "4.5c: Interactive y enables openbot_dind service" '^[[:space:]]*openbot_dind:' /tmp/test_ob_dind_yes/openbot/docker-compose.yml
assert_grep "4.5c: Interactive y persists OPENBOT_ENABLE_DIND=true in master .env" '^OPENBOT_ENABLE_DIND=true$' /tmp/test_ob_dind_yes/infra/.env

# Test Case 4.5b: Legacy OPENBOT_IMAGE=openbot:latest migrates to pinned ghcr.io/nightly-labs/openbot:0.88.0
rm -rf /tmp/test_openbot_migrate
mkdir -p /tmp/test_openbot_migrate/infra /tmp/test_openbot_migrate/openbot
cp /tmp/test_srv/infra/.env /tmp/test_openbot_migrate/infra/.env
sed -i 's|^OPENBOT_IMAGE=.*|OPENBOT_IMAGE=openbot:latest|' /tmp/test_openbot_migrate/infra/.env
chmod 600 /tmp/test_openbot_migrate/infra/.env
printf 'OPENBOT_IMAGE=openbot:latest\n' > /tmp/test_openbot_migrate/openbot/.env
chmod 600 /tmp/test_openbot_migrate/openbot/.env
SRV_ROOT=/tmp/test_openbot_migrate \
ENV_FILE=/tmp/test_openbot_migrate/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >/tmp/out_h_ob_migrate.log 2>&1
assert_ok "Legacy OPENBOT_IMAGE=openbot:latest migration exits 0" test "$?" -eq 0
assert_grep "Legacy migration updates master .env OPENBOT_IMAGE" '^OPENBOT_IMAGE=ghcr\.io/nightly-labs/openbot:0\.88\.0$' /tmp/test_openbot_migrate/infra/.env
assert_grep "Legacy migration updates service .env OPENBOT_IMAGE" '^OPENBOT_IMAGE=ghcr\.io/nightly-labs/openbot:0\.88\.0$' /tmp/test_openbot_migrate/openbot/.env

# Test Case 4.8: Strict Tailscale 9090 binding guard for Prometheus
rm -rf /tmp/test_prom_guard
mkdir -p /tmp/test_prom_guard/infra
cp /tmp/test_srv/infra/.env /tmp/test_prom_guard/infra/.env
chmod 600 /tmp/test_prom_guard/infra/.env
OUT_H_PROM_FAIL="/tmp/out_h_prom_fail.log"
SRV_ROOT=/tmp/test_prom_guard ENV_FILE=/tmp/test_prom_guard/infra/.env \
ENABLE_PROMETHEUS=yes PROMETHEUS_BIND_TAILSCALE_PORT=true PROMETHEUS_REMOTE_WRITE_ENABLED=no TAILSCALE_IP="" \
  bash -c 'PATH=/usr/sbin:/usr/bin:/sbin:/bin /work/vps/install.sh --phase 3 --only prometheus --non-interactive' >"$OUT_H_PROM_FAIL" 2>&1
RC_PROM_FAIL=$?
assert_ok "Prometheus aborts (non-zero exit) when PROMETHEUS_BIND_TAILSCALE_PORT=true and TAILSCALE_IP is unset" test "$RC_PROM_FAIL" -ne 0
assert_ok "Prometheus did NOT write docker-compose.yml without valid Tailscale IP" test ! -f /tmp/test_prom_guard/infra/prometheus/docker-compose.yml

SRV_ROOT=/tmp/test_prom_guard ENV_FILE=/tmp/test_prom_guard/infra/.env \
ENABLE_PROMETHEUS=yes PROMETHEUS_BIND_TAILSCALE_PORT=true PROMETHEUS_REMOTE_WRITE_ENABLED=no TAILSCALE_IP=100.80.90.100 \
  /work/vps/install.sh --phase 3 --only prometheus --non-interactive >/tmp/out_h_prom_ok.log 2>&1
assert_ok "Prometheus with valid TAILSCALE_IP=100.80.90.100 exits 0" test "$?" -eq 0
assert_grep "Prometheus binds strictly to \${TAILSCALE_IP}:9090:9090" '\$\{TAILSCALE_IP\}:9090:9090' /tmp/test_prom_guard/infra/prometheus/docker-compose.yml
assert_grep "Prometheus .env records TAILSCALE_IP=100.80.90.100" '^TAILSCALE_IP=100\.80\.90\.100$' /tmp/test_prom_guard/infra/prometheus/.env

# Test Case 4.9: remote_write missing .env prompt fallback
# 1) --non-interactive with PROMETHEUS_REMOTE_WRITE_ENABLED=yes and empty URL -> safely skips remote_write
rm -rf /tmp/test_prom_rw
mkdir -p /tmp/test_prom_rw/infra
cp /tmp/test_srv/infra/.env /tmp/test_prom_rw/infra/.env
chmod 600 /tmp/test_prom_rw/infra/.env
SRV_ROOT=/tmp/test_prom_rw ENV_FILE=/tmp/test_prom_rw/infra/.env \
ENABLE_PROMETHEUS=yes PROMETHEUS_REMOTE_WRITE_ENABLED=yes PROMETHEUS_REMOTE_WRITE_URL="" \
  /work/vps/install.sh --phase 3 --only prometheus --non-interactive >/tmp/out_h_rw_nonint.log 2>&1
assert_ok "remote_write with empty URL in --non-interactive exits 0" test "$?" -eq 0
assert_not_grep "remote_write omitted from prometheus.yml when URL empty in non-interactive" '^remote_write:' /tmp/test_prom_rw/infra/prometheus/prometheus.yml

# 2) --force-interactive with empty URL -> prompts user, persists URL to .env (chmod 600), writes remote_write:
rm -rf /tmp/test_prom_rw/infra/prometheus
printf 'http://100.99.88.77:9090/api/v1/write\nn\n' | \
  SRV_ROOT=/tmp/test_prom_rw ENV_FILE=/tmp/test_prom_rw/infra/.env \
  ENABLE_PROMETHEUS=yes PROMETHEUS_REMOTE_WRITE_ENABLED=yes PROMETHEUS_REMOTE_WRITE_URL="" \
  /work/vps/install.sh --phase 3 --only prometheus --force-interactive >/tmp/out_h_rw_int.log 2>&1
assert_ok "remote_write interactive prompt fallback exits 0" test "$?" -eq 0
assert_grep "Interactive remote_write URL written to prometheus.yml" 'url: "http://100\.99\.88\.77:9090/api/v1/write"' /tmp/test_prom_rw/infra/prometheus/prometheus.yml
assert_grep "Interactive remote_write URL persisted to .env" '^PROMETHEUS_REMOTE_WRITE_URL=http://100\.99\.88\.77:9090/api/v1/write$' /tmp/test_prom_rw/infra/.env
assert_ok "Persisted .env remains chmod 600" test "$(stat -c '%a' /tmp/test_prom_rw/infra/.env)" = "600"

# 3) Pre-configured URL + Basic Auth writes chmod 600 password file
rm -rf /tmp/test_prom_rw/infra/prometheus
SRV_ROOT=/tmp/test_prom_rw ENV_FILE=/tmp/test_prom_rw/infra/.env \
ENABLE_PROMETHEUS=yes PROMETHEUS_REMOTE_WRITE_ENABLED=yes \
PROMETHEUS_REMOTE_WRITE_URL="http://100.99.88.77:9090/api/v1/write" \
PROMETHEUS_REMOTE_WRITE_USER="prom_vps" \
PROMETHEUS_REMOTE_WRITE_PASSWORD="super_secret_rw_pass" \
  /work/vps/install.sh --phase 3 --only prometheus --non-interactive >/tmp/out_h_rw_auth.log 2>&1
assert_grep "remote_write basic_auth references password_file" 'password_file: /etc/prometheus/remote_write_password' /tmp/test_prom_rw/infra/prometheus/prometheus.yml
assert_ok "remote_write_password created with chmod 600" test "$(stat -c '%a' /tmp/test_prom_rw/infra/prometheus/remote_write_password)" = "600"

# ---------------------------------------------------------------------------
# Suite I: Section 7.5 — Phase 5 GFS Backups, 4->3 GB Monthly Cap & R2 Auth
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite I: Section 7.5 (Phase 5 GFS Backups, 4->3 GB Cap & R2 Auth) ==="
rm -rf /tmp/test_r2_repo /tmp/test_systemd_units /tmp/test_backup.log
mkdir -p /tmp/test_r2_repo /tmp/test_systemd_units
# Pre-create legacy single backup timer/service to verify safe migration cleanup
printf '[Unit]\nDescription=Legacy\n' > /tmp/test_systemd_units/vps-backup.service
printf '[Timer]\nOnCalendar=*-*-* 03:30:00\n' > /tmp/test_systemd_units/vps-backup.timer
# Ensure sample excluded & included files exist under /tmp/test_srv
mkdir -p /tmp/test_srv/openbot/workspace /tmp/test_srv/data/redis /tmp/test_srv/infra/prometheus/data
echo "ephemeral-openbot" > /tmp/test_srv/openbot/workspace/code.txt
echo "ephemeral-redis" > /tmp/test_srv/data/redis/dump.rdb
echo "ephemeral-tsdb" > /tmp/test_srv/infra/prometheus/data/01DUMMYTSDB

OUT_I_SETUP="/tmp/out_i_setup.log"
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
BACKUP_DIR=/tmp/test_srv/infra/backup \
BACKUP_LOG_FILE=/tmp/test_backup.log \
SYSTEMD_UNIT_DIR=/tmp/test_systemd_units \
RESTIC_REPOSITORY=/tmp/test_r2_repo \
RESTIC_PASSWORD=test-restic-secret \
R2_ACCOUNT_ID=mockacc \
R2_BUCKET=mockbucket \
R2_ACCESS_KEY_ID=mockkey \
R2_SECRET_ACCESS_KEY=mocksecret \
ENABLE_R2_BACKUP=yes \
  /work/vps/install.sh --phase 5 --non-interactive >"$OUT_I_SETUP" 2>&1
assert_ok "Phase 5 setup exits 0" test "$?" -eq 0
assert_ok "run-backup.sh deployed and executable" test -x /tmp/test_srv/infra/backup/run-backup.sh
assert_ok "BACKUP_DIR is chmod 700 (private root-only staging)" test "$(stat -c '%a' /tmp/test_srv/infra/backup)" = "700"
assert_ok "restore-runbook.sh deployed and executable" test -x /tmp/test_srv/infra/backup/restore-runbook.sh
assert_not_grep "run-backup.sh no longer uses /tmp/vps-backup-staging" '/tmp/vps-backup-staging' /tmp/test_srv/infra/backup/run-backup.sh
assert_grep "run-backup.sh uses /run/vps-backup.lock" '/run/vps-backup\.lock' /tmp/test_srv/infra/backup/run-backup.sh
assert_ok "restore-runbook.sh passes bash -n and avoids /tmp/restore" bash -c '
  bash -n /tmp/test_srv/infra/backup/restore-runbook.sh &&
  ! grep -Fq "/tmp/restore" /tmp/test_srv/infra/backup/restore-runbook.sh &&
  grep -Fq "/srv/infra/backup/.restore." /tmp/test_srv/infra/backup/restore-runbook.sh &&
  grep -Fq "etc-pihole" /tmp/test_srv/infra/backup/restore-runbook.sh &&
  grep -Fq "65534:65534" /tmp/test_srv/infra/backup/restore-runbook.sh &&
  grep -Fq "POSTGRES_SUPERUSER" /tmp/test_srv/infra/backup/restore-runbook.sh
'
assert_ok "run-backup.sh fails loudly when BACKUP_LOCK_FILE cannot be opened" bash -c '
  ! env BACKUP_LOCK_FILE=/tmp RESTIC_PASSWORD=test R2_ACCOUNT_ID=a R2_BUCKET=b R2_ACCESS_KEY_ID=k R2_SECRET_ACCESS_KEY=s \
      BACKUP_LOG_FILE=/tmp/test_backup.log /tmp/test_srv/infra/backup/run-backup.sh daily >/dev/null 2>&1
'
assert_ok "vps-backup-daily.service created" test -f /tmp/test_systemd_units/vps-backup-daily.service
assert_ok "vps-backup-daily.timer created" test -f /tmp/test_systemd_units/vps-backup-daily.timer
assert_ok "vps-backup-weekly.service created" test -f /tmp/test_systemd_units/vps-backup-weekly.service
assert_ok "vps-backup-weekly.timer created" test -f /tmp/test_systemd_units/vps-backup-weekly.timer
assert_ok "vps-backup-monthly.service created" test -f /tmp/test_systemd_units/vps-backup-monthly.service
assert_ok "vps-backup-monthly.timer created" test -f /tmp/test_systemd_units/vps-backup-monthly.timer
assert_grep "daily timer schedule is 00:00" '^OnCalendar=\*-\*-\* 00:00:00$' /tmp/test_systemd_units/vps-backup-daily.timer
assert_grep "weekly timer schedule is Fri 23:00" '^OnCalendar=Fri \*-\*-\* 23:00:00$' /tmp/test_systemd_units/vps-backup-weekly.timer
assert_grep "monthly timer schedule is 1st 01:00" '^OnCalendar=\*-\*-01 01:00:00$' /tmp/test_systemd_units/vps-backup-monthly.timer
assert_grep "daily service runs run-backup.sh daily" 'ExecStart=.*/run-backup\.sh daily$' /tmp/test_systemd_units/vps-backup-daily.service
assert_grep "weekly service runs run-backup.sh weekly" 'ExecStart=.*/run-backup\.sh weekly$' /tmp/test_systemd_units/vps-backup-weekly.service
assert_grep "monthly service runs run-backup.sh monthly" 'ExecStart=.*/run-backup\.sh monthly$' /tmp/test_systemd_units/vps-backup-monthly.service
assert_ok "Legacy vps-backup.service migrated and removed" test ! -f /tmp/test_systemd_units/vps-backup.service
assert_ok "Legacy vps-backup.timer migrated and removed" test ! -f /tmp/test_systemd_units/vps-backup.timer

# Mock docker exec postgres pg_dumpall for Test Case 5.1
MOCK_BK_DOCKER="/tmp/mock_bk_docker"
mkdir -p "$MOCK_BK_DOCKER"
cat > "${MOCK_BK_DOCKER}/docker" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "ps" ]]; then
  echo "postgres"
  exit 0
elif [[ "${1:-}" == "exec" && "${2:-}" == "postgres" ]]; then
  echo "-- PostgreSQL mock dumpall"
  echo "CREATE DATABASE windmill;"
  exit 0
fi
exit 0
EOF
chmod +x "${MOCK_BK_DOCKER}/docker"

# Test Case 5.1 & 5.2: Run daily backup and verify pg_dumpall.sql included, excluded paths omitted, and GFS promotion
PATH="${MOCK_BK_DOCKER}:${PATH}" \
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
BACKUP_LOG_FILE=/tmp/test_backup.log \
RESTIC_REPOSITORY=/tmp/test_r2_repo \
RESTIC_PASSWORD=test-restic-secret \
BACKUP_KEEP_DAILY=2 \
  /tmp/test_srv/infra/backup/run-backup.sh daily >/tmp/out_i_run.log 2>&1
RC_I_RUN=$?
if [[ "$RC_I_RUN" -ne 0 ]]; then
  echo "--- /tmp/out_i_run.log ---"
  cat /tmp/out_i_run.log
fi
assert_ok "run-backup.sh daily executes encrypted snapshot cleanly" test "$RC_I_RUN" -eq 0

RESTIC_LIST="/tmp/restic_files.log"
RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  restic ls latest >"$RESTIC_LIST"
assert_grep "Snapshot includes /srv/infra/.env" '/tmp/test_srv/infra/\.env$' "$RESTIC_LIST"
assert_grep "Snapshot includes pg_dumpall.sql" '/backup/\.staging/pg_dumpall\.sql$' "$RESTIC_LIST"
assert_grep "Snapshot includes traefik middlewares.yml" '/tmp/test_srv/traefik/dynamic/middlewares\.yml$' "$RESTIC_LIST"
assert_grep "Snapshot includes traefik docker-compose.yml" '/tmp/test_srv/traefik/docker-compose\.yml$' "$RESTIC_LIST"
assert_grep "Snapshot includes prometheus.yml" '/tmp/test_srv/infra/prometheus/prometheus\.yml$' "$RESTIC_LIST"
assert_grep "Snapshot includes prometheus docker-compose.yml" '/tmp/test_srv/infra/prometheus/docker-compose\.yml$' "$RESTIC_LIST"
assert_not_grep "Snapshot excludes /srv/openbot" '/tmp/test_srv/openbot/' "$RESTIC_LIST"
assert_not_grep "Snapshot excludes /srv/data/redis" '/tmp/test_srv/data/redis/' "$RESTIC_LIST"
assert_not_grep "Snapshot excludes /srv/infra/prometheus/data" '/tmp/test_srv/infra/prometheus/data/' "$RESTIC_LIST"

# Run 2 more daily backups with BACKUP_KEEP_DAILY=2 -> keeps 2 newest dailies
sleep 1
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  BACKUP_KEEP_DAILY=2 /tmp/test_srv/infra/backup/run-backup.sh daily >/dev/null 2>&1
sleep 1
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  BACKUP_KEEP_DAILY=2 /tmp/test_srv/infra/backup/run-backup.sh daily >/dev/null 2>&1

DAILY_COUNT="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag daily --json | python3 -c 'import json,sys; d=json.load(sys.stdin) or []; print(len(d))')"
assert_ok "Daily retention keeps exactly BACKUP_KEEP_DAILY=2 snapshots" test "$DAILY_COUNT" -eq 2

OLDEST_DAILY_TIME="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag daily --json | python3 -c 'import json,sys; d=sorted(json.load(sys.stdin) or [], key=lambda s: s.get("time","")); print(d[0]["time"])')"

# Promote oldest daily -> weekly (restic tag preserves time/tree with a new immutable snapshot ID)
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  BACKUP_KEEP_WEEKLY=2 /tmp/test_srv/infra/backup/run-backup.sh weekly >/dev/null 2>&1
assert_ok "run-backup.sh weekly exits 0" test "$?" -eq 0

WEEKLY_TIMES="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag weekly --json | python3 -c 'import json,sys; d=json.load(sys.stdin) or []; print("\n".join(s["time"] for s in d))')"
DAILY_AFTER_WEEKLY="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag daily --json | python3 -c 'import json,sys; d=json.load(sys.stdin) or []; print(len(d))')"
assert_ok "Weekly promotion moved oldest daily snapshot to weekly tag" grep -Fxq "$OLDEST_DAILY_TIME" <<<"$WEEKLY_TIMES"
assert_ok "Weekly promotion removed daily tag from promoted snapshot (1 daily left)" test "$DAILY_AFTER_WEEKLY" -eq 1

# Promote another daily -> weekly, then promote oldest weekly -> monthly
sleep 1
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  BACKUP_KEEP_DAILY=2 /tmp/test_srv/infra/backup/run-backup.sh daily >/dev/null 2>&1
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  BACKUP_KEEP_WEEKLY=2 /tmp/test_srv/infra/backup/run-backup.sh weekly >/dev/null 2>&1

OLDEST_WEEKLY_TIME="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag weekly --json | python3 -c 'import json,sys; d=sorted(json.load(sys.stdin) or [], key=lambda s: s.get("time","")); print(d[0]["time"])')"
PATH="${MOCK_BK_DOCKER}:${PATH}" SRV_ROOT=/tmp/test_srv ENV_FILE=/tmp/test_srv/infra/.env \
  BACKUP_LOG_FILE=/tmp/test_backup.log RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret \
  /tmp/test_srv/infra/backup/run-backup.sh monthly >/dev/null 2>&1
assert_ok "run-backup.sh monthly exits 0" test "$?" -eq 0

MONTHLY_TIMES="$(RESTIC_REPOSITORY=/tmp/test_r2_repo RESTIC_PASSWORD=test-restic-secret restic snapshots --tag monthly --json | python3 -c 'import json,sys; d=json.load(sys.stdin) or []; print("\n".join(s["time"] for s in d))')"
assert_ok "Monthly promotion moved oldest weekly snapshot to monthly tag" grep -Fxq "$OLDEST_WEEKLY_TIME" <<<"$MONTHLY_TIMES"

# Test Case 5.3a: 4 GiB -> 3 GiB monthly-only size guard prunes oldest monthly snapshots until <= 3 GiB
MOCK_RESTIC_CAP="/tmp/mock_restic_cap"
rm -rf "$MOCK_RESTIC_CAP" /tmp/mock_cap_size /tmp/mock_cap_monthlies /tmp/mock_restic_calls.log /tmp/test_backup_cap.log
mkdir -p "$MOCK_RESTIC_CAP"
: > /tmp/mock_restic_calls.log
printf '4831838208\n' > /tmp/mock_cap_size
printf 'month_old_1 2026-01-01T01:00:00Z\nmonth_mid_2 2026-02-01T01:00:00Z\nmonth_new_3 2026-03-01T01:00:00Z\n' > /tmp/mock_cap_monthlies

cat > "${MOCK_RESTIC_CAP}/restic" <<'EOF'
#!/usr/bin/env bash
echo "restic $*" >> /tmp/mock_restic_calls.log
case "${1:-}" in
  stats)
    sz="$(cat /tmp/mock_cap_size 2>/dev/null || echo 0)"
    printf '{"total_size": %s, "total_file_count": 42}\n' "$sz"
    exit 0
    ;;
  snapshots)
    if [[ "$*" == *"--tag monthly"* ]]; then
      python3 - <<'PY'
import json
out = []
try:
    with open("/tmp/mock_cap_monthlies") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            sid, ts = line.split(" ", 1)
            out.append({"id": sid, "time": ts, "tags": ["monthly"]})
except FileNotFoundError:
    pass
print(json.dumps(out))
PY
    elif [[ "$*" == *"--tag weekly"* ]]; then
      echo '[{"id":"week_1","time":"2026-03-20T23:00:00Z","tags":["weekly"]}]'
    else
      echo '[]'
    fi
    exit 0
    ;;
  forget)
    # Single-snapshot monthly prune: restic forget <id> --prune
    if [[ "${2:-}" != --* ]]; then
      target_id="${2}"
      grep -v "^${target_id} " /tmp/mock_cap_monthlies > /tmp/mock_cap_monthlies.tmp 2>/dev/null || true
      mv /tmp/mock_cap_monthlies.tmp /tmp/mock_cap_monthlies
      sz="$(cat /tmp/mock_cap_size 2>/dev/null || echo 0)"
      new_sz=$((sz - 1073741824))
      if [[ "$new_sz" -lt 0 ]]; then new_sz=0; fi
      printf '%s\n' "$new_sz" > /tmp/mock_cap_size
    fi
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "${MOCK_RESTIC_CAP}/restic"

OUT_I_CAP_A="/tmp/out_i_cap_a.log"
PATH="${MOCK_RESTIC_CAP}:${MOCK_BK_DOCKER}:${PATH}" \
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
BACKUP_LOG_FILE=/tmp/test_backup_cap.log \
RESTIC_REPOSITORY=/tmp/test_r2_repo \
RESTIC_PASSWORD=test-restic-secret \
R2_MAX_GB=4 \
R2_PRUNE_TARGET_GB=3 \
  /tmp/test_srv/infra/backup/run-backup.sh monthly >"$OUT_I_CAP_A" 2>&1
RC_CAP_A=$?
assert_ok "4->3 GiB cap guard exits 0 after pruning oldest monthly snapshots" test "$RC_CAP_A" -eq 0
assert_grep "Cap guard pruned oldest monthly (month_old_1)" '^restic forget month_old_1 --prune$' /tmp/mock_restic_calls.log
assert_grep "Cap guard pruned second oldest monthly (month_mid_2)" '^restic forget month_mid_2 --prune$' /tmp/mock_restic_calls.log
assert_not_grep "Cap guard stopped before pruning month_new_3 once <= 3 GiB" 'forget month_new_3' /tmp/mock_restic_calls.log
assert_not_grep "Cap guard never pruned daily/weekly snapshots" 'forget --keep-daily' /tmp/mock_restic_calls.log

# Test Case 5.3b: Exceeds 4 GiB with zero monthly snapshots -> logs CRITICAL, exits 1, preserves daily/weekly
: > /tmp/mock_restic_calls.log
: > /tmp/mock_cap_monthlies
: > /tmp/test_backup_cap.log
printf '4831838208\n' > /tmp/mock_cap_size

OUT_I_CAP_B="/tmp/out_i_cap_b.log"
PATH="${MOCK_RESTIC_CAP}:${MOCK_BK_DOCKER}:${PATH}" \
SRV_ROOT=/tmp/test_srv \
ENV_FILE=/tmp/test_srv/infra/.env \
BACKUP_LOG_FILE=/tmp/test_backup_cap.log \
RESTIC_REPOSITORY=/tmp/test_r2_repo \
RESTIC_PASSWORD=test-restic-secret \
R2_MAX_GB=4 \
R2_PRUNE_TARGET_GB=3 \
  /tmp/test_srv/infra/backup/run-backup.sh monthly >"$OUT_I_CAP_B" 2>&1
RC_CAP_B=$?
assert_ok "4 GiB cap guard exits 1 when > 4 GiB and no monthly snapshots remain" test "$RC_CAP_B" -eq 1
assert_grep "4 GiB cap guard logs CRITICAL when no monthly snapshots remain" '\[CRITICAL\]' /tmp/test_backup_cap.log
assert_not_grep "4 GiB cap guard does NOT forget daily/weekly when monthly exhausted" '^restic forget ' /tmp/mock_restic_calls.log

# Test Case 5.4a: R2 Auth — partial env + interactive terminal prompt for missing fields only
rm -rf /tmp/test_r2_auth_a /tmp/mock_r2_auth_bin
mkdir -p /tmp/test_r2_auth_a/infra /tmp/mock_r2_auth_bin
cp /work/vps/.env.example /tmp/test_r2_auth_a/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=preset_pw_123|' /tmp/test_r2_auth_a/infra/.env
chmod 600 /tmp/test_r2_auth_a/infra/.env

cat > /tmp/mock_r2_auth_bin/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $* KEY=${AWS_ACCESS_KEY_ID:-} REPO=${RESTIC_REPOSITORY:-}" >> /tmp/test_r2_auth_a/restic.log
if [[ "${1:-}" == "snapshots" ]]; then
  exit 1
elif [[ "${1:-}" == "init" ]]; then
  if [[ "${AWS_ACCESS_KEY_ID:-}" == "bad_key" ]]; then
    exit 1
  fi
  exit 0
fi
exit 0
EOF
chmod +x /tmp/mock_r2_auth_bin/restic

OUT_I_AUTH_A="/tmp/out_i_auth_a.log"
PATH="/tmp/mock_r2_auth_bin:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_a \
ENV_FILE=/tmp/test_r2_auth_a/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_a/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_a/backup.log \
ENABLE_R2_BACKUP=yes \
R2_ACCOUNT_ID=env_acc \
R2_BUCKET=env_bkt \
  bash -c 'printf "y\nkey_from_tty\nsec_from_tty\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >"$OUT_I_AUTH_A" 2>&1
assert_ok "5.4a: Partial env + interactive R2 auth exits 0" test "$?" -eq 0
assert_grep "5.4a: Persisted R2_ACCOUNT_ID=env_acc" '^R2_ACCOUNT_ID=env_acc$' /tmp/test_r2_auth_a/infra/.env
assert_grep "5.4a: Persisted R2_BUCKET=env_bkt" '^R2_BUCKET=env_bkt$' /tmp/test_r2_auth_a/infra/.env
assert_grep "5.4a: Persisted R2_ACCESS_KEY_ID=key_from_tty" '^R2_ACCESS_KEY_ID=key_from_tty$' /tmp/test_r2_auth_a/infra/.env
assert_grep "5.4a: Persisted R2_SECRET_ACCESS_KEY=sec_from_tty" '^R2_SECRET_ACCESS_KEY=sec_from_tty$' /tmp/test_r2_auth_a/infra/.env
assert_ok "5.4a: .env remains chmod 600" test "$(stat -c '%a' /tmp/test_r2_auth_a/infra/.env)" = "600"
assert_grep "5.4a: restic init ran with combined env + tty credentials" 'restic init KEY=key_from_tty REPO=s3:https://env_acc\.r2\.cloudflarestorage\.com/env_bkt' /tmp/test_r2_auth_a/restic.log

# Test Case 5.4b: R2 Auth — interactive retry after failed restic init lets user fix typo
rm -rf /tmp/test_r2_auth_b
mkdir -p /tmp/test_r2_auth_b/infra
cp /work/vps/.env.example /tmp/test_r2_auth_b/infra/.env
sed -i 's|^R2_BUCKET=.*|R2_BUCKET=|' /tmp/test_r2_auth_b/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=preset_pw_456|' /tmp/test_r2_auth_b/infra/.env
chmod 600 /tmp/test_r2_auth_b/infra/.env

OUT_I_AUTH_B="/tmp/out_i_auth_b.log"
PATH="/tmp/mock_r2_auth_bin:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_b \
ENV_FILE=/tmp/test_r2_auth_b/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_b/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_b/backup.log \
ENABLE_R2_BACKUP=yes \
  bash -c 'printf "y\nacc1\nbkt1\nbad_key\nbad_sec\ny\nacc1\nbkt1\ngood_key\ngood_sec\n\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >"$OUT_I_AUTH_B" 2>&1
assert_ok "5.4b: Interactive retry after failed restic init exits 0" test "$?" -eq 0
assert_grep "5.4b: Retried and persisted R2_ACCESS_KEY_ID=good_key" '^R2_ACCESS_KEY_ID=good_key$' /tmp/test_r2_auth_b/infra/.env
assert_grep "5.4b: Retried and persisted R2_SECRET_ACCESS_KEY=good_sec" '^R2_SECRET_ACCESS_KEY=good_sec$' /tmp/test_r2_auth_b/infra/.env

# Test Case 5.4c: R2 Auth — rejects cfat_ API token in R2_ACCOUNT_ID before calling restic, recovers on retry
rm -rf /tmp/test_r2_auth_c /tmp/mock_r2_auth_bin_c
mkdir -p /tmp/test_r2_auth_c/infra /tmp/mock_r2_auth_bin_c
cp /work/vps/.env.example /tmp/test_r2_auth_c/infra/.env
sed -i 's|^R2_BUCKET=.*|R2_BUCKET=|' /tmp/test_r2_auth_c/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=preset_pw_789|' /tmp/test_r2_auth_c/infra/.env
chmod 600 /tmp/test_r2_auth_c/infra/.env
: > /tmp/test_r2_auth_c/restic.log

cat > /tmp/mock_r2_auth_bin_c/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $* KEY=${AWS_ACCESS_KEY_ID:-} REPO=${RESTIC_REPOSITORY:-}" >> /tmp/test_r2_auth_c/restic.log
if [[ "${1:-}" == "snapshots" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x /tmp/mock_r2_auth_bin_c/restic

OUT_I_AUTH_C="/tmp/out_i_auth_c.log"
PATH="/tmp/mock_r2_auth_bin_c:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_c \
ENV_FILE=/tmp/test_r2_auth_c/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_c/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_c/backup.log \
ENABLE_R2_BACKUP=yes \
  bash -c 'printf "y\ncfat_FakeTokenValue12345\nbkt1\n0123456789abcdef0123456789abcdef\nsec1\ny\n0123456789abcdef0123456789abcdef\nbkt1\n0123456789abcdef0123456789abcdef\nsec1\n\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >"$OUT_I_AUTH_C" 2>&1
assert_ok "5.4c: cfat_ token rejected then retried with valid Account ID exits 0" test "$?" -eq 0
assert_grep "5.4c: Reports clear cfat_ token error" 'looks like a Cloudflare API Token' "$OUT_I_AUTH_C"
assert_grep "5.4c: Persisted valid R2_ACCOUNT_ID after retry" '^R2_ACCOUNT_ID=0123456789abcdef0123456789abcdef$' /tmp/test_r2_auth_c/infra/.env
assert_not_grep "5.4c: Did not invoke restic with cfat_ subdomain" 'cfat_FakeTokenValue12345' /tmp/test_r2_auth_c/restic.log

# Test Case 5.4d: R2 Auth — normalizes pasted full R2 endpoint URL to 32-char Account ID
rm -rf /tmp/test_r2_auth_d
mkdir -p /tmp/test_r2_auth_d/infra /tmp/mock_r2_auth_bin_d
cp /work/vps/.env.example /tmp/test_r2_auth_d/infra/.env
sed -i 's|^R2_BUCKET=.*|R2_BUCKET=|' /tmp/test_r2_auth_d/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=preset_pw_url|' /tmp/test_r2_auth_d/infra/.env
chmod 600 /tmp/test_r2_auth_d/infra/.env

cat > /tmp/mock_r2_auth_bin_d/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $* KEY=${AWS_ACCESS_KEY_ID:-} REPO=${RESTIC_REPOSITORY:-}" >> /tmp/test_r2_auth_d/restic.log
if [[ "${1:-}" == "snapshots" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x /tmp/mock_r2_auth_bin_d/restic

OUT_I_AUTH_D="/tmp/out_i_auth_d.log"
PATH="/tmp/mock_r2_auth_bin_d:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_d \
ENV_FILE=/tmp/test_r2_auth_d/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_d/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_d/backup.log \
ENABLE_R2_BACKUP=yes \
  bash -c 'printf "y\nhttps://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/vps-onboard-backups\nvps-onboard-backups\n0123456789abcdef0123456789abcdef\nsec1\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >"$OUT_I_AUTH_D" 2>&1
assert_ok "5.4d: Full R2 URL pasted for Account ID exits 0" test "$?" -eq 0
assert_grep "5.4d: Normalized R2_ACCOUNT_ID in .env" '^R2_ACCOUNT_ID=0123456789abcdef0123456789abcdef$' /tmp/test_r2_auth_d/infra/.env
assert_grep "5.4d: Built normalized RESTIC_REPOSITORY" 'restic init KEY=0123456789abcdef0123456789abcdef REPO=s3:https://0123456789abcdef0123456789abcdef\.r2\.cloudflarestorage\.com/vps-onboard-backups' /tmp/test_r2_auth_d/restic.log

# Test Case 5.4e: R2 Auth — detects 32-char non-hex typo (e.g. O vs 0) in R2_ACCESS_KEY_ID before calling restic
rm -rf /tmp/test_r2_auth_e
mkdir -p /tmp/test_r2_auth_e/infra /tmp/mock_r2_auth_bin_e
cp /work/vps/.env.example /tmp/test_r2_auth_e/infra/.env
sed -i 's|^R2_BUCKET=.*|R2_BUCKET=|' /tmp/test_r2_auth_e/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=preset_pw_hex|' /tmp/test_r2_auth_e/infra/.env
chmod 600 /tmp/test_r2_auth_e/infra/.env
: > /tmp/test_r2_auth_e/restic.log

cat > /tmp/mock_r2_auth_bin_e/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $* KEY=${AWS_ACCESS_KEY_ID:-} REPO=${RESTIC_REPOSITORY:-}" >> /tmp/test_r2_auth_e/restic.log
if [[ "${1:-}" == "snapshots" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x /tmp/mock_r2_auth_bin_e/restic

OUT_I_AUTH_E="/tmp/out_i_auth_e.log"
PATH="/tmp/mock_r2_auth_bin_e:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_e \
ENV_FILE=/tmp/test_r2_auth_e/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_e/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_e/backup.log \
ENABLE_R2_BACKUP=yes \
  bash -c 'printf "y\n0123456789abcdef0123456789abcdef\nbkt1\nObc407279a3563200571e8a0aeb69ef0\nsec1\ny\n0123456789abcdef0123456789abcdef\nbkt1\n0bc407279a3563200571e8a0aeb69ef0\nsec1\n\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >"$OUT_I_AUTH_E" 2>&1
assert_ok "5.4e: Non-hex Access Key typo rejected then retried with valid hex exits 0" test "$?" -eq 0
assert_grep "5.4e: Reports O vs 0 non-hex hint" 'non-hex characters' "$OUT_I_AUTH_E"
assert_grep "5.4e: Persisted corrected R2_ACCESS_KEY_ID" '^R2_ACCESS_KEY_ID=0bc407279a3563200571e8a0aeb69ef0$' /tmp/test_r2_auth_e/infra/.env
assert_not_grep "5.4e: Never invoked restic with non-hex key" 'Obc407279a3563200571e8a0aeb69ef0' /tmp/test_r2_auth_e/restic.log

# Test Case 5.4f: R2 Auth — fatal TLS handshake failure on snapshots aborts immediately without calling restic init
rm -rf /tmp/test_r2_auth_f
mkdir -p /tmp/test_r2_auth_f/infra /tmp/mock_r2_auth_bin_f
cp /work/vps/.env.example /tmp/test_r2_auth_f/infra/.env
chmod 600 /tmp/test_r2_auth_f/infra/.env

cat > /tmp/mock_r2_auth_bin_f/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $*" >> /tmp/test_r2_auth_f/restic.log
if [[ "${1:-}" == "snapshots" ]]; then
  echo 'Fatal: unable to open repository: remote error: tls: handshake failure' >&2
  exit 1
fi
exit 0
EOF
chmod +x /tmp/mock_r2_auth_bin_f/restic

OUT_I_AUTH_F="/tmp/out_i_auth_f.log"
PATH="/tmp/mock_r2_auth_bin_f:${PATH}" \
SRV_ROOT=/tmp/test_r2_auth_f \
ENV_FILE=/tmp/test_r2_auth_f/infra/.env \
BACKUP_DIR=/tmp/test_r2_auth_f/infra/backup \
BACKUP_LOG_FILE=/tmp/test_r2_auth_f/backup.log \
ENABLE_R2_BACKUP=yes \
R2_ACCOUNT_ID=0123456789abcdef0123456789abcdef \
R2_BUCKET=vps-onboard-backups \
R2_ACCESS_KEY_ID=0bc407279a3563200571e8a0aeb69ef0 \
R2_SECRET_ACCESS_KEY=sec1 \
RESTIC_PASSWORD=preset_pw_tls \
  /work/vps/install.sh --phase 5 --only restic --non-interactive >"$OUT_I_AUTH_F" 2>&1
assert_ok "5.4f: Non-interactive run continues after fatal TLS failure" test "$?" -eq 0
assert_grep "5.4f: Reports TLS diagnostic hint" 'TLS handshake to R2 failed' "$OUT_I_AUTH_F"
assert_not_grep "5.4f: Did not run restic init after fatal TLS handshake error" '^restic init$' /tmp/test_r2_auth_f/restic.log

# ---------------------------------------------------------------------------
# Suite J: Section 7.6 — Phase 6 Optional Agents CLI & Automated-Skip Verification
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite J: Section 7.6 (Phase 6 Agents CLI & Auto-Skip) ==="
CLI_CALLS_LOG="/tmp/mock_cli_calls.log"
: > "$CLI_CALLS_LOG"
chmod 666 "$CLI_CALLS_LOG"
rm -f /home/deploy/.local/bin/agy /home/deploy/.local/bin/claude /home/deploy/.local/bin/herdr /home/deploy/.local/bin/tokless /usr/local/bin/codex

# Test Case 6.1a: --non-interactive auto-skips Phase 6 (ENABLE_AGENTS_CLI=ask)
OUT_J_NONINT="/tmp/out_j_nonint.log"
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG}" \
  /work/vps/install.sh --phase 6 --non-interactive >"$OUT_J_NONINT" 2>&1
assert_ok "Phase 6 --non-interactive exits 0" test "$?" -eq 0
assert_grep "Phase 6 --non-interactive skips optional Agents CLI" '\[SKIP\] Optional Agents CLI' "$OUT_J_NONINT"
assert_ok "Phase 6 --non-interactive invoked zero installers" test ! -s "$CLI_CALLS_LOG"

# Test Case 6.1b: --skip-agents-cli unconditionally skips even when ENABLE_AGENTS_CLI=yes
OUT_J_SKIPFLAG="/tmp/out_j_skipflag.log"
ENABLE_AGENTS_CLI=yes INSTALL_CLI_AGY=yes \
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG}" \
  /work/vps/install.sh --phase 6 --skip-agents-cli --non-interactive >"$OUT_J_SKIPFLAG" 2>&1
assert_ok "Phase 6 --skip-agents-cli exits 0" test "$?" -eq 0
assert_grep "Phase 6 --skip-agents-cli logs explicit skip" 'skipped \(--skip-agents-cli\)' "$OUT_J_SKIPFLAG"
assert_ok "Phase 6 --skip-agents-cli invoked zero installers" test ! -s "$CLI_CALLS_LOG"

# Test Case 6.1c: ENABLE_AGENTS_CLI=no skips persistently even in interactive mode
OUT_J_NO="/tmp/out_j_no.log"
ENABLE_AGENTS_CLI=no \
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG}" \
  /work/vps/install.sh --phase 6 --force-interactive >"$OUT_J_NO" 2>&1
assert_ok "Phase 6 ENABLE_AGENTS_CLI=no exits 0" test "$?" -eq 0
assert_ok "Phase 6 ENABLE_AGENTS_CLI=no invoked zero installers" test ! -s "$CLI_CALLS_LOG"

# Test Case 6.2: Interactive per-tool select/skip (Agy=y, Codex=n, Claude=y, herdr=n, tokless=y)
OUT_J_INT="/tmp/out_j_int.log"
ENABLE_AGENTS_CLI=ask \
INSTALL_CLI_AGY=ask \
INSTALL_CLI_CODEX=ask \
INSTALL_CLI_CLAUDE=ask \
INSTALL_CLI_HERDR=ask \
INSTALL_CLI_TOKLESS=ask \
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG} && mkdir -p \$HOME/.local/bin && printf '#!/bin/sh\necho agy\n' > \$HOME/.local/bin/agy && chmod +x \$HOME/.local/bin/agy" \
CLI_CODEX_INSTALL_CMD="echo codex >> ${CLI_CALLS_LOG} && printf '#!/bin/sh\necho codex\n' > /usr/local/bin/codex && chmod +x /usr/local/bin/codex" \
CLI_CLAUDE_INSTALL_CMD="echo claude >> ${CLI_CALLS_LOG} && mkdir -p \$HOME/.local/bin && printf '#!/bin/sh\necho claude\n' > \$HOME/.local/bin/claude && chmod +x \$HOME/.local/bin/claude" \
CLI_HERDR_INSTALL_CMD="echo herdr >> ${CLI_CALLS_LOG} && mkdir -p \$HOME/.local/bin && printf '#!/bin/sh\necho herdr\n' > \$HOME/.local/bin/herdr && chmod +x \$HOME/.local/bin/herdr" \
CLI_TOKLESS_INSTALL_CMD="echo tokless >> ${CLI_CALLS_LOG} && mkdir -p \$HOME/.local/bin && printf '#!/bin/sh\necho tokless\n' > \$HOME/.local/bin/tokless && chmod +x \$HOME/.local/bin/tokless" \
  bash -c 'printf "y\ny\nn\ny\nn\ny\n" | /work/vps/install.sh --phase 6 --force-interactive' >"$OUT_J_INT" 2>&1
assert_ok "Phase 6 interactive per-tool run exits 0" test "$?" -eq 0
assert_ok "Agy installed for deploy user" test -x /home/deploy/.local/bin/agy
assert_ok "Claude Code installed for deploy user" test -x /home/deploy/.local/bin/claude
assert_ok "tokless installed for deploy user" test -x /home/deploy/.local/bin/tokless
assert_ok "Codex skipped as requested" test ! -f /usr/local/bin/codex
assert_ok "herdr skipped as requested" test ! -f /home/deploy/.local/bin/herdr
assert_grep "deploy .bashrc exports ~/.local/bin on PATH" '\.local/bin' /home/deploy/.bashrc
assert_ok "Exactly 3 selected installers ran" test "$(wc -l < "$CLI_CALLS_LOG")" -eq 3

# Idempotent re-run: agy, claude, tokless log [OK] and are not re-installed
OUT_J_RE="/tmp/out_j_re.log"
ENABLE_AGENTS_CLI=ask \
INSTALL_CLI_AGY=ask \
INSTALL_CLI_CODEX=ask \
INSTALL_CLI_CLAUDE=ask \
INSTALL_CLI_HERDR=ask \
INSTALL_CLI_TOKLESS=ask \
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG}" \
CLI_CODEX_INSTALL_CMD="echo codex >> ${CLI_CALLS_LOG}" \
CLI_CLAUDE_INSTALL_CMD="echo claude >> ${CLI_CALLS_LOG}" \
CLI_HERDR_INSTALL_CMD="echo herdr >> ${CLI_CALLS_LOG}" \
CLI_TOKLESS_INSTALL_CMD="echo tokless >> ${CLI_CALLS_LOG}" \
  bash -c 'printf "y\nn\nn\nn\nn\nn\n" | /work/vps/install.sh --phase 6 --force-interactive' >"$OUT_J_RE" 2>&1
assert_grep "Re-run logs [OK] for already-installed Agy" '\[OK\] Agy \(Antigravity CLI\) \(agy\) — already installed\.' "$OUT_J_RE"
assert_grep "Re-run logs [OK] for already-installed Claude Code" '\[OK\] Claude Code \(claude\) — already installed\.' "$OUT_J_RE"
assert_grep "Re-run logs [OK] for already-installed tokless" '\[OK\] tokless \(tokless\) — already installed\.' "$OUT_J_RE"
assert_ok "Re-run did not re-invoke already-installed installers" test "$(wc -l < "$CLI_CALLS_LOG")" -eq 3

# Test Case 6.3: Tokless post-install recovery & su -P PTY support
assert_grep "01_agents_cli.sh implements su -P PTY helper" '_agents_cli_su_supports_pty' /work/vps/phases/phase6/01_agents_cli.sh
assert_grep "01_agents_cli.sh invokes su -P when PTY supported" 'su -P -' /work/vps/phases/phase6/01_agents_cli.sh
rm -f /home/deploy/.local/bin/tokless
OUT_J_TOKLESS="/tmp/out_j_tokless.log"
ENABLE_AGENTS_CLI=yes \
INSTALL_CLI_AGY=no \
INSTALL_CLI_CODEX=no \
INSTALL_CLI_CLAUDE=no \
INSTALL_CLI_HERDR=no \
INSTALL_CLI_TOKLESS=yes \
CLI_TOKLESS_INSTALL_CMD="mkdir -p \$HOME/.local/bin && printf '#!/bin/sh\necho tokless-configured\n' > \$HOME/.local/bin/tokless && chmod +x \$HOME/.local/bin/tokless && exit 1" \
  bash -c 'printf "n\nn\ny\n" | /work/vps/install.sh --phase 6 --only agents-cli --force-interactive' >"$OUT_J_TOKLESS" 2>&1
assert_ok "Tokless post-install recovery exits 0" test "$?" -eq 0
assert_grep "Tokless post-install recovery detects installed binary" 'binary was installed, but its post-install interactive setup did not finish cleanly' "$OUT_J_TOKLESS"
assert_grep "Tokless post-install recovery runs tokless directly and succeeds" '\[OK\] tokless \(tokless\) configured\.' "$OUT_J_TOKLESS"

# ---------------------------------------------------------------------------
# Suite K: Reconfiguration Prompts & Safe Cleanup of Older Files/Archives
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite K: Reconfiguration & Safe Cleanup ==="

# K1a: Reconfigure already-configured hostname interactively
OUT_K1_HOST="/tmp/out_k1_host.log"
HOSTNAME_FILE=/tmp/test_hostname \
HOSTS_FILE=/tmp/test_hosts \
ENV_FILE=/tmp/test_host.env \
VPS_ARCHIVE_DIR=/tmp/test_k_archives \
  bash -c 'printf "y\nvps-prod-02\n" | /work/vps/install.sh --phase 1 --only hostname --force-interactive' >"$OUT_K1_HOST" 2>&1
assert_ok "K1a: Hostname interactive reconfiguration exits 0" test "$?" -eq 0
assert_grep "K1a: Hostname updated to vps-prod-02" '^vps-prod-02$' /tmp/test_hostname
assert_grep "K1a: /etc/hosts updated to vps-prod-02" '^127\.0\.1\.1 vps-prod-02$' /tmp/test_hosts
assert_grep "K1a: .env updated to VPS_HOSTNAME=vps-prod-02" '^VPS_HOSTNAME=vps-prod-02$' /tmp/test_host.env

# K1b: Reconfigure already-configured timezone interactively
OUT_K1_TZ="/tmp/out_k1_tz.log"
ENV_FILE=/tmp/tz_test.env \
  bash -c 'printf "y\nUTC\n" | /work/vps/install.sh --phase 1 --only timezone --force-interactive' >"$OUT_K1_TZ" 2>&1
assert_ok "K1b: Timezone interactive reconfiguration exits 0" test "$?" -eq 0
assert_grep "K1b: /etc/timezone updated to UTC" '^UTC$' /etc/timezone
assert_grep "K1b: .env updated to VPS_TIMEZONE=UTC" '^VPS_TIMEZONE=UTC$' /tmp/tz_test.env

# K1c: Reconfigure already-active 1x RAM swap interactively -> resize to 1/2 RAM
OUT_K1_SWAP="/tmp/out_k1_swap.log"
PATH="${MOCK_SWAP}:${PATH}" \
MEMINFO_FILE=/tmp/test_meminfo \
SWAPFILE_PATH=/tmp/test_swapfile \
FSTAB_FILE=/tmp/test_fstab_swap \
SYSCTL_SWAP_FILE=/tmp/test_sysctl_swap.conf \
SWAP_SKIP_SPACE_CHECK=1 \
VPS_ARCHIVE_DIR=/tmp/test_k_archives \
  bash -c 'printf "y\n2\n\n" | /work/vps/install.sh --only swap --force-interactive' >"$OUT_K1_SWAP" 2>&1
assert_ok "K1c: Swap interactive reconfiguration exits 0" test "$?" -eq 0
assert_grep "K1c: Swap resized from 8192 to 4096 MiB" '4096 MiB' "$OUT_K1_SWAP"
assert_ok "K1c: fstab still has exactly 1 swap entry" test "$(grep -c '/tmp/test_swapfile' /tmp/test_fstab_swap)" -eq 1

# K1d: Reconfigure/reinstall already-installed Phase 6 CLI tool (agy)
OUT_K1_CLI="/tmp/out_k1_cli.log"
ENABLE_AGENTS_CLI=ask \
INSTALL_CLI_AGY=ask \
INSTALL_CLI_CODEX=ask \
INSTALL_CLI_CLAUDE=ask \
INSTALL_CLI_HERDR=ask \
INSTALL_CLI_TOKLESS=ask \
CLI_AGY_INSTALL_CMD="echo agy >> ${CLI_CALLS_LOG}" \
CLI_CODEX_INSTALL_CMD="echo codex >> ${CLI_CALLS_LOG}" \
CLI_CLAUDE_INSTALL_CMD="echo claude >> ${CLI_CALLS_LOG}" \
CLI_HERDR_INSTALL_CMD="echo herdr >> ${CLI_CALLS_LOG}" \
CLI_TOKLESS_INSTALL_CMD="echo tokless >> ${CLI_CALLS_LOG}" \
  bash -c 'printf "y\ny\nn\nn\nn\nn\n" | /work/vps/install.sh --phase 6 --force-interactive' >"$OUT_K1_CLI" 2>&1
assert_ok "K1d: Phase 6 reinstall of agy exits 0" test "$?" -eq 0
assert_ok "K1d: Agy installer re-invoked (total calls = 4)" test "$(wc -l < "$CLI_CALLS_LOG")" -eq 4

# K2: Traefik reconfiguration (Hostinger DNS-01 -> Tailscale MagicDNS) & safe cleanup
OUT_K2="/tmp/out_k2_traefik.log"
rm -rf /tmp/test_k2_systemd
PATH="/tmp/mock_ts_dns_bin:${MOCK_DOCKER}:${PATH}" \
TAILSCALE_IP=100.80.90.100 \
ENV_FILE=/tmp/test_hst_master.env \
TRAEFIK_DIR=/tmp/srv/traefik_hst \
TRAEFIK_ENV_FILE=/tmp/srv/traefik_hst/.env \
TRAEFIK_SKIP_DEFAULT_PATHS=1 \
SYSTEMD_UNIT_DIR=/tmp/test_k2_systemd \
VPS_ARCHIVE_DIR=/tmp/test_k_archives \
  bash -c 'printf "y\n1\nn\n" | /work/vps/install.sh --only traefik --force-interactive' >"$OUT_K2" 2>&1
assert_ok "K2: Traefik interactive reconfiguration exits 0" test "$?" -eq 0
assert_grep "K2: BASE_DOMAIN updated to Tailscale MagicDNS" '^BASE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_hst_master.env
assert_grep "K2: PIHOLE_DOMAIN propagated to MagicDNS" '^PIHOLE_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_hst_master.env
assert_grep "K2: WINDMILL_DOMAIN propagated to MagicDNS" '^WINDMILL_DOMAIN=hostinger-7f\.tail12345\.ts\.net$' /tmp/test_hst_master.env
assert_not_grep "K2: Stale HOSTINGER_API_TOKEN cleaned from traefik .env" '^HOSTINGER_API_TOKEN=' /tmp/srv/traefik_hst/.env
assert_ok "K2: Stale .dns-records-synced stamp cleaned" test ! -f /tmp/srv/traefik_hst/.dns-records-synced
assert_ok "K2: acme/acme.json preserved (never deleted)" test -f /tmp/srv/traefik_hst/acme/acme.json
assert_ok "K2: Traefik config archived under VPS_ARCHIVE_DIR/traefik" bash -c 'ls /tmp/test_k_archives/traefik/*.bak >/dev/null 2>&1'

# K3: Prometheus reconfiguration (disable remote_write Basic Auth) & stale secret cleanup
mkdir -p /tmp/test_prom_rw/infra/prometheus/data
echo "keep-tsdb" > /tmp/test_prom_rw/infra/prometheus/data/01KEEPME
OUT_K3="/tmp/out_k3_prom.log"
SRV_ROOT=/tmp/test_prom_rw \
ENV_FILE=/tmp/test_prom_rw/infra/.env \
VPS_ARCHIVE_DIR=/tmp/test_k_archives \
  bash -c 'printf "y\nn\nn\nn\n" | /work/vps/install.sh --phase 3 --only prometheus --force-interactive' >"$OUT_K3" 2>&1
assert_ok "K3: Prometheus interactive reconfiguration exits 0" test "$?" -eq 0
assert_ok "K3: Obsolete remote_write_password file removed" test ! -f /tmp/test_prom_rw/infra/prometheus/remote_write_password
assert_not_grep "K3: remote_write section removed from prometheus.yml" '^remote_write:' /tmp/test_prom_rw/infra/prometheus/prometheus.yml
assert_ok "K3: Prometheus TSDB data/01KEEPME preserved" test -f /tmp/test_prom_rw/infra/prometheus/data/01KEEPME

# K4: Archive pruning & protected path safety
rm -rf /tmp/test_k4_archives /tmp/test_k4_apt
mkdir -p /tmp/test_k4_apt
for _i in 1 2 3 4; do
  UNATTENDED_CONF_FILE=/tmp/test_k4_apt/52vps-onboard-security \
  APT_AUTO_UPGRADES_FILE=/tmp/test_k4_apt/20auto-upgrades \
  VPS_ARCHIVE_DIR=/tmp/test_k4_archives \
  VPS_RECONFIG_KEEP_ARCHIVES=2 \
    bash -c 'printf "y\n\n" | /work/vps/install.sh --phase 1 --only unattended-upgrades --force-interactive' >/dev/null 2>&1
done
assert_ok "K4: Archive pruning keeps at most 2 archives per prefix in VPS_ARCHIVE_DIR/apt" bash -c '
  c1="$(ls /tmp/test_k4_archives/apt/52vps-onboard-security.*.bak 2>/dev/null | wc -l)"
  test "$c1" -ge 1 && test "$c1" -le 2
'
assert_ok "K4: Zero .bak files left inside apt.conf.d drop-in directory" bash -c 'test "$(ls /tmp/test_k4_apt/*.bak* 2>/dev/null | wc -l)" -eq 0'

assert_ok "K4: safe_remove_file refuses protected paths" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  mkdir -p /tmp/prot_srv/data/postgres/pgdata /tmp/prot_srv/traefik/acme /tmp/prot_srv/infra
  touch /tmp/prot_srv/data/postgres/pgdata/base /tmp/prot_srv/traefik/acme/acme.json /tmp/prot_srv/infra/.env
  SRV_ROOT=/tmp/prot_srv ENV_FILE=/tmp/prot_srv/infra/.env
  ! safe_remove_file /tmp/prot_srv/data/postgres/pgdata/base "test" 2>/dev/null &&
  ! safe_remove_file /tmp/prot_srv/traefik/acme/acme.json "test" 2>/dev/null &&
  ! safe_remove_file /tmp/prot_srv/infra/.env "test" 2>/dev/null &&
  test -f /tmp/prot_srv/data/postgres/pgdata/base &&
  test -f /tmp/prot_srv/traefik/acme/acme.json &&
  test -f /tmp/prot_srv/infra/.env
'

# K5: Dry-run reconfigure preview & zero mutations
OUT_K5="/tmp/out_k5_dry.log"
HOSTNAME_FILE=/tmp/test_hostname \
HOSTS_FILE=/tmp/test_hosts \
ENV_FILE=/tmp/test_host.env \
  /work/vps/install.sh --phase 1 --only hostname --dry-run >"$OUT_K5" 2>&1
assert_ok "K5: Dry-run on configured hostname exits 0" test "$?" -eq 0
assert_grep "K5: Dry-run logs Would prompt: Reconfigure Host hostname" 'Would prompt: Reconfigure Host hostname' "$OUT_K5"
assert_grep "K5: Dry-run leaves hostname untouched" '^vps-prod-02$' /tmp/test_hostname

# ---------------------------------------------------------------------------
# Suite L: OpenBot Server Import (Zip, Unzipped Dir, /data, URL, Pasted curl, Security)
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite L: OpenBot Server Import ==="
rm -rf /tmp/test_ob_imports /tmp/test_ob_l1 /tmp/test_ob_l2 /tmp/test_ob_l3 /tmp/test_ob_l4 /tmp/test_ob_l5 /tmp/test_ob_l6 /tmp/mock_ob_docker /tmp/should_not_exist.zip /tmp/pwned_ob /tmp/pwned_zipslip.txt
mkdir -p /tmp/test_ob_imports/unpacked_transfer/agents/a1 /tmp/test_ob_imports/data_src/data /tmp/mock_ob_docker

printf '{"format":"instance-transfer-v1","agents":["a1"]}\n' > /tmp/test_ob_imports/unpacked_transfer/openbot-transfer.json
printf '# Agent 1\n' > /tmp/test_ob_imports/unpacked_transfer/agents/a1/agent.md
printf 'sqlite-dummy-db\n' > /tmp/test_ob_imports/data_src/data/openbot.db
printf '{"theme":"dark"}\n' > /tmp/test_ob_imports/data_src/data/settings.json

python3 - <<'PY'
import os, zipfile

# Create transfer zip
with zipfile.ZipFile("/tmp/test_ob_imports/my-server.zip", "w") as zf:
    zf.write("/tmp/test_ob_imports/unpacked_transfer/openbot-transfer.json", "openbot-transfer.json")
    zf.write("/tmp/test_ob_imports/unpacked_transfer/agents/a1/agent.md", "agents/a1/agent.md")

# Create /data zip
with zipfile.ZipFile("/tmp/test_ob_imports/server-data.zip", "w") as zf:
    zf.write("/tmp/test_ob_imports/data_src/data/openbot.db", "data/openbot.db")
    zf.write("/tmp/test_ob_imports/data_src/data/settings.json", "data/settings.json")

# Create malicious Zip-Slip archive
with zipfile.ZipFile("/tmp/test_ob_imports/evil-zipslip.zip", "w") as zf:
    zf.writestr("../../pwned_zipslip.txt", "evil")
PY

cp /tmp/test_ob_imports/my-server.zip /tmp/test_ob_imports/download_no_ext

# Mock docker for L1 (reports openbot running and CLI supporting 'import')
cat > /tmp/mock_ob_docker/docker <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> /tmp/mock_ob_docker/calls.log
case "${1:-}" in
  compose)
    if [[ "${2:-}" == "version" ]]; then echo "Docker Compose version v5.8.1"; fi
    exit 0
    ;;
  info) exit 0 ;;
  ps) echo "openbot"; exit 0 ;;
  exec)
    if [[ "$*" == *"--help"* ]]; then
      printf 'Usage: openbot <command>\n  login   Authenticate server\n  import  Import server transfer zip\n'
      exit 0
    fi
    exit 0
    ;;
esac
exit 0
EOF
chmod +x /tmp/mock_ob_docker/docker
: > /tmp/mock_ob_docker/calls.log

# L1: Interactive local .zip transfer package + CLI auto-import
OUT_L1="/tmp/out_l1.log"
PATH="/tmp/mock_ob_docker:${PATH}" \
SRV_ROOT=/tmp/test_ob_l1 \
ENV_FILE=/tmp/test_ob_l1/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  bash -c 'printf "y\n/tmp/test_ob_imports/my-server.zip\nn\n" | /work/vps/install.sh --phase 4 --only openbot --force-interactive' >"$OUT_L1" 2>&1
assert_ok "L1: Interactive local .zip OpenBot import exits 0" test "$?" -eq 0
assert_ok "L1: Staged my-server.zip under workspace/imports" test -f /tmp/test_ob_l1/openbot/workspace/imports/my-server.zip
assert_ok "L1: Staged zip owned by 1000:1000" test "$(stat -c '%u:%g' /tmp/test_ob_l1/openbot/workspace/imports/my-server.zip)" = "1000:1000"
assert_grep "L1: Invoked docker exec openbot openbot import" 'docker exec openbot openbot import /workspace/imports/my-server\.zip' /tmp/mock_ob_docker/calls.log

# L2: Local unzipped transfer directory -> packed into workspace/imports/unpacked_transfer.zip
OUT_L2="/tmp/out_l2.log"
SRV_ROOT=/tmp/test_ob_l2 \
ENV_FILE=/tmp/test_ob_l2/infra/.env \
ENABLE_OPENBOT=yes \
ENABLE_OPENBOT_IMPORT=yes \
OPENBOT_IMPORT_SOURCE=/tmp/test_ob_imports/unpacked_transfer \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >"$OUT_L2" 2>&1
assert_ok "L2: Unzipped transfer directory import exits 0" test "$?" -eq 0
assert_ok "L2: Packed transfer zip contains openbot-transfer.json at root" python3 -c '
import zipfile
with zipfile.ZipFile("/tmp/test_ob_l2/openbot/workspace/imports/unpacked_transfer.zip") as zf:
    assert "openbot-transfer.json" in zf.namelist()
'

# L3: Local /data .zip archive -> extracted into workspace/data with 1000:1000 ownership
OUT_L3="/tmp/out_l3.log"
SRV_ROOT=/tmp/test_ob_l3 \
ENV_FILE=/tmp/test_ob_l3/infra/.env \
ENABLE_OPENBOT=yes \
ENABLE_OPENBOT_IMPORT=yes \
OPENBOT_IMPORT_SOURCE=/tmp/test_ob_imports/server-data.zip \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >"$OUT_L3" 2>&1
assert_ok "L3: /data .zip archive import exits 0" test "$?" -eq 0
assert_grep "L3: Extracted openbot.db into workspace/data" '^sqlite-dummy-db$' /tmp/test_ob_l3/openbot/workspace/data/openbot.db
assert_ok "L3: Extracted openbot.db owned by 1000:1000" test "$(stat -c '%u:%g' /tmp/test_ob_l3/openbot/workspace/data/openbot.db)" = "1000:1000"

# L4: Plain URL download (file:// without .zip extension, magic-byte detection)
OUT_L4="/tmp/out_l4.log"
SRV_ROOT=/tmp/test_ob_l4 \
ENV_FILE=/tmp/test_ob_l4/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_IMPORT_SOURCE=file:///tmp/test_ob_imports/download_no_ext \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >"$OUT_L4" 2>&1
assert_ok "L4: URL download without extension exits 0" test "$?" -eq 0
assert_ok "L4: Magic-byte detected zip staged as download_no_ext.zip" test -f /tmp/test_ob_l4/openbot/workspace/imports/download_no_ext.zip

# L5: Pasted curl command with headers & ignored -o flag
OUT_L5="/tmp/out_l5.log"
SRV_ROOT=/tmp/test_ob_l5 \
ENV_FILE=/tmp/test_ob_l5/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_IMPORT_SOURCE='curl -fsSL -H "Authorization: Bearer tok123" "file:///tmp/test_ob_imports/my-server.zip" -o /tmp/should_not_exist.zip' \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >"$OUT_L5" 2>&1
assert_ok "L5: Pasted curl command import exits 0" test "$?" -eq 0
assert_ok "L5: Ignored -o /tmp/should_not_exist.zip flag" test ! -f /tmp/should_not_exist.zip
assert_ok "L5: Staged my-server.zip from pasted curl command" test -f /tmp/test_ob_l5/openbot/workspace/imports/my-server.zip

# L6: Security guards — command injection in pasted curl & Zip-Slip rejection
assert_ok "L6a: Rejects shell injection in pasted curl command" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "curl file:///tmp/test_ob_imports/my-server.zip; touch /tmp/pwned_ob" /tmp/test_ob_l6 >/dev/null 2>&1 &&
  test ! -f /tmp/pwned_ob
'
assert_ok "L6b: Rejects Zip-Slip path traversal archive" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "/tmp/test_ob_imports/evil-zipslip.zip" /tmp/test_ob_l6 >/dev/null 2>&1 &&
  test ! -f /tmp/pwned_zipslip.txt
'

rm -f /tmp/pwned_tarslip_abs.txt /tmp/pwned_tarslip_rel.txt
rm -rf /tmp/test_ob_l6_dir_sym /tmp/test_ob_l6_tar_ok
mkdir -p /tmp/test_ob_l6_dir_sym
ln -s /etc/hostname /tmp/test_ob_l6_dir_sym/host_leak.txt
python3 - <<'PY'
import io, tarfile

# Malicious tar with relative traversal
with tarfile.open("/tmp/test_ob_imports/evil-tarslip-rel.tar.gz", "w:gz") as tf:
    ti = tarfile.TarInfo("../../pwned_tarslip_rel.txt")
    data = b"evil-rel"
    ti.size = len(data)
    tf.addfile(ti, io.BytesIO(data))

# Malicious tar with absolute path (caught by lstrip("./") bug previously)
with tarfile.open("/tmp/test_ob_imports/evil-tarslip-abs.tar.gz", "w:gz") as tf:
    ti = tarfile.TarInfo("/tmp/pwned_tarslip_abs.txt")
    data = b"evil-abs"
    ti.size = len(data)
    tf.addfile(ti, io.BytesIO(data))

# Malicious tar with FIFO special file
with tarfile.open("/tmp/test_ob_imports/evil-fifo.tar", "w") as tf:
    ti = tarfile.TarInfo("data/pipe")
    ti.type = tarfile.FIFOTYPE
    tf.addfile(ti)

# Valid tar.gz with ./data/openbot.db prefix
with tarfile.open("/tmp/test_ob_imports/valid-dot-prefix.tar.gz", "w:gz") as tf:
    d_root = tarfile.TarInfo("./")
    d_root.type = tarfile.DIRTYPE
    tf.addfile(d_root)
    d_data = tarfile.TarInfo("./data")
    d_data.type = tarfile.DIRTYPE
    tf.addfile(d_data)
    f_db = tarfile.TarInfo("./data/openbot.db")
    db_bytes = b"sqlite-dot-tar-db\n"
    f_db.size = len(db_bytes)
    tf.addfile(f_db, io.BytesIO(db_bytes))
PY

assert_ok "L6c: Rejects relative Tar-Slip traversal archive" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "/tmp/test_ob_imports/evil-tarslip-rel.tar.gz" /tmp/test_ob_l6 >/dev/null 2>&1 &&
  test ! -f /tmp/pwned_tarslip_rel.txt
'
assert_ok "L6d: Rejects absolute-path Tar-Slip archive" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "/tmp/test_ob_imports/evil-tarslip-abs.tar.gz" /tmp/test_ob_l6 >/dev/null 2>&1 &&
  test ! -f /tmp/pwned_tarslip_abs.txt
'
assert_ok "L6e: Rejects FIFO special file in tar archive" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "/tmp/test_ob_imports/evil-fifo.tar" /tmp/test_ob_l6 >/dev/null 2>&1
'
assert_ok "L6f: Valid ./data tar.gz archive imports cleanly" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6_tar_ok
  _openbot_stage_or_extract_import "/tmp/test_ob_imports/valid-dot-prefix.tar.gz" /tmp/test_ob_l6_tar_ok >/dev/null 2>&1 &&
  grep -qx "sqlite-dot-tar-db" /tmp/test_ob_l6_tar_ok/workspace/data/openbot.db
'
assert_ok "L6g: Rejects symlink inside directory import" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_stage_or_extract_import "/tmp/test_ob_l6_dir_sym" /tmp/test_ob_l6 >/dev/null 2>&1
'
assert_ok "L6h: Rejects curl @file / cookie-file read flags" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  mkdir -p /tmp/test_ob_l6
  ! _openbot_download_from_curl_or_url "curl -H @/etc/hostname file:///tmp/test_ob_imports/my-server.zip" /tmp/test_ob_l6/dl >/dev/null 2>&1 &&
  ! _openbot_download_from_curl_or_url "curl -b /etc/hostname file:///tmp/test_ob_imports/my-server.zip" /tmp/test_ob_l6/dl >/dev/null 2>&1 &&
  ! _openbot_download_from_curl_or_url "curl --data-urlencode foo@/etc/hostname file:///tmp/test_ob_imports/my-server.zip" /tmp/test_ob_l6/dl >/dev/null 2>&1
'

# ---------------------------------------------------------------------------
# Suite M: Phase 6 Google Drive (rclone) Mount, .agents Folder & OpenBot Bind
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite M: Phase 6 Google Drive Mount (rclone + OpenBot) ==="
rm -rf /tmp/test_gdrive_m1 /tmp/test_gdrive_m2 /tmp/mock_gdrive_bin
mkdir -p /tmp/test_gdrive_m1/infra /tmp/test_gdrive_m1/systemd /tmp/test_gdrive_m2/infra /tmp/test_gdrive_m2/systemd /tmp/mock_gdrive_bin

# Mock rclone, fusermount3, and docker
cat > /tmp/mock_gdrive_bin/rclone <<'EOF'
#!/usr/bin/env bash
echo "rclone $*" >> "${MOCK_RCLONE_LOG:-/tmp/mock_rclone.log}"
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
  case "${args[$i]}" in
    lsf)
      if [[ "${MOCK_GDRIVE_HAS_AGENTS:-0}" == "1" ]]; then
        echo ".agents/"
      fi
      exit 0
      ;;
    mkdir)
      exit 0
      ;;
  esac
done
exit 0
EOF
cat > /tmp/mock_gdrive_bin/fusermount3 <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > /tmp/mock_gdrive_bin/docker <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >> "${MOCK_GD_DOCKER_LOG:-/tmp/mock_gd_docker.log}"
case "${1:-}" in
  compose)
    if [[ "${2:-}" == "version" ]]; then echo "Docker Compose version v5.8.1"; fi
    exit 0
    ;;
  info|ps) exit 0 ;;
esac
exit 0
EOF
chmod +x /tmp/mock_gdrive_bin/rclone /tmp/mock_gdrive_bin/fusermount3 /tmp/mock_gdrive_bin/docker

# Pre-deploy OpenBot in /tmp/test_gdrive_m1 so Phase 6 gdrive binds and restarts it
SRV_ROOT=/tmp/test_gdrive_m1 \
ENV_FILE=/tmp/test_gdrive_m1/infra/.env \
ENABLE_OPENBOT=yes \
OPENBOT_ENABLE_DIND=true \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >/dev/null 2>&1

# M1: Interactive custom OAuth keys + pasted JSON token + .agents creation + OpenBot bind & restart
: > /tmp/test_gdrive_m1/rclone.log
: > /tmp/test_gdrive_m1/docker.log
printf '#user_allow_other\n' > /tmp/test_gdrive_m1/fuse.conf
OUT_M1="/tmp/out_m1.log"
PATH="/tmp/mock_gdrive_bin:${PATH}" \
MOCK_RCLONE_LOG=/tmp/test_gdrive_m1/rclone.log \
MOCK_GD_DOCKER_LOG=/tmp/test_gdrive_m1/docker.log \
MOCK_GDRIVE_HAS_AGENTS=0 \
SRV_ROOT=/tmp/test_gdrive_m1 \
ENV_FILE=/tmp/test_gdrive_m1/infra/.env \
RCLONE_CONFIG_FILE=/tmp/test_gdrive_m1/rclone.conf \
FUSE_CONF_FILE=/tmp/test_gdrive_m1/fuse.conf \
SYSTEMD_UNIT_DIR=/tmp/test_gdrive_m1/systemd \
GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m1/gdrive \
GDRIVE_CACHE_DIR=/tmp/test_gdrive_m1/cache \
ENABLE_GDRIVE_MOUNT=ask \
  bash -c 'printf "y\ny\nmy-client-id.apps.googleusercontent.com\nmy-client-secret\n{\"access_token\":\"tok1\",\"refresh_token\":\"ref1\"}\n" | /work/vps/install.sh --phase 6 --only gdrive --force-interactive' >"$OUT_M1" 2>&1
assert_ok "M1: Interactive custom-key gdrive mount exits 0" test "$?" -eq 0
assert_ok "M1: rclone.conf created with chmod 600" test "$(stat -c '%a' /tmp/test_gdrive_m1/rclone.conf)" = "600"
assert_grep "M1: rclone.conf defines [gdrive] remote" '^\[gdrive\]$' /tmp/test_gdrive_m1/rclone.conf
assert_grep "M1: rclone.conf stores custom client_id" '^client_id = my-client-id\.apps\.googleusercontent\.com$' /tmp/test_gdrive_m1/rclone.conf
assert_grep "M1: rclone.conf stores custom client_secret" '^client_secret = my-client-secret$' /tmp/test_gdrive_m1/rclone.conf
assert_grep "M1: rclone.conf stores OAuth JSON token" '^token = \{"access_token":"tok1","refresh_token":"ref1"\}$' /tmp/test_gdrive_m1/rclone.conf
assert_grep "M1: user_allow_other enabled in fuse.conf" '^user_allow_other$' /tmp/test_gdrive_m1/fuse.conf
assert_grep "M1: Created .agents folder in Google Drive" 'rclone .* mkdir gdrive:\.agents' /tmp/test_gdrive_m1/rclone.log
assert_ok "M1: rclone-gdrive.service created" test -f /tmp/test_gdrive_m1/systemd/rclone-gdrive.service
assert_grep "M1: systemd service mounts gdrive:.agents with --allow-other" 'mount gdrive:\.agents /tmp/test_gdrive_m1/gdrive' /tmp/test_gdrive_m1/systemd/rclone-gdrive.service
assert_grep "M1: systemd service tightens FUSE umask to 007" '--umask 007' /tmp/test_gdrive_m1/systemd/rclone-gdrive.service
assert_grep "M1: systemd service enables --vfs-cache-mode full" 'vfs-cache-mode full' /tmp/test_gdrive_m1/systemd/rclone-gdrive.service
assert_grep "M1: OpenBot compose binds gdrive to /workspace/gdrive:rslave" '/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave' /tmp/test_gdrive_m1/openbot/docker-compose.yml
assert_ok "M1: gdrive bind is strictly on openbot service and NOT openbot_dind" python3 - <<'PY'
import yaml
with open("/tmp/test_gdrive_m1/openbot/docker-compose.yml") as f:
    doc = yaml.safe_load(f)
assert "/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave" in doc["services"]["openbot"]["volumes"]
assert "/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave" not in doc["services"]["openbot_dind"]["volumes"]
PY
assert_ok "M1: OpenBot compose remains valid YAML" python3 -c 'import yaml; yaml.safe_load(open("/tmp/test_gdrive_m1/openbot/docker-compose.yml"))'
assert_grep "M1: OpenBot restarted with --force-recreate" 'docker compose .* up -d --force-recreate' /tmp/test_gdrive_m1/docker.log
assert_not_grep "M1: client_secret is NEVER leaked to logs" 'my-client-secret' "$OUT_M1"

# M2: Default shared rclone key + explicit option 1 + wrapped rclone authorize output + .agents already exists (skips mkdir)
: > /tmp/test_gdrive_m2/rclone.log
OUT_M2="/tmp/out_m2.log"
PATH="/tmp/mock_gdrive_bin:${PATH}" \
MOCK_RCLONE_LOG=/tmp/test_gdrive_m2/rclone.log \
MOCK_GDRIVE_HAS_AGENTS=1 \
SRV_ROOT=/tmp/test_gdrive_m2 \
ENV_FILE=/tmp/test_gdrive_m2/infra/.env \
RCLONE_CONFIG_FILE=/tmp/test_gdrive_m2/rclone.conf \
FUSE_CONF_FILE=/tmp/test_gdrive_m2/fuse.conf \
SYSTEMD_UNIT_DIR=/tmp/test_gdrive_m2/systemd \
GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m2/gdrive \
GDRIVE_CACHE_DIR=/tmp/test_gdrive_m2/cache \
ENABLE_GDRIVE_MOUNT=ask \
  bash -c 'printf "y\nn\n1\nPaste the following into your remote machine --->\n{\"access_token\":\"tok2\",\"refresh_token\":\"ref2\"}\n<---End paste\n" | /work/vps/install.sh --phase 6 --only gdrive --force-interactive' >"$OUT_M2" 2>&1
assert_ok "M2: Shared-key gdrive mount with wrapped token exits 0" test "$?" -eq 0
assert_grep "M2: rclone.conf defines [gdrive] remote" '^\[gdrive\]$' /tmp/test_gdrive_m2/rclone.conf
assert_not_grep "M2: Shared-key mode omits client_id" '^client_id' /tmp/test_gdrive_m2/rclone.conf
assert_not_grep "M2: Shared-key mode omits client_secret" '^client_secret' /tmp/test_gdrive_m2/rclone.conf
assert_grep "M2: rclone.conf stripped wrapper and normalized JSON token" '^token = \{"access_token":"tok2","refresh_token":"ref2"\}$' /tmp/test_gdrive_m2/rclone.conf
assert_not_grep "M2: Skips mkdir when .agents already exists" 'mkdir gdrive:\.agents' /tmp/test_gdrive_m2/rclone.log
assert_grep "M2: Logs .agents already exists" "Google Drive folder 'gdrive:\.agents' already exists" "$OUT_M2"

# M2b: Base64-encoded JSON token normalization
rm -rf /tmp/test_gdrive_m2b && mkdir -p /tmp/test_gdrive_m2b/infra /tmp/test_gdrive_m2b/systemd
B64_TOK="$(python3 -c 'import base64; print(base64.b64encode(b"{\"access_token\":\"b64tok\",\"refresh_token\":\"b64ref\"}").decode())')"
OUT_M2B="/tmp/out_m2b.log"
PATH="/tmp/mock_gdrive_bin:${PATH}" \
MOCK_RCLONE_LOG=/tmp/test_gdrive_m2b/rclone.log \
MOCK_GDRIVE_HAS_AGENTS=1 \
SRV_ROOT=/tmp/test_gdrive_m2b \
ENV_FILE=/tmp/test_gdrive_m2b/infra/.env \
RCLONE_CONFIG_FILE=/tmp/test_gdrive_m2b/rclone.conf \
FUSE_CONF_FILE=/tmp/test_gdrive_m2b/fuse.conf \
SYSTEMD_UNIT_DIR=/tmp/test_gdrive_m2b/systemd \
GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m2b/gdrive \
GDRIVE_CACHE_DIR=/tmp/test_gdrive_m2b/cache \
ENABLE_GDRIVE_MOUNT=ask \
  bash -c "printf 'y\nn\n1\n%s\n' '$B64_TOK' | /work/vps/install.sh --phase 6 --only gdrive --force-interactive" >"$OUT_M2B" 2>&1
assert_ok "M2b: Base64-encoded OAuth token exits 0" test "$?" -eq 0
assert_grep "M2b: rclone.conf decoded base64 token to JSON" '^token = \{"access_token":"b64tok","refresh_token":"b64ref"\}$' /tmp/test_gdrive_m2b/rclone.conf

# M3: Re-running OpenBot preserves /workspace/gdrive:rslave bind mount on openbot only
rm -f /tmp/test_gdrive_m1/openbot/docker-compose.yml
SRV_ROOT=/tmp/test_gdrive_m1 \
ENV_FILE=/tmp/test_gdrive_m1/infra/.env \
SYSTEMD_UNIT_DIR=/tmp/test_gdrive_m1/systemd \
GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m1/gdrive \
ENABLE_OPENBOT=yes \
OPENBOT_ENABLE_DIND=true \
OPENBOT_SECCOMP_URL=file:///tmp/mock_openbot_seccomp.json \
  /work/vps/install.sh --phase 4 --only openbot --non-interactive >/dev/null 2>&1
assert_grep "M3: OpenBot re-run preserves /workspace/gdrive:rslave bind" '/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave' /tmp/test_gdrive_m1/openbot/docker-compose.yml
assert_ok "M3: OpenBot re-run binds gdrive strictly on openbot service and NOT openbot_dind" python3 - <<'PY'
import yaml
with open("/tmp/test_gdrive_m1/openbot/docker-compose.yml") as f:
    doc = yaml.safe_load(f)
assert "/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave" in doc["services"]["openbot"]["volumes"]
assert "/tmp/test_gdrive_m1/gdrive:/workspace/gdrive:rslave" not in doc["services"]["openbot_dind"]["volumes"]
PY

# M4: safe_remove_file protects Google Drive mount path
assert_ok "M4: safe_remove_file refuses deleting files inside gdrive mount" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  mkdir -p /tmp/test_gdrive_m1/gdrive
  touch /tmp/test_gdrive_m1/gdrive/doc.txt
  GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m1/gdrive
  ! safe_remove_file /tmp/test_gdrive_m1/gdrive/doc.txt "test" 2>/dev/null &&
  test -f /tmp/test_gdrive_m1/gdrive/doc.txt
'

# M5: Option 2 (SSH tunnel + rclone config reconnect) pre-writes client_id/client_secret BEFORE reconnect & never leaks secret
rm -rf /tmp/test_gdrive_m5 /tmp/mock_gdrive_m5_bin
mkdir -p /tmp/test_gdrive_m5/infra /tmp/test_gdrive_m5/systemd /tmp/mock_gdrive_m5_bin
cat > /tmp/mock_gdrive_m5_bin/rclone <<'EOF'
#!/usr/bin/env bash
echo "rclone $*" >> "${MOCK_RCLONE_LOG}"
args=("$@")
cfg=""
for ((i=0; i<${#args[@]}; i++)); do
  if [[ "${args[$i]}" == "--config" ]]; then
    cfg="${args[$((i+1))]}"
  fi
done
if [[ "$*" == *"config reconnect gdrive:"* ]]; then
  cp "$cfg" /tmp/test_gdrive_m5/rclone.conf.before_reconnect
  printf 'token = {"access_token":"reconnected_tok","refresh_token":"reconnected_ref"}\n' >> "$cfg"
  exit 0
fi
if [[ "$*" == *" lsf "* ]]; then
  exit 0
fi
exit 0
EOF
chmod +x /tmp/mock_gdrive_m5_bin/rclone
OUT_M5="/tmp/out_m5.log"
PATH="/tmp/mock_gdrive_m5_bin:/tmp/mock_gdrive_bin:${PATH}" \
MOCK_RCLONE_LOG=/tmp/test_gdrive_m5/rclone.log \
SRV_ROOT=/tmp/test_gdrive_m5 \
ENV_FILE=/tmp/test_gdrive_m5/infra/.env \
RCLONE_CONFIG_FILE=/tmp/test_gdrive_m5/rclone.conf \
FUSE_CONF_FILE=/tmp/test_gdrive_m5/fuse.conf \
SYSTEMD_UNIT_DIR=/tmp/test_gdrive_m5/systemd \
GDRIVE_MOUNT_PATH=/tmp/test_gdrive_m5/gdrive \
GDRIVE_CACHE_DIR=/tmp/test_gdrive_m5/cache \
ENABLE_GDRIVE_MOUNT=ask \
  bash -c 'printf "y\ny\nm5-client-id.apps.googleusercontent.com\nm5-super-secret-xyz\n2\n\n" | /work/vps/install.sh --phase 6 --only gdrive --force-interactive' >"$OUT_M5" 2>&1
assert_ok "M5: Option 2 (SSH tunnel reconnect) exits 0" test "$?" -eq 0
assert_grep "M5: client_id was pre-saved BEFORE rclone config reconnect" '^client_id = m5-client-id\.apps\.googleusercontent\.com$' /tmp/test_gdrive_m5/rclone.conf.before_reconnect
assert_grep "M5: client_secret was pre-saved BEFORE rclone config reconnect" '^client_secret = m5-super-secret-xyz$' /tmp/test_gdrive_m5/rclone.conf.before_reconnect
assert_grep "M5: Invoked rclone config reconnect gdrive:" 'config reconnect gdrive:' /tmp/test_gdrive_m5/rclone.log
assert_not_grep "M5: Did NOT invoke raw rclone config menu" 'config$' /tmp/test_gdrive_m5/rclone.log
assert_not_grep "M5: client_secret is NEVER leaked to stdout/stderr" 'm5-super-secret-xyz' "$OUT_M5"

# ---------------------------------------------------------------------------
# Suite N: Main-Server Polish, `config` CLI/TUI, R2 Cleanup & Hardening
# ---------------------------------------------------------------------------
echo ""
echo "=== Suite N: Main-Server Polish, config CLI, R2 Cleanup & Hardening ==="

# N1: 03_hostname.sh exact /etc/hosts token matching & non-interactive empty-hostname guard
rm -rf /tmp/test_n1
mkdir -p /tmp/test_n1
cat > /tmp/test_n1/hosts <<'EOF'
127.0.0.1 localhost
127.0.1.1 vps-prod vpsXprodXlocal # vps
EOF
assert_ok "N1: _hosts_has_hostname rejects substring/hyphen and regex-dot collisions" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase1/03_hostname.sh
  HOSTS_FILE=/tmp/test_n1/hosts
  ! _hosts_has_hostname "vps" &&
  ! _hosts_has_hostname "vps.prod.local" &&
  _hosts_has_hostname "vps-prod"
'
OUT_N1_NI="/tmp/out_n1_ni.log"
ENABLE_HOSTNAME=yes VPS_HOSTNAME="" HOSTNAME_FILE=/tmp/test_n1/hostname HOSTS_FILE=/tmp/test_n1/hosts ENV_FILE=/tmp/test_n1/.env \
  /work/vps/install.sh --phase 1 --only hostname --non-interactive >"$OUT_N1_NI" 2>&1
assert_grep "N1: empty VPS_HOSTNAME in --non-interactive hits non-interactive error guard" 'VPS_HOSTNAME is empty in non-interactive mode' "$OUT_N1_NI"

# N2: .env quote-escaping round-trip & Docker Compose $ literal quoting
rm -rf /tmp/test_n2
mkdir -p /tmp/test_n2
assert_ok "N2: set_env_var + load_env_var and run-backup.sh round-trip JSON token with spaces, quotes, and backslashes" bash -c '
  source /work/vps/lib/common.sh
  env_f=/tmp/test_n2/master.env
  tok='\''{"access_token": "ya29.a \"b\" \\c", "token_type": "Bearer"}'\''
  set_env_var "GDRIVE_RCLONE_TOKEN" "$tok" "$env_f"
  got="$(load_env_var "GDRIVE_RCLONE_TOKEN" "$env_f")"
  [[ "$got" == "$tok" ]] || exit 1
  eval "$(sed -n "/^_parse_env_value()/,/^}/p" /work/vps/phases/phase5/01_restic_setup.sh)"
  raw_line="$(grep -E "^GDRIVE_RCLONE_TOKEN=" "$env_f" | tail -n 1)"
  got_bk="$(_parse_env_value "${raw_line#*=}")"
  [[ "$got_bk" == "$tok" ]]
'
assert_ok "N2: render_env_file, set_compose_env_var, and load_compose_env_var preserve literal \$ passwords (create, append, reconfigure)" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/compose.sh
  svc_env=/tmp/test_n2/svc.env
  export PW_DOLLAR='\''p@$$w0rd$HOME#1'\''
  export PW_BOTH="it'\''s\$100\\test"
  render_env_file "$svc_env" PW_DOLLAR >/dev/null
  grep -Fq "PW_DOLLAR='\''p@\$\$w0rd\$HOME#1'\''" "$svc_env" || exit 1
  got_d="$(load_compose_env_var "PW_DOLLAR" "$svc_env")"
  [[ "$got_d" == "$PW_DOLLAR" ]] || exit 1
  render_env_file "$svc_env" PW_DOLLAR PW_BOTH >/dev/null
  grep -Fq "PW_BOTH=\"it'\''s\$\$100\\\\test\"" "$svc_env" || exit 1
  got_b="$(load_compose_env_var "PW_BOTH" "$svc_env")"
  [[ "$got_b" == "$PW_BOTH" ]] || exit 1
  PW_BOTH=""
  resolve_existing_or_generate_secret "PW_BOTH" "$svc_env"
  [[ "$PW_BOTH" == "it'\''s\$100\\test" ]] || exit 1
  VPS_RECONFIGURING=1 PW_DOLLAR='\''new$PASS#2'\'' render_env_file "$svc_env" PW_DOLLAR >/dev/null
  [[ "$(load_compose_env_var "PW_DOLLAR" "$svc_env")" == '\''new$PASS#2'\'' ]]
'

# N3: Atomic 0600 secret writes & install-keys.sh validation/hardening
rm -rf /tmp/test_n3 /tmp/test_n3_bin
mkdir -p /tmp/test_n3/home/.ssh /tmp/test_n3_bin
cat > /tmp/test_n3_bin/curl <<'EOF'
#!/usr/bin/env bash
url="${*: -1}"
case "$url" in
  */octocat.keys)
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl octo@test\n'
    ;;
  */evilhtml.keys)
    printf '<html><body>Not a key</body></html>\n'
    ;;
  *)
    exit 1
    ;;
esac
EOF
chmod +x /tmp/test_n3_bin/curl
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExistingKey123456789012345678901234567890 old@host\n' > /tmp/test_n3/home/.ssh/authorized_keys
chmod 600 /tmp/test_n3/home/.ssh/authorized_keys

assert_ok "N3: install-keys.sh rejects invalid GitHub username" bash -c '
  out="$(PATH="/tmp/test_n3_bin:${PATH}" HOME=/tmp/test_n3/home bash /work/vps/install-keys.sh <<< $'\''bad/user\n'\'' 2>&1)"
  rc=$?
  test "$rc" -ne 0 && printf "%s" "$out" | grep -Fq "Invalid GitHub username"
'
assert_ok "N3: install-keys.sh rejects non-SSH key payload without altering authorized_keys" bash -c '
  out="$(PATH="/tmp/test_n3_bin:${PATH}" HOME=/tmp/test_n3/home bash /work/vps/install-keys.sh <<< $'\''evilhtml\n1\n'\'' 2>&1)"
  rc=$?
  test "$rc" -ne 0 &&
  printf "%s" "$out" | grep -Fq "Refusing unexpected non-SSH key entry" &&
  grep -Fq "old@host" /tmp/test_n3/home/.ssh/authorized_keys
'
assert_ok "N3: install-keys.sh merge (no duplicates) + replace work atomically and keep mode 600 backups" bash -c '
  PATH="/tmp/test_n3_bin:${PATH}" HOME=/tmp/test_n3/home bash /work/vps/install-keys.sh <<< $'\''octocat\n2\n'\'' >/dev/null 2>&1 &&
  grep -Fq "old@host" /tmp/test_n3/home/.ssh/authorized_keys &&
  grep -Fq "octo@test" /tmp/test_n3/home/.ssh/authorized_keys &&
  dup_out="$(PATH="/tmp/test_n3_bin:${PATH}" HOME=/tmp/test_n3/home bash /work/vps/install-keys.sh <<< $'\''octocat\n2\n'\'' 2>&1)" &&
  printf "%s" "$dup_out" | grep -Fq "0 new key(s) added" &&
  test "$(wc -l < /tmp/test_n3/home/.ssh/authorized_keys)" -eq 2 &&
  PATH="/tmp/test_n3_bin:${PATH}" HOME=/tmp/test_n3/home bash /work/vps/install-keys.sh <<< $'\''octocat\n1\n'\'' >/dev/null 2>&1 &&
  ! grep -Fq "old@host" /tmp/test_n3/home/.ssh/authorized_keys &&
  grep -Fq "octo@test" /tmp/test_n3/home/.ssh/authorized_keys &&
  bak_mode="$(stat -c "%a" /tmp/test_n3/home/.ssh/authorized_keys.bak.* | head -n 1)" &&
  test "$bak_mode" = "600" &&
  test "$(stat -c "%a" /tmp/test_n3/home/.ssh/authorized_keys)" = "600"
'
assert_ok "N3: ensure_traefik_env_file writes chmod 600" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/compose.sh
  source /work/vps/phases/phase2/02_traefik.sh
  TRAEFIK_DIR=/tmp/test_n3/traefik
  TRAEFIK_ENV_FILE=/tmp/test_n3/traefik/.env
  ensure_traefik_env_file "$TRAEFIK_ENV_FILE" >/dev/null &&
  test "$(stat -c "%a" "$TRAEFIK_ENV_FILE")" = "600"
'

# N4: Traefik IPv6 Tailscale CIDR allowlists
assert_grep "N4: middlewares.yml includes Tailscale IPv6 ULA fd7a:115c:a1e0::/48" 'fd7a:115c:a1e0::/48' /tmp/test_srv/traefik/dynamic/middlewares.yml
assert_grep "N4: middlewares.yml includes IPv6 loopback ::1/128" '::1/128' /tmp/test_srv/traefik/dynamic/middlewares.yml
assert_grep "N4: apex-redirect.yml apex-vpn rule includes fd7a:115c:a1e0::/48 and ::1/128" 'fd7a:115c:a1e0::/48.*::1/128' /tmp/test_apex_srv/traefik/dynamic/apex-redirect.yml
assert_ok "N4: traefik_hardening_check detects missing IPv6 CIDR in middlewares.yml" bash -c '
  cp -a /tmp/test_srv/traefik/dynamic/middlewares.yml /tmp/test_n3/mw.bak
  sed -i "/fd7a:115c:a1e0::\/48/d" /tmp/test_srv/traefik/dynamic/middlewares.yml
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase2/02_traefik.sh
  source /work/vps/phases/phase2/03_traefik_hardening.sh
  TRAEFIK_DIR=/tmp/test_srv/traefik
  TRAEFIK_ENV_FILE=/tmp/test_srv/traefik/.env
  ! traefik_hardening_check
  mv /tmp/test_n3/mw.bak /tmp/test_srv/traefik/dynamic/middlewares.yml
'

# N5: Check, counter, and backup hygiene
rm -rf /tmp/test_n5
mkdir -p /tmp/test_n5/pg/conf /tmp/test_n5/pg/initdb /tmp/test_n5/archives/postgres
: > /tmp/test_n5/pg/docker-compose.yml
: > /tmp/test_n5/pg/conf/postgresql.conf
printf 'windmill_admin\n' > /tmp/test_n5/pg/initdb/01-init-databases.sh
: > /tmp/test_n5/pg/.env
touch /tmp/test_n5/pg/.env.tmp.stale
for i in 1 2 3 4 5; do touch "/tmp/test_n5/archives/postgres/docker-compose.yml.2026010100000${i}-001.bak"; done
assert_ok "N5: postgres_check performs zero archive/temp mutations during dry-run/reconfigure" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase3/01_postgres_pgvector.sh
  SRV_ROOT=/tmp/test_n5
  postgres_dir() { printf "/tmp/test_n5/pg\n"; }
  VPS_ARCHIVE_DIR=/tmp/test_n5/archives
  VPS_RECONFIGURING=1
  DRY_RUN=1
  postgres_check &&
  test -f /tmp/test_n5/pg/.env.tmp.stale &&
  test "$(ls /tmp/test_n5/archives/postgres/*.bak | wc -l)" -eq 5
'
assert_ok "N5: pihole_apply and prometheus_apply do not increment COUNT_ERR directly on failure or successful retry" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/lib/compose.sh
  source /work/vps/phases/phase3/03_pihole.sh
  source /work/vps/phases/phase3/04_prometheus_observability.sh
  resolve_tailscale_ip() { return 1; }
  COUNT_ERR=0
  ! pihole_apply 2>/dev/null && test "$COUNT_ERR" -eq 0 &&
  PROMETHEUS_BIND_TAILSCALE_PORT=true
  ! prometheus_apply 2>/dev/null && test "$COUNT_ERR" -eq 0 &&
  _attempt=0
  _retry_check() { return 1; }
  _retry_status() { return 0; }
  _retry_apply() {
    _attempt=$((_attempt + 1))
    if [[ "$_attempt" -eq 1 ]]; then
      mark_apply_hard_error
      return 1
    fi
    return 0
  }
  ENABLE_TEST_RETRY=yes
  FORCE_INTERACTIVE=1
  run_check_or_prompt_env "ENABLE_TEST_RETRY" "Test Retry" _retry_check _retry_status "Run?" "Skip" _retry_apply <<< $'\''y\n'\'' >/dev/null 2>&1 &&
  test "$COUNT_ERR" -eq 0 && test "$COUNT_RUN" -eq 1
'
assert_ok "N5: fail2ban_apply archives to .reconfig-archives/fail2ban without leaving inline backups in jail.d" bash -c '
  rm -rf /tmp/test_n5/f2b /tmp/test_n5/f2b_arch
  mkdir -p /tmp/test_n5/f2b /tmp/test_n5/f2b_bin
  printf "[sshd]\nenabled = true\n" > /tmp/test_n5/f2b/sshd.local
  cat > /tmp/test_n5/f2b_bin/apt-get <<'\''EOF'\''
#!/usr/bin/env bash
exit 0
EOF
  cat > /tmp/test_n5/f2b_bin/fail2ban-client <<'\''EOF'\''
#!/usr/bin/env bash
exit 0
EOF
  chmod +x /tmp/test_n5/f2b_bin/apt-get /tmp/test_n5/f2b_bin/fail2ban-client
  PATH="/tmp/test_n5/f2b_bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase1/09_fail2ban.sh
  FAIL2BAN_JAIL_FILE=/tmp/test_n5/f2b/sshd.local
  VPS_ARCHIVE_DIR=/tmp/test_n5/f2b_arch
  has_systemd() { return 1; }
  fail2ban_apply >/dev/null 2>&1 &&
  ls /tmp/test_n5/f2b_arch/fail2ban/sshd.local.*.bak >/dev/null 2>&1 &&
  ! ls /tmp/test_n5/f2b/sshd.local.bak.* >/dev/null 2>&1
'

# N6: Phase 5 R2 existing-backup cleanup menu (against REAL restic binary)
rm -rf /tmp/test_n6 /tmp/test_n6_retry_bin
mkdir -p /tmp/test_n6/infra /tmp/test_n6/data /tmp/test_n6_retry_bin
cp /work/vps/.env.example /tmp/test_n6/infra/.env
chmod 600 /tmp/test_n6/infra/.env
printf 'payload-1\n' > /tmp/test_n6/data/file.txt
RESTIC_REPOSITORY=/tmp/test_n6/repo RESTIC_PASSWORD=n6_pw restic init >/dev/null 2>&1
RESTIC_REPOSITORY=/tmp/test_n6/repo RESTIC_PASSWORD=n6_pw restic backup --host host-a /tmp/test_n6/data >/dev/null 2>&1
printf 'payload-2\n' >> /tmp/test_n6/data/file.txt
RESTIC_REPOSITORY=/tmp/test_n6/repo RESTIC_PASSWORD=n6_pw restic backup --host host-a /tmp/test_n6/data >/dev/null 2>&1
printf 'payload-3\n' >> /tmp/test_n6/data/file.txt
RESTIC_REPOSITORY=/tmp/test_n6/repo RESTIC_PASSWORD=n6_pw restic backup --host host-b /tmp/test_n6/data >/dev/null 2>&1

n6_snap_count() {
  RESTIC_REPOSITORY=/tmp/test_n6/repo RESTIC_PASSWORD=n6_pw restic snapshots --json \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin) or []))'
}

run_n6_case() {
  local inputs="$1"
  local extra_flag="${2:-"--force-interactive"}"
  rm -rf /tmp/test_n6/infra/backup
  SRV_ROOT=/tmp/test_n6 \
  ENV_FILE=/tmp/test_n6/infra/.env \
  BACKUP_DIR=/tmp/test_n6/infra/backup \
  BACKUP_LOG_FILE=/tmp/test_n6/backup.log \
  RESTIC_REPOSITORY=/tmp/test_n6/repo \
  ENABLE_R2_BACKUP=yes \
  R2_ACCOUNT_ID=n6_acc R2_BUCKET=n6_bkt R2_ACCESS_KEY_ID=n6_key R2_SECRET_ACCESS_KEY=n6_sec RESTIC_PASSWORD=n6_pw \
    bash -c "printf '%b' \"${inputs}\" | /work/vps/install.sh --phase 5 --only restic ${extra_flag}"
}

OUT_N6_KEEP="$(run_n6_case '1\n' 2>&1)"
assert_ok "N6a: real restic option 1 keeps all 3 snapshots" test "$(n6_snap_count)" -eq 3
assert_ok "N6a: reports 3 existing snapshots" bash -c 'printf "%s" "$1" | grep -Fq "Found 3 existing backup snapshot(s)"' _ "$OUT_N6_KEEP"

run_n6_case '2\nyes\n' >/dev/null 2>&1
assert_ok "N6b: real restic option 2 aborts safely when confirmation != DELETE" test "$(n6_snap_count)" -eq 3

run_n6_case '' '--non-interactive' >/dev/null 2>&1
assert_ok "N6e: real restic --non-interactive never deletes existing backups" test "$(n6_snap_count)" -eq 3

run_n6_case '3\ny\n' >/dev/null 2>&1
assert_ok "N6d: real restic option 3 with --group-by '' reduces 3 multi-host snapshots to 1" test "$(n6_snap_count)" -eq 1

run_n6_case '2\nDELETE\n' >/dev/null 2>&1
assert_ok "N6c: real restic option 2 with DELETE wipes remaining snapshot to 0" test "$(n6_snap_count)" -eq 0

# N6f: Stale RESTIC_REPOSITORY recomputes when R2_ACCOUNT_ID / R2_BUCKET change on retry
cat > /tmp/test_n6_retry_bin/restic <<'EOF'
#!/usr/bin/env bash
echo "restic $* REPO=${RESTIC_REPOSITORY:-}" >> /tmp/test_n6/retry.log
if [[ "${1:-}" == "snapshots" ]]; then
  exit 1
elif [[ "${1:-}" == "init" && "${RESTIC_REPOSITORY:-}" == *"/bad_bkt" ]]; then
  exit 1
fi
exit 0
EOF
chmod +x /tmp/test_n6_retry_bin/restic
rm -rf /tmp/test_n6/infra/backup
cp /work/vps/.env.example /tmp/test_n6/infra/.env
sed -i 's|^R2_BUCKET=.*|R2_BUCKET=|' /tmp/test_n6/infra/.env
sed -i 's|^RESTIC_PASSWORD=.*|RESTIC_PASSWORD=n6_pw|' /tmp/test_n6/infra/.env
chmod 600 /tmp/test_n6/infra/.env
PATH="/tmp/test_n6_retry_bin:${PATH}" \
SRV_ROOT=/tmp/test_n6 \
ENV_FILE=/tmp/test_n6/infra/.env \
BACKUP_DIR=/tmp/test_n6/infra/backup \
BACKUP_LOG_FILE=/tmp/test_n6/backup.log \
ENABLE_R2_BACKUP=yes \
  bash -c 'printf "y\nacc1\nbad_bkt\nk1\ns1\ny\nacc2\ngood_bkt\nk1\ns1\n\n" | /work/vps/install.sh --phase 5 --only restic --force-interactive' >/dev/null 2>&1
assert_grep "N6f: retry recomputes RESTIC_REPOSITORY with updated account/bucket" 'restic init REPO=s3:https://acc2\.r2\.cloudflarestorage\.com/good_bkt' /tmp/test_n6/retry.log

# N7: Persistent `config` CLI self-install, update, bootstrap.sh & stale template sync
rm -rf /tmp/test_n7_lib /tmp/test_n7_bin /tmp/test_n7_src /tmp/test_n7_srv
mkdir -p /tmp/test_n7_bin /tmp/test_n7_src /tmp/test_n7_srv

# Unrelated `config` binary guard
printf '#!/bin/sh\necho custom\n' > /tmp/test_n7_bin/config
chmod +x /tmp/test_n7_bin/config
assert_ok "N7a: self_install_cli refuses overwriting unrelated config binary" bash -c '
  ! VPS_ONBOARD_INSTALL_DIR=/tmp/test_n7_lib VPS_ONBOARD_BIN_DIR=/tmp/test_n7_bin \
    /work/vps/install.sh --install-cli >/dev/null 2>&1 &&
  grep -Fq "echo custom" /tmp/test_n7_bin/config
'
rm -f /tmp/test_n7_bin/config

VPS_ONBOARD_INSTALL_DIR=/tmp/test_n7_lib VPS_ONBOARD_BIN_DIR=/tmp/test_n7_bin \
  /work/vps/install.sh --install-cli >/tmp/out_n7_inst.log 2>&1
assert_ok "N7b: --install-cli exits 0" test "$?" -eq 0
assert_ok "N7b: runtime excludes tests/ and .git/ and includes VERSION" bash -c '
  test -x /tmp/test_n7_lib/install.sh &&
  test -f /tmp/test_n7_lib/VERSION &&
  test ! -d /tmp/test_n7_lib/tests &&
  test ! -d /tmp/test_n7_lib/.git &&
  test -x /tmp/test_n7_bin/config &&
  test -L /tmp/test_n7_bin/vps-onboard
'
assert_grep "N7b: config --list reports Windmill 2 workers, optional LSP" '2 workers, optional LSP' "$(/tmp/test_n7_bin/config --list > /tmp/out_n7_list.log && echo /tmp/out_n7_list.log)"
assert_ok "N7b: config --dry-run executes cleanly" bash -c '
  ENV_FILE=/tmp/test_n7_srv/nonexistent.env /tmp/test_n7_bin/config --dry-run >/dev/null 2>&1
'

# Offline tarball test for --update and bootstrap.sh
cp -a /work/vps /tmp/test_n7_src/VPS-Onboard-master
printf 'updated-test-v2\n' > /tmp/test_n7_src/VPS-Onboard-master/VERSION
tar -czf /tmp/test_n7_src/release.tar.gz -C /tmp/test_n7_src VPS-Onboard-master
VPS_ONBOARD_TARBALL_URL="file:///tmp/test_n7_src/release.tar.gz" \
VPS_ONBOARD_INSTALL_DIR=/tmp/test_n7_lib \
VPS_ONBOARD_BIN_DIR=/tmp/test_n7_bin \
  /tmp/test_n7_bin/config --update >/tmp/out_n7_upd.log 2>&1
assert_ok "N7c: config --update from tarball exits 0 and updates VERSION" bash -c '
  grep -qx "updated-test-v2" /tmp/test_n7_lib/VERSION
'

rm -rf /tmp/test_n7_boot_lib /tmp/test_n7_boot_bin
mkdir -p /tmp/test_n7_boot_bin
VPS_ONBOARD_TARBALL_URL="file:///tmp/test_n7_src/release.tar.gz" \
VPS_ONBOARD_INSTALL_DIR=/tmp/test_n7_boot_lib \
VPS_ONBOARD_BIN_DIR=/tmp/test_n7_boot_bin \
VPS_BOOTSTRAP_NO_LAUNCH=1 \
  bash /work/vps/bootstrap.sh >/tmp/out_n7_boot.log 2>&1
assert_ok "N7d: bootstrap.sh installs config CLI cleanly with zero /tmp/vps-onboard residue" bash -c '
  test -x /tmp/test_n7_boot_bin/config &&
  grep -qx "updated-test-v2" /tmp/test_n7_boot_lib/VERSION &&
  test ! -d /tmp/vps-onboard
'

# Fallback ensure_env_file template uses canonical keys and chmod 600
assert_ok "N7e: ensure_env_file fallback template uses canonical keys and chmod 600" bash -c '
  source /work/vps/lib/common.sh
  ENV_EXAMPLE_FILE=/tmp/test_n7_srv/no-example
  fb_env=/tmp/test_n7_srv/fallback.env
  ensure_env_file "$fb_env" >/dev/null &&
  test "$(stat -c "%a" "$fb_env")" = "600" &&
  grep -Eq "^POSTGRES_SUPERUSER_PASSWORD=" "$fb_env" &&
  grep -Eq "^BASE_DOMAIN=" "$fb_env" &&
  ! grep -Eq "^(TRAEFIK_DOMAIN|WINDMILL_SECRET)=" "$fb_env"
'

# N8: Audit Clean-Sweep Regression Suite
rm -rf /tmp/test_n8
mkdir -p /tmp/test_n8/arch/traefik /tmp/test_n8/src /tmp/test_n8/bin

# N8a: prune_old_archives prunes .env dotfiles and preserves per-prefix archives
touch /tmp/test_n8/arch/traefik/.env.20260101000001-001.bak \
      /tmp/test_n8/arch/traefik/.env.20260101000002-001.bak \
      /tmp/test_n8/arch/traefik/.env.20260101000003-001.bak \
      /tmp/test_n8/arch/traefik/traefik.yml.20260101000001-001.bak \
      /tmp/test_n8/arch/traefik/traefik.yml.20260101000002-001.bak \
      /tmp/test_n8/arch/traefik/traefik.yml.20260101000003-001.bak \
      /tmp/test_n8/arch/traefik/docker-compose.yml.20260101000001-001.bak \
      /tmp/test_n8/arch/traefik/docker-compose.yml.20260101000002-001.bak \
      /tmp/test_n8/arch/traefik/docker-compose.yml.20260101000003-001.bak
assert_ok "N8a: prune_old_archives prunes .env dotfiles and keeps 2 newest per prefix" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  VPS_ARCHIVE_DIR=/tmp/test_n8/arch
  VPS_RECONFIG_KEEP_ARCHIVES=2
  prune_old_archives "traefik" >/dev/null
  test ! -f /tmp/test_n8/arch/traefik/.env.20260101000001-001.bak &&
  test -f /tmp/test_n8/arch/traefik/.env.20260101000003-001.bak &&
  test ! -f /tmp/test_n8/arch/traefik/traefik.yml.20260101000001-001.bak &&
  test -f /tmp/test_n8/arch/traefik/traefik.yml.20260101000003-001.bak &&
  test ! -f /tmp/test_n8/arch/traefik/docker-compose.yml.20260101000001-001.bak &&
  test -f /tmp/test_n8/arch/traefik/docker-compose.yml.20260101000003-001.bak
'

# N8b: self_install_cli enforces 0:0 ownership, rejects unrelated symlink, and --dry-run makes zero mutations
cp -a /work/vps /tmp/test_n8/src/vps
chown -R 1000:1000 /tmp/test_n8/src/vps
printf '#!/bin/sh\necho external\n' > /tmp/test_n8/ext_cfg
chmod +x /tmp/test_n8/ext_cfg
ln -s /tmp/test_n8/ext_cfg /tmp/test_n8/bin/config
assert_ok "N8b: self_install_cli refuses overwriting unrelated symlink at config" bash -c '
  ! VPS_ONBOARD_INSTALL_DIR=/tmp/test_n8/lib VPS_ONBOARD_BIN_DIR=/tmp/test_n8/bin \
    /tmp/test_n8/src/vps/install.sh --install-cli >/dev/null 2>&1 &&
  test -L /tmp/test_n8/bin/config
'
rm -f /tmp/test_n8/bin/config
assert_ok "N8b: --dry-run --install-cli and --dry-run --update make zero mutations" bash -c '
  VPS_ONBOARD_INSTALL_DIR=/tmp/test_n8/dry_lib VPS_ONBOARD_BIN_DIR=/tmp/test_n8/bin \
    /tmp/test_n8/src/vps/install.sh --dry-run --install-cli >/dev/null 2>&1 &&
  VPS_ONBOARD_INSTALL_DIR=/tmp/test_n8/dry_lib VPS_ONBOARD_BIN_DIR=/tmp/test_n8/bin \
    /tmp/test_n8/src/vps/install.sh --dry-run --update >/dev/null 2>&1 &&
  test ! -d /tmp/test_n8/dry_lib && test ! -e /tmp/test_n8/bin/config
'
assert_ok "N8b: self_install_cli sets 0:0 root ownership on runtime files" bash -c '
  VPS_ONBOARD_INSTALL_DIR=/tmp/test_n8/lib VPS_ONBOARD_BIN_DIR=/tmp/test_n8/bin \
    /tmp/test_n8/src/vps/install.sh --install-cli >/dev/null 2>&1 &&
  test "$(stat -c "%u:%g" /tmp/test_n8/lib/install.sh)" = "0:0" &&
  test "$(stat -c "%u:%g" /tmp/test_n8/lib/lib/common.sh)" = "0:0"
'

# N8c: tui_select_menu plain-TTY fallback re-prompts on invalid input instead of picking default 0
assert_ok "N8c: tui_select_menu plain-TTY fallback re-prompts on invalid input" bash -c '
  source /work/vps/lib/common.sh
  source /work/vps/lib/tui.sh
  NO_COLOR=1
  tui_select_menu "Test" "Pick" 0 "One|first" "Two|second" <<< $'\''abc\n2\n'\'' >/dev/null 2>&1 &&
  test "$_TUI_SELECTED_INDEX" -eq 1
'

# N8d: daemon_json_apply calls systemctl restart docker (not reload)
assert_ok "N8d: daemon_json_apply restarts docker via systemctl restart" bash -c '
  rm -rf /tmp/test_n8/dk_bin /tmp/test_n8/dk_sys.log
  mkdir -p /tmp/test_n8/dk_bin
  cat > /tmp/test_n8/dk_bin/systemctl <<'\''EOF'\''
#!/usr/bin/env bash
echo "systemctl $*" >> /tmp/test_n8/dk_sys.log
exit 0
EOF
  cat > /tmp/test_n8/dk_bin/docker <<'\''EOF'\''
#!/usr/bin/env bash
exit 0
EOF
  chmod +x /tmp/test_n8/dk_bin/systemctl /tmp/test_n8/dk_bin/docker
  PATH="/tmp/test_n8/dk_bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase2/01_docker.sh
  DOCKER_DAEMON_JSON=/tmp/test_n8/daemon.json
  has_systemd() { return 0; }
  FORCE_INTERACTIVE=1
  daemon_json_apply <<< $'\''y\n'\'' >/dev/null 2>&1 &&
  grep -qx "systemctl restart docker" /tmp/test_n8/dk_sys.log &&
  ! grep -qx "systemctl reload docker" /tmp/test_n8/dk_sys.log
'

# N8e: 06_disk_layout REBUILD restarts stopped openbot containers
assert_ok "N8e: Disk REBUILD restarts stopped openbot and openbot-dind after remount" python3 -c '
with open("/tmp/rsz_calls.log", "r", encoding="utf-8") as f:
    lines = [l.strip() for l in f if l.strip()]
umount_idx = lines.index("umount /tmp/srv_rsz/openbot/workspace")
assert lines.index("docker stop openbot") < umount_idx
assert lines.index("docker stop openbot-dind") < umount_idx
assert "docker start openbot-dind" in lines[umount_idx:]
assert "docker start openbot" in lines[umount_idx:]
'

# N8f: Codex npm install does not write root-owned ~/.npm inside ADMIN_USER home
assert_ok "N8f: Codex npm scope does not override HOME to ADMIN_USER home" bash -c '
  rm -rf /tmp/test_n8/deploy_home/.npm
  mkdir -p /tmp/test_n8/deploy_home
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase6/01_agents_cli.sh
  _agents_cli_exec_cmd "printf \"%s\" \"\$HOME\" > /tmp/test_n8/codex_home.txt" "npm" "deploy" "/tmp/test_n8/deploy_home"
  test "$(cat /tmp/test_n8/codex_home.txt)" != "/tmp/test_n8/deploy_home"
'

# N8g: 02_gdrive_mount _GDRIVE_AUTH_RETRY re-prompts on retry after remote folder check fails
assert_ok "N8g: _GDRIVE_AUTH_RETRY re-prompts for token on interactive retry" bash -c '
  rm -rf /tmp/test_n8/gd
  mkdir -p /tmp/test_n8/gd/bin
  cat > /tmp/test_n8/gd/bin/rclone <<'\''EOF'\''
#!/usr/bin/env bash
if [[ "$*" == *" lsf "* ]]; then
  if grep -Fq "goodtok" /tmp/test_n8/gd/rclone.conf 2>/dev/null; then
    printf ".agents/\n"
    exit 0
  fi
  exit 1
fi
if [[ "$*" == *" mkdir "* ]]; then
  grep -Fq "goodtok" /tmp/test_n8/gd/rclone.conf 2>/dev/null && exit 0
  exit 1
fi
exit 0
EOF
  chmod +x /tmp/test_n8/gd/bin/rclone
  PATH="/tmp/test_n8/gd/bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase6/02_gdrive_mount.sh
  RCLONE_CONFIG_FILE=/tmp/test_n8/gd/rclone.conf
  FORCE_INTERACTIVE=1 DRY_RUN=0
  GDRIVE_CLIENT_ID="" GDRIVE_CLIENT_SECRET=""
  GDRIVE_RCLONE_TOKEN='\''{"access_token":"badtok"}'\''
  ! _gdrive_prompt_oauth_and_configure "gdrive" >/dev/null 2>&1 || true
  ! _gdrive_ensure_remote_folder "gdrive" ".agents" >/dev/null 2>&1 &&
  _GDRIVE_AUTH_RETRY=1
  _gdrive_prompt_oauth_and_configure "gdrive" <<< $'\''n\n1\n{"access_token":"goodtok"}\n'\'' >/dev/null 2>&1 &&
  grep -Fq "goodtok" /tmp/test_n8/gd/rclone.conf &&
  _gdrive_ensure_remote_folder "gdrive" ".agents" >/dev/null 2>&1
'

# N8h: 02_openbot openbot_check detects OPENBOT_EXPOSE_TRAEFIK drift & ignores bare ENABLE_GDRIVE_MOUNT=yes
assert_ok "N8h: openbot_check detects OPENBOT_EXPOSE_TRAEFIK drift and avoids premature gdrive bind" bash -c '
  rm -rf /tmp/test_n8/ob
  mkdir -p /tmp/test_n8/ob/openbot
  : > /tmp/test_n8/ob/openbot/.env
  : > /tmp/test_n8/ob/openbot/seccomp.json
  printf "services:\n  openbot:\n    image: x\n" > /tmp/test_n8/ob/openbot/docker-compose.yml
  source /work/vps/lib/common.sh
  source /work/vps/phases/phase4/02_openbot.sh
  SRV_ROOT=/tmp/test_n8/ob
  SYSTEMD_UNIT_DIR=/tmp/test_n8/ob/systemd
  GDRIVE_MOUNT_PATH=/tmp/test_n8/ob/gdrive
  ENABLE_GDRIVE_MOUNT=yes
  ! _openbot_gdrive_bind_enabled &&
  OPENBOT_EXPOSE_TRAEFIK=true
  ! openbot_check
'

# N9: Traefik 403 Forbidden prevention (Tailscale NoSNAT & IPv4-only port bindings)
rm -rf /tmp/test_n9
mkdir -p /tmp/test_n9/bin /tmp/test_n9/traefik/conf /tmp/test_n9/traefik/dynamic /tmp/test_n9/traefik/acme /tmp/test_n9/infra
cat > /tmp/test_n9/bin/tailscale <<'EOF'
#!/usr/bin/env bash
echo "tailscale $*" >> /tmp/test_n9/ts.log
case "${1:-}" in
  ip) echo "100.80.90.100" ;;
  debug)
    if [[ -f /tmp/test_n9/nosnat ]]; then
      echo '{"NoSNAT": true}'
    else
      echo '{"NoSNAT": false}'
    fi
    ;;
  set)
    if [[ "$*" == *"--snat-subnet-routes=false"* ]]; then
      touch /tmp/test_n9/nosnat
    fi
    ;;
esac
EOF
chmod +x /tmp/test_n9/bin/tailscale

# Prepare a managed Traefik stack that still has legacy wildcard ports ("80:80" / "443:443")
cat > /tmp/test_n9/traefik/conf/traefik.yml <<'EOF'
# Managed by VPS-Onboard — Traefik v3 static configuration (http01)
providers:
  docker:
    endpoint: "tcp://traefik-socket-proxy:2375"
metrics:
  prometheus:
    addRoutersLabels: true
entryPoints:
  postgres:
    address: ":5432"
certificatesResolvers:
  letsencrypt:
    acme:
      storage: /acme/acme.json
      httpChallenge:
        entryPoint: web
EOF
cat > /tmp/test_n9/traefik/docker-compose.yml <<'EOF'
# Managed by VPS-Onboard — Traefik v3 Compose
services:
  traefik-socket-proxy:
    image: tecnativa/docker-socket-proxy:v0.5.0
    container_name: traefik-socket-proxy
  traefik:
    image: traefik:v3.6.25
    container_name: traefik
    user: "65532:65532"
    cap_drop:
      - ALL
    sysctls:
      - net.ipv4.ip_unprivileged_port_start=80
    ports:
      - "80:80"
      - "443:443"
      - "100.80.90.100:5432:5432"
EOF
printf 'TRAEFIK_DASHBOARD_DOMAIN=traefik.myvps.dev\n' > /tmp/test_n9/traefik/.env
chmod 600 /tmp/test_n9/traefik/.env
: > /tmp/test_n9/traefik/acme/acme.json
chmod 600 /tmp/test_n9/traefik/acme/acme.json
chown 65532:65532 /tmp/test_n9/traefik/acme /tmp/test_n9/traefik/acme/acme.json

assert_ok "N9: traefik_hardening_check detects NoSNAT=false & legacy 80:80/443:443 and traefik_hardening_apply fixes both" bash -c '
  PATH="/tmp/test_n9/bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/lib/compose.sh
  source /work/vps/phases/phase2/02_traefik.sh
  source /work/vps/phases/phase2/03_traefik_hardening.sh
  SRV_ROOT=/tmp/test_n9
  VPS_ARCHIVE_DIR=/tmp/test_n9/infra/.reconfig-archives
  TRAEFIK_DIR=/tmp/test_n9/traefik
  TRAEFIK_ENV_FILE=/tmp/test_n9/traefik/.env
  TRAEFIK_DOMAIN_MODE=custom
  BASE_DOMAIN=myvps.dev
  TRAEFIK_ACME_MODE=http01
  TRAEFIK_DNS_PROVIDER=none
  NON_INTERACTIVE=1 DRY_RUN=0

  ! traefik_tailscale_snat_check &&
  ! traefik_hardening_check &&
  traefik_hardening_apply >/dev/null 2>&1 &&
  grep -qx "tailscale set --snat-subnet-routes=false" /tmp/test_n9/ts.log &&
  traefik_tailscale_snat_check &&
  grep -Fq "\"0.0.0.0:80:80\"" /tmp/test_n9/traefik/docker-compose.yml &&
  grep -Fq "\"0.0.0.0:443:443\"" /tmp/test_n9/traefik/docker-compose.yml &&
  ! grep -Eq "^[[:space:]]*- \"(80:80|443:443)\"$" /tmp/test_n9/traefik/docker-compose.yml &&
  traefik_hardening_check
'

assert_ok "N9: TAILSCALE_DISABLE_SNAT=false skips tailscale set and passes traefik_tailscale_snat_check" bash -c '
  rm -f /tmp/test_n9/nosnat /tmp/test_n9/ts.log
  PATH="/tmp/test_n9/bin:${PATH}"
  source /work/vps/lib/common.sh
  source /work/vps/lib/cleanup.sh
  source /work/vps/phases/phase2/02_traefik.sh
  TAILSCALE_DISABLE_SNAT=false
  traefik_tailscale_snat_check &&
  traefik_configure_tailscale_snat &&
  test ! -f /tmp/test_n9/ts.log
'

# ---------------------------------------------------------------------------
# Final Summary
# ---------------------------------------------------------------------------
echo ""
echo "=== Test Summary: PASS=${PASS_COUNT}, FAIL=${FAIL_COUNT} ==="
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
exit 0
