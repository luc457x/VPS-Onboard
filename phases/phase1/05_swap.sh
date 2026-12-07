#!/usr/bin/env bash
# Phase 1 Block 5: Swap Configuration (Full 1x, Half 1/2, or Quarter 1/4 of Total RAM)
# - Detects total RAM from /proc/meminfo and computes 1x (recommended), 1/2, and 1/4 RAM targets.
# - If active swap already matches the target (default 1x RAM, within tolerance), logs [OK] and skips.
# - Otherwise shows current state and prompts user to choose 1x RAM, 1/2 RAM, 1/4 RAM, or skip.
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

# Returns 0 if current_mib is within ±10% (or ±256 MiB, whichever is larger) of target_mib.
swap_matches_target_mib() {
  local current_mib="$1"
  local target="$2"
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
  local eff_swappiness="${SWAPPINESS:-$SWAP_SWAPPINESS}"
  if [[ "${VPS_RECONFIGURING:-0}" == "1" ]] && is_interactive && [[ "$DRY_RUN" != "1" ]]; then
    local input_sw=""
    printf 'vm.swappiness (0-100) [%s]: ' "$eff_swappiness"
    if IFS= read -r input_sw; then
      input_sw="${input_sw#"${input_sw%%[![:space:]]*}"}"
      input_sw="${input_sw%"${input_sw##*[![:space:]]}"}"
      if [[ -n "$input_sw" ]]; then
        if [[ "$input_sw" =~ ^[0-9]+$ && "$input_sw" -ge 0 && "$input_sw" -le 100 ]]; then
          eff_swappiness="$input_sw"
          export SWAPPINESS="$eff_swappiness"
          if [[ -f "${ENV_FILE:-}" ]]; then
            set_env_var "SWAPPINESS" "$eff_swappiness" "$ENV_FILE" || true
          fi
        else
          log_warn "Invalid swappiness '${input_sw}' — keeping ${eff_swappiness}."
        fi
      fi
    fi
  fi

  local sysctl_dir
  sysctl_dir="$(dirname "$SYSCTL_SWAP_FILE")"
  mkdir -p "$sysctl_dir"

  if [[ -f "$SYSCTL_SWAP_FILE" ]] && grep -Eq "^[[:space:]]*vm\.swappiness[[:space:]]*=[[:space:]]*${eff_swappiness}[[:space:]]*$" "$SYSCTL_SWAP_FILE"; then
    log_ok "Sysctl vm.swappiness=${eff_swappiness} already set in $SYSCTL_SWAP_FILE."
  else
    archive_config_file "$SYSCTL_SWAP_FILE" "swap" || true
    printf '# Managed by Debian 13 VPS bootstrap script\nvm.swappiness=%s\n' "$eff_swappiness" > "$SYSCTL_SWAP_FILE"
    prune_old_archives "swap" "$(basename "$SYSCTL_SWAP_FILE")" || true
    prune_inline_backups "$SYSCTL_SWAP_FILE" 0 || true
    log_ok "Set vm.swappiness=${eff_swappiness} in $SYSCTL_SWAP_FILE."
  fi

  if cmd_exists sysctl; then
    if ! sysctl -w "vm.swappiness=${eff_swappiness}" >/dev/null 2>&1; then
      log_warn "Could not apply sysctl vm.swappiness=${eff_swappiness} live (normal inside unprivileged containers)."
    fi
  fi
}

disable_swapfile() {
  if cmd_exists swapon && swapon --show=NAME --noheadings 2>/dev/null | grep -Fxq "$SWAPFILE_PATH"; then
    log_info "Deactivating swap at $SWAPFILE_PATH..."
    swapoff "$SWAPFILE_PATH" || {
      log_err "Failed to swapoff $SWAPFILE_PATH (insufficient free RAM to drain swap?)."
      return 1
    }
  fi
  safe_remove_file "$SWAPFILE_PATH" "swap disabled" || return 1
  remove_fstab_entry "$SWAPFILE_PATH" || true
  return 0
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
  log_section "Phase 1 Block 5: Swap Configuration"

  local ram_mib=""
  ram_mib="$(get_total_ram_mib)" || {
    log_warn "Could not determine total RAM from $MEMINFO_FILE — skipping swap."
    COUNT_WARN=$((COUNT_WARN + 1))
    return 0
  }

  local full_mib half_mib quarter_mib current_swap_mib
  full_mib="$(align_64_mib "$ram_mib" 512)"
  half_mib="$(align_64_mib $((ram_mib / 2)) 256)"
  quarter_mib="$(align_64_mib $((ram_mib / 4)) 128)"
  current_swap_mib="$(get_active_swap_mib)"

  local swap_mode="${SWAP_MODE:-ask}"
  local expected_mib="$full_mib"
  local expected_label="1x"
  case "${swap_mode,,}" in
    half)
      expected_mib="$half_mib"
      expected_label="1/2"
      ;;
    quarter)
      expected_mib="$quarter_mib"
      expected_label="1/4"
      ;;
  esac

  local reconfiguring_swap=0
  if [[ "$current_swap_mib" -gt 0 ]] && swap_matches_target_mib "$current_swap_mib" "$expected_mib"; then
    log_ok "Swap is already active (${current_swap_mib} MiB ≈ ${expected_label} of ${ram_mib} MiB total RAM) — skipping."
    COUNT_OK=$((COUNT_OK + 1))
    if ! prompt_reconfigure \
      "Swap configuration" \
      "Reconfigure swap size or swappiness?" \
      "Skip (default) to keep current ${current_swap_mib} MiB swap untouched."; then
      return 0
    fi
    reconfiguring_swap=1
  fi

  local header=""
  if [[ "$reconfiguring_swap" -eq 1 ]]; then
    header="$(printf 'Total RAM: %s MiB | Current active swap: %s MiB\n  [1] Full RAM (1x, recommended): %s MiB\n  [2] Half RAM (1/2):             %s MiB\n  [3] Quarter RAM (1/4):          %s MiB (conserves space on 100 GB disk)\n  [4] Disable & remove swapfile (%s)\n  [5] Skip / keep current swap (default)' \
      "$ram_mib" "$current_swap_mib" "$full_mib" "$half_mib" "$quarter_mib" "$SWAPFILE_PATH")"
  elif [[ "$current_swap_mib" -gt 0 ]]; then
    header="$(printf 'Total RAM: %s MiB | Current active swap: %s MiB (does not match %s RAM: %s MiB)\n  [1] Full RAM (1x, recommended): %s MiB\n  [2] Half RAM (1/2):             %s MiB\n  [3] Quarter RAM (1/4):          %s MiB (conserves space on 100 GB disk)\n  [4] Skip / keep current swap (default)' \
      "$ram_mib" "$current_swap_mib" "$expected_label" "$expected_mib" "$full_mib" "$half_mib" "$quarter_mib")"
  else
    header="$(printf 'Total RAM: %s MiB | Swap is currently OFF\n  [1] Full RAM (1x, recommended): %s MiB\n  [2] Half RAM (1/2):             %s MiB\n  [3] Quarter RAM (1/4):          %s MiB (conserves space on 100 GB disk)\n  [4] Skip / leave swap off (default)' \
      "$ram_mib" "$full_mib" "$half_mib" "$quarter_mib")"
  fi

  local choice=""
  if [[ "$reconfiguring_swap" -eq 1 ]]; then
    choice="$(prompt_choice "$header" "Select swap option [1/2/3/4/5]" "Skip (default) to keep current swap untouched.")"
  else
    case "${swap_mode,,}" in
      full)
        if [[ "$DRY_RUN" == "1" ]]; then
          log_skip "[dry-run] Would configure swap via SWAP_MODE=full (${full_mib} MiB)."
          COUNT_SKIP=$((COUNT_SKIP + 1))
          return 0
        fi
        log_info "SWAP_MODE=full — configuring ${full_mib} MiB swap without prompt."
        choice="full"
        ;;
      half)
        if [[ "$DRY_RUN" == "1" ]]; then
          log_skip "[dry-run] Would configure swap via SWAP_MODE=half (${half_mib} MiB)."
          COUNT_SKIP=$((COUNT_SKIP + 1))
          return 0
        fi
        log_info "SWAP_MODE=half — configuring ${half_mib} MiB swap without prompt."
        choice="half"
        ;;
      quarter)
        if [[ "$DRY_RUN" == "1" ]]; then
          log_skip "[dry-run] Would configure swap via SWAP_MODE=quarter (${quarter_mib} MiB)."
          COUNT_SKIP=$((COUNT_SKIP + 1))
          return 0
        fi
        log_info "SWAP_MODE=quarter — configuring ${quarter_mib} MiB swap without prompt."
        choice="quarter"
        ;;
      skip|no|false|0)
        log_skip "SWAP_MODE=${swap_mode} — skipping swap configuration."
        COUNT_SKIP=$((COUNT_SKIP + 1))
        return 0
        ;;
      ask|"")
        choice="$(prompt_choice "$header" "Select swap option [1/2/3/4]" "Skip if swap is managed at the hypervisor/host level or you want no changes.")"
        ;;
      *)
        log_warn "Unknown SWAP_MODE='${swap_mode}'; falling back to prompt."
        choice="$(prompt_choice "$header" "Select swap option [1/2/3/4]" "Skip if swap is managed at the hypervisor/host level or you want no changes.")"
        ;;
    esac
  fi

  local target_mib=""
  case "$choice" in
    1|full|FULL) target_mib="$full_mib" ;;
    2|half|HALF) target_mib="$half_mib" ;;
    3|quarter|QUARTER) target_mib="$quarter_mib" ;;
    4|disable|DISABLE)
      if [[ "$reconfiguring_swap" -eq 1 ]]; then
        log_run "Disabling and removing swapfile ($SWAPFILE_PATH)"
        if disable_swapfile; then
          log_ok "Swap disabled and ${SWAPFILE_PATH} removed."
          COUNT_RUN=$((COUNT_RUN + 1))
        else
          log_warn "Failed to disable swapfile (continuing)."
          COUNT_WARN=$((COUNT_WARN + 1))
        fi
        return 0
      fi
      log_skip "Swap configuration"
      COUNT_SKIP=$((COUNT_SKIP + 1))
      return 0
      ;;
    *)
      log_skip "Swap configuration"
      COUNT_SKIP=$((COUNT_SKIP + 1))
      return 0
      ;;
  esac

  log_run "Configuring swap (${target_mib} MiB at $SWAPFILE_PATH)"
  local prev_reconf="${VPS_RECONFIGURING:-0}"
  if [[ "$reconfiguring_swap" -eq 1 ]]; then
    export VPS_RECONFIGURING=1
  fi
  if apply_swap_size "$target_mib"; then
    export VPS_RECONFIGURING="$prev_reconf"
    log_ok "Swap configured (${target_mib} MiB) and persisted in $FSTAB_FILE."
    COUNT_RUN=$((COUNT_RUN + 1))
  else
    export VPS_RECONFIGURING="$prev_reconf"
    log_warn "Swap configuration failed (continuing)."
    COUNT_WARN=$((COUNT_WARN + 1))
  fi
  return 0
}
