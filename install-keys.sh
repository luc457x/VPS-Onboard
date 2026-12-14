#!/usr/bin/env bash
# Install GitHub public keys into ~/.ssh/authorized_keys
# Usage: curl -fsSL <RAW_URL> | bash
set -euo pipefail

_is_valid_github_user() {
  local user="$1"
  [[ -n "$user" && "${#user}" -le 39 ]] || return 1
  [[ "$user" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$ ]]
}

_is_valid_ssh_pubkey() {
  local line="$1"
  [[ "$line" =~ ^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]
}

main() {
  local gh_user keys ssh_dir auth choice added key count=0 tmp_auth=""

  if ( : </dev/tty ) 2>/dev/null; then
    exec 3</dev/tty
  else
    exec 3<&0
  fi

  read -r -u 3 -p "GitHub username: " gh_user
  gh_user="${gh_user//[[:space:]]/}"
  if ! _is_valid_github_user "$gh_user"; then
    echo "Invalid GitHub username '${gh_user}'." >&2
    exit 1
  fi

  if ! keys=$(curl -fsSL "https://github.com/${gh_user}.keys"); then
    echo "Failed to fetch keys for '$gh_user'." >&2
    exit 1
  fi

  local valid_keys=""
  while IFS= read -r key; do
    key="${key%$'\r'}"
    [ -z "$key" ] && continue
    if ! _is_valid_ssh_pubkey "$key"; then
      echo "Refusing unexpected non-SSH key entry from GitHub response." >&2
      exit 1
    fi
    valid_keys+="${key}"$'\n'
    count=$((count + 1))
  done <<< "$keys"

  if [ "$count" -eq 0 ]; then
    echo "User '$gh_user' has no valid public keys on GitHub." >&2
    exit 1
  fi

  echo
  echo "Found ${count} key(s):"
  printf '%s' "$valid_keys" | awk '{print "  - " $1 " ..." substr($2, length($2)-15)}'
  echo

  ssh_dir="$HOME/.ssh"
  auth="$ssh_dir/authorized_keys"
  mkdir -p "$ssh_dir"
  chmod 700 "$ssh_dir"
  if [ ! -f "$auth" ]; then
    install -m 600 /dev/null "$auth"
  else
    chmod 600 "$auth"
  fi

  echo "How do you want to install them?"
  echo "  1) Replace existing keys (substitute)"
  echo "  2) Merge with existing keys (mix)"
  read -r -u 3 -p "Choice [1/2]: " choice
  exec 3<&-

  tmp_auth="$(mktemp "${ssh_dir}/.authorized_keys.XXXXXX")"
  trap 'rm -f "${tmp_auth:-}"' EXIT
  chmod 600 "$tmp_auth"

  case "$choice" in
    1)
      if [ -s "$auth" ]; then
        install -m 600 "$auth" "${auth}.bak.$(date +%s)"
        echo "Backup saved (mode 0600)."
      fi
      printf '%s' "$valid_keys" > "$tmp_auth"
      mv "$tmp_auth" "$auth"
      tmp_auth=""
      ;;
    2)
      cp -p "$auth" "$tmp_auth"
      if [ -s "$tmp_auth" ] && [ -n "$(tail -c 1 "$tmp_auth")" ]; then
        printf '\n' >> "$tmp_auth"
      fi
      added=0
      while IFS= read -r key; do
        [ -z "$key" ] && continue
        if ! grep -qxF "$key" "$tmp_auth"; then
          printf '%s\n' "$key" >> "$tmp_auth"
          added=$((added + 1))
        fi
      done <<< "$valid_keys"
      mv "$tmp_auth" "$auth"
      tmp_auth=""
      echo "$added new key(s) added (duplicates skipped)."
      ;;
    *)
      echo "Invalid choice. Aborting." >&2
      exit 1
      ;;
  esac

  chmod 600 "$auth"
  echo "Done. Keys installed to $auth"
}

main "$@"
