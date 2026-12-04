#!/usr/bin/env bash
# Block 3: Swap Configuration (Half or Quarter of Total RAM)
# - Detects total RAM from /proc/meminfo and computes 1/2 RAM and 1/4 RAM targets.
# - If active swap already matches ~1/2 total RAM (within tolerance), logs [OK] and skips.
# - Otherwise shows current state and prompts user to choose 1/2 RAM, 1/4 RAM, or skip.
# - Uses fallocate (with dd fallback), chmod 600, mkswap, swapon, idempotent /etc/fstab,
#   and idempotent vm.swappiness sysctl tuning.

MEMINFO_FILE="${MEMINFO_FILE:-/proc/meminfo}"
SWAPFILE_PATH="${SWAPFILE_PATH:-/swapfile}"
SWAP_SWAPPINESS="${SWAP_SWAPPINESS:-10}"
SWAP_SKIP_SPACE_CHECK="${SWAP_SKIP_SPACE_CHECK:-0}"

get_total_ram_mib() {
  local mem_kb=""
  mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' "$MEMINFO_FILE" 2>/dev/null || true)"
  if [[ -z "$mem_kb" || "$mem_kb" -le 0 ]]; then
    printf '0\n'
    return 1
  fi
  printf '%s\n' $((mem_kb / 1024))
}

align_64_mib() {
  local val="$1"
  local min_val="$2"
  local aligned=$(( ((val + 32) / 64) * 64 ))
  if [[ "$aligned" -lt "$min_val" ]]; then
    aligned="$min_val"
  fi
  printf '%s\n' "$aligned"
}

get_active_swap_mib() {
  if ! cmd_exists swapon; then
    printf '0\n'
    return 0
  fi
  local total_bytes=""
  total_bytes="$(swapon --show=SIZE --bytes --noheadings 2>/dev/null | awk '{sum += $1} END {printf "%.0f", sum+0}')"
  if [[ -z "$total_bytes" || "$total_bytes" -le 0 ]]; then
    printf '0\n'
    return 0
  fi
  printf '%s\n' $((total_bytes / 1024 / 1024))
}

# Returns 0 if current_mib is within ±10% (or ±256 MiB, whichever is larger) of ram_mib / 2.
swap_matches_half_ram() {
  local current_mib="$1"
  local ram_mib="$2"
  local target=$((ram_mib / 2))
  local tol=$((target / 10))
  if [[ "$tol" -lt 256 ]]; then
    tol=256
  fi
  local diff=$((current_mib - target))
  if [[ "$diff" -lt 0 ]]; then
    diff=$((-diff))
  fi
  [[ "$diff" -le "$tol" ]]
}

configure_swappiness() {
  local sysctl_dir
  sysctl_dir="$(dirname "$SYSCTL_SWAP_FILE")"
  mkdir -p "$sysctl_dir"

  if [[ -f "$SYSCTL_SWAP_FILE" ]] && grep -Eq "^[[:space:]]*vm\.swappiness[[:space:]]*=[[:space:]]*${SWAP_SWAPPINESS}[[:space:]]*$" "$SYSCTL_SWAP_FILE"; then
    log_ok "Sysctl vm.swappiness=${SWAP_SWAPPINESS} already set in $SYSCTL_SWAP_FILE."
  else
    printf '# Managed by Debian 13 VPS bootstrap script\nvm.swappiness=%s\n' "$SWAP_SWAPPINESS" > "$SYSCTL_SWAP_FILE"
    log_ok "Set vm.swappiness=${SWAP_SWAPPINESS} in $SYSCTL_SWAP_FILE."
  fi

  if cmd_exists sysctl; then
    if ! sysctl -w "vm.swappiness=${SWAP_SWAPPINESS}" >/dev/null 2>&1; then
      log_warn "Could not apply sysctl vm.swappiness=${SWAP_SWAPPINESS} live (normal inside unprivileged containers)."
    fi
  fi
}

apply_swap_size() {
  local target_mib="$1"

  if [[ "$SWAP_SKIP_SPACE_CHECK" != "1" ]]; then
    local avail_mib=""
    local swap_dir
    swap_dir="$(dirname "$SWAPFILE_PATH")"
    mkdir -p "$swap_dir"
    avail_mib="$(df -Pm "$swap_dir" | awk 'NR==2 {print $4}')"
    local needed_mib=$((target_mib + 5120))
    if [[ -n "$avail_mib" && "$avail_mib" -lt "$needed_mib" ]]; then
      log_err "Insufficient free space in $swap_dir (${avail_mib} MiB available; need ${needed_mib} MiB including 5 GiB headroom)."
      return 1
    fi
  fi

  # Safely deactivate existing swapfile if active
  if cmd_exists swapon && swapon --show=NAME --noheadings 2>/dev/null | grep -Fxq "$SWAPFILE_PATH"; then
    log_info "Deactivating existing swap at $SWAPFILE_PATH..."
    swapoff "$SWAPFILE_PATH" || {
      log_err "Failed to swapoff $SWAPFILE_PATH (insufficient free RAM to drain swap?)."
      return 1
    }
  fi

  rm -f "$SWAPFILE_PATH"

  if ! fallocate -l "${target_mib}M" "$SWAPFILE_PATH" 2>/dev/null; then
    log_info "fallocate failed or unsupported; falling back to dd..."
    dd if=/dev/zero of="$SWAPFILE_PATH" bs=1M count="$target_mib" status=none || return 1
  fi

  chmod 600 "$SWAPFILE_PATH" || return 1
  mkswap "$SWAPFILE_PATH" >/dev/null || return 1

  if ! swapon "$SWAPFILE_PATH" 2>/dev/null; then
    # Some filesystems require a contiguous non-sparse file allocated via dd
    log_warn "swapon rejected fallocate'd file; retrying with dd..."
    rm -f "$SWAPFILE_PATH"
    dd if=/dev/zero of="$SWAPFILE_PATH" bs=1M count="$target_mib" status=none || return 1
    chmod 600 "$SWAPFILE_PATH" || return 1
    mkswap "$SWAPFILE_PATH" >/dev/null || return 1
    swapon "$SWAPFILE_PATH" || return 1
  fi

  ensure_fstab_entry "$SWAPFILE_PATH" "$SWAPFILE_PATH none swap sw 0 0"
  configure_swappiness
  return 0
}

run_block_swap() {
  log_section "Block 3: Swap Configuration"

  local ram_mib=""
  ram_mib="$(get_total_ram_mib)" || {
    log_warn "Could not determine total RAM from $MEMINFO_FILE — skipping swap."
    COUNT_WARN=$((COUNT_WARN + 1))
    return 0
  }

  local half_mib quarter_mib current_swap_mib
  half_mib="$(align_64_mib $((ram_mib / 2)) 256)"
  quarter_mib="$(align_64_mib $((ram_mib / 4)) 128)"
  current_swap_mib="$(get_active_swap_mib)"

  if [[ "$current_swap_mib" -gt 0 ]] && swap_matches_half_ram "$current_swap_mib" "$ram_mib"; then
    log_ok "Swap is already active (${current_swap_mib} MiB ≈ 1/2 of ${ram_mib} MiB total RAM) — skipping."
    COUNT_OK=$((COUNT_OK + 1))
    return 0
  fi

  local header=""
  if [[ "$current_swap_mib" -gt 0 ]]; then
    header="$(printf 'Total RAM: %s MiB | Current active swap: %s MiB (does not match 1/2 RAM: %s MiB)\n  [1] Half RAM (1/2):    %s MiB\n  [2] Quarter RAM (1/4): %s MiB (conserves space on 100 GB disk)\n  [3] Skip / keep current swap (default)' \
      "$ram_mib" "$current_swap_mib" "$half_mib" "$half_mib" "$quarter_mib")"
  else
    header="$(printf 'Total RAM: %s MiB | Swap is currently OFF\n  [1] Half RAM (1/2):    %s MiB\n  [2] Quarter RAM (1/4): %s MiB (conserves space on 100 GB disk)\n  [3] Skip / leave swap off (default)' \
      "$ram_mib" "$half_mib" "$quarter_mib")"
  fi

  local choice=""
  choice="$(prompt_choice "$header" "Select swap option [1/2/3]" "Skip if swap is managed at the hypervisor/host level or you want no changes.")"

  local target_mib=""
  case "$choice" in
    1|half|HALF) target_mib="$half_mib" ;;
    2|quarter|QUARTER) target_mib="$quarter_mib" ;;
    *)
      log_skip "Swap configuration"
      COUNT_SKIP=$((COUNT_SKIP + 1))
      return 0
      ;;
  esac

  log_run "Configuring swap (${target_mib} MiB at $SWAPFILE_PATH)"
  if apply_swap_size "$target_mib"; then
    log_ok "Swap configured (${target_mib} MiB) and persisted in $FSTAB_FILE."
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    log_warn "Swap configuration failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}
