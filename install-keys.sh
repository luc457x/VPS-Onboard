#!/usr/bin/env bash
# Install GitHub public keys into ~/.ssh/authorized_keys
# Usage: curl -fsSL <RAW_URL> | bash
set -euo pipefail

main() {
  local gh_user keys ssh_dir auth choice added key

  read -rp "GitHub username: " gh_user </dev/tty
  gh_user="${gh_user//[[:space:]]/}"
  if [ -z "$gh_user" ]; then
    echo "No username given."
    exit 1
  fi

  if ! keys=$(curl -fsSL "https://github.com/${gh_user}.keys"); then
    echo "Failed to fetch keys for '$gh_user'."
    exit 1
  fi
  if [ -z "$keys" ]; then
    echo "User '$gh_user' has no public keys on GitHub."
    exit 1
  fi

  echo
  echo "Found $(printf '%s\n' "$keys" | wc -l | tr -d ' ') key(s):"
  printf '%s\n' "$keys" | awk '{print "  - " $1 " ..." substr($2, length($2)-15)}'
  echo

  ssh_dir="$HOME/.ssh"
  auth="$ssh_dir/authorized_keys"
  mkdir -p "$ssh_dir"
  chmod 700 "$ssh_dir"
  touch "$auth"
  chmod 600 "$auth"

  echo "How do you want to install them?"
  echo "  1) Replace existing keys (substitute)"
  echo "  2) Merge with existing keys (mix)"
  read -rp "Choice [1/2]: " choice </dev/tty

  case "$choice" in
    1)
      if [ -s "$auth" ]; then
        cp "$auth" "$auth.bak.$(date +%s)"
        echo "Backup saved."
      fi
      printf '%s\n' "$keys" > "$auth"
      ;;
    2)
      if [ -s "$auth" ] && [ -n "$(tail -c 1 "$auth")" ]; then
        printf '\n' >> "$auth"
      fi
      added=0
      while IFS= read -r key; do
        [ -z "$key" ] && continue
        if ! grep -qxF "$key" "$auth"; then
          printf '%s\n' "$key" >> "$auth"
          added=$((added + 1))
        fi
      done <<< "$keys"
      echo "$added new key(s) added (duplicates skipped)."
      ;;
    *)
      echo "Invalid choice. Aborting."
      exit 1
      ;;
  esac

  chmod 600 "$auth"
  echo "Done. Keys installed to $auth"
}

main "$@"
