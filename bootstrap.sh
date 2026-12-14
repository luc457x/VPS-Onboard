#!/usr/bin/env bash
# Zero-residue installer for VPS-Onboard (`config` CLI).
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/luc457x/VPS-Onboard/master/bootstrap.sh | sudo bash
set -euo pipefail

VPS_ONBOARD_REPO="${VPS_ONBOARD_REPO:-luc457x/VPS-Onboard}"
VPS_ONBOARD_REF="${VPS_ONBOARD_REF:-master}"
VPS_ONBOARD_TARBALL_URL="${VPS_ONBOARD_TARBALL_URL:-https://github.com/${VPS_ONBOARD_REPO}/archive/refs/heads/${VPS_ONBOARD_REF}.tar.gz}"
VPS_ONBOARD_INSTALL_DIR="${VPS_ONBOARD_INSTALL_DIR:-/usr/local/lib/vps-onboard}"
VPS_ONBOARD_BIN_DIR="${VPS_ONBOARD_BIN_DIR:-/usr/local/bin}"
VPS_BOOTSTRAP_NO_LAUNCH="${VPS_BOOTSTRAP_NO_LAUNCH:-0}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  printf 'Error: bootstrap.sh must run as root (try: curl -fsSL ... | sudo bash).\n' >&2
  exit 1
fi

for req in curl tar bash; do
  if ! command -v "$req" >/dev/null 2>&1; then
    printf 'Error: required command "%s" not found.\n' "$req" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d)"
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

TARBALL="${TMP_DIR}/vps-onboard.tar.gz"
SRC_DIR="${TMP_DIR}/src"
mkdir -p "$SRC_DIR"

printf '[RUN] Downloading VPS-Onboard (%s)...\n' "$VPS_ONBOARD_REF"
curl -fsSL "$VPS_ONBOARD_TARBALL_URL" -o "$TARBALL"
tar -xzf "$TARBALL" --no-same-owner --strip-components=1 -C "$SRC_DIR"

VPS_ONBOARD_REPO="$VPS_ONBOARD_REPO" \
VPS_ONBOARD_REF="$VPS_ONBOARD_REF" \
VPS_ONBOARD_TARBALL_URL="$VPS_ONBOARD_TARBALL_URL" \
VPS_ONBOARD_INSTALL_DIR="$VPS_ONBOARD_INSTALL_DIR" \
VPS_ONBOARD_BIN_DIR="$VPS_ONBOARD_BIN_DIR" \
  bash "${SRC_DIR}/install.sh" --install-cli

# Clean temp directory before launching interactive `config`
cleanup
TMP_DIR=""

if [[ "$VPS_BOOTSTRAP_NO_LAUNCH" == "1" ]]; then
  exit 0
fi

if ( : <>/dev/tty ) 2>/dev/null; then
  exec "${VPS_ONBOARD_BIN_DIR}/config" "$@" </dev/tty >/dev/tty 2>&1
fi

printf '[OK] VPS-Onboard installed. Run anytime with: sudo config\n'
