#!/usr/bin/env bash
# Pure Bash zero-dependency ANSI TUI for `config` (with plain-TTY fallback).
# Designed to be sourced after lib/common.sh under `set -uo pipefail`.

_TUI_SELECTED_INDEX=0
_TUI_CURSOR_HIDDEN=0
_TUI_PREV_INT_TRAP=""
_TUI_PREV_TERM_TRAP=""

tui_is_supported() {
  [[ -t 0 && -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]
}

_tui_hide_cursor() {
  if tui_is_supported && [[ "$_TUI_CURSOR_HIDDEN" -eq 0 ]]; then
    printf '\033[?25l'
    _TUI_CURSOR_HIDDEN=1
  fi
}

_tui_show_cursor() {
  if [[ "$_TUI_CURSOR_HIDDEN" -eq 1 ]]; then
    printf '\033[?25h'
    _TUI_CURSOR_HIDDEN=0
  fi
}

_tui_on_signal() {
  local sig="$1"
  _tui_show_cursor
  trap - INT TERM
  kill -s "$sig" "$$"
}

_tui_restore_traps() {
  _tui_show_cursor
  if [[ -n "$_TUI_PREV_INT_TRAP" ]]; then
    eval "$_TUI_PREV_INT_TRAP"
  else
    trap - INT
  fi
  if [[ -n "$_TUI_PREV_TERM_TRAP" ]]; then
    eval "$_TUI_PREV_TERM_TRAP"
  else
    trap - TERM
  fi
}

_tui_host_summary_values() {
  local host_name="unknown" os_name="Debian 13" ts_ip="not connected" cli_ver="dev"
  if cmd_exists hostname; then
    host_name="$(hostname 2>/dev/null || printf 'unknown')"
  fi
  if [[ -f /etc/os-release ]]; then
    local pretty=""
    pretty="$(awk -F= '/^PRETTY_NAME=/{gsub(/^"|"$/, "", $2); print $2; exit}' /etc/os-release 2>/dev/null || true)"
    [[ -n "$pretty" ]] && os_name="$pretty"
  fi
  if cmd_exists tailscale; then
    local raw_ts=""
    raw_ts="$(tailscale ip -4 2>/dev/null | head -n 1 || true)"
    if [[ -n "$raw_ts" ]]; then
      ts_ip="$raw_ts"
    fi
  fi
  local ver_file="${VPS_ONBOARD_INSTALL_DIR:-/usr/local/lib/vps-onboard}/VERSION"
  if [[ ! -f "$ver_file" && -f "${SCRIPT_DIR:-}/VERSION" ]]; then
    ver_file="${SCRIPT_DIR}/VERSION"
  fi
  if [[ -f "$ver_file" ]]; then
    cli_ver="$(head -n 1 "$ver_file" 2>/dev/null || printf 'dev')"
  fi
  printf '%s|%s|%s|%s\n' "$host_name" "$os_name" "$ts_ip" "$cli_ver"
}

tui_render_header() {
  local summary="" host_name="" os_name="" ts_ip="" cli_ver=""
  summary="$(_tui_host_summary_values)"
  IFS='|' read -r host_name os_name ts_ip cli_ver <<< "$summary"

  local mode_badge="LIVE"
  local mode_color="${_C_GREEN:-}"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    mode_badge="DRY-RUN"
    mode_color="${_C_YELLOW:-}"
  fi

  local c_cyan="${_C_CYAN:-}" c_bold="${_C_BOLD:-}" c_dim="${_C_DIM:-}" c_reset="${_C_RESET:-}"
  printf '%s╭────────────────────────────────────────────────────────────────────────%s\n' "$c_cyan" "$c_reset"
  printf '%s│%s  %sVPS-Onboard%s %sconfig%s %s(%s)%s   %s[%s]%s\n' \
    "$c_cyan" "$c_reset" \
    "$c_bold" "$c_reset" "$c_cyan" "$c_reset" "$c_dim" "$cli_ver" "$c_reset" \
    "$mode_color" "$mode_badge" "$c_reset"
  printf '%s│%s  %sHost:%s %-18s  %sTailscale:%s %-16s  %sOS:%s %s\n' \
    "$c_cyan" "$c_reset" \
    "$c_dim" "$c_reset" "$host_name" \
    "$c_dim" "$c_reset" "$ts_ip" \
    "$c_dim" "$c_reset" "$os_name"
  printf '%s│%s  %sEnv:%s  %s\n' \
    "$c_cyan" "$c_reset" \
    "$c_dim" "$c_reset" "${ENV_FILE:-/srv/infra/.env}"
  printf '%s╰────────────────────────────────────────────────────────────────────────%s\n' "$c_cyan" "$c_reset"
}

# tui_select_menu "<title>" "<subtitle>" <default_idx> "<label|desc>" ...
# Sets _TUI_SELECTED_INDEX (0-based) and returns 0 on selection, 1 on Esc/q/EOF.
tui_select_menu() {
  local title="$1"
  local subtitle="$2"
  local default_idx="${3:-0}"
  shift 3
  local items=("$@")
  local count="${#items[@]}"
  (( count > 0 )) || return 1

  if (( default_idx < 0 || default_idx >= count )); then
    default_idx=0
  fi

  if ! tui_is_supported; then
    printf '\n=== %s ===\n' "$title"
    [[ -n "$subtitle" ]] && printf '%s\n' "$subtitle"
    local i=0 label="" desc=""
    for (( i=0; i<count; i++ )); do
      label="${items[$i]%%|*}"
      desc="${items[$i]#*|}"
      if [[ "$desc" == "${items[$i]}" ]]; then
        desc=""
      fi
      printf '  %d) %s%s\n' $((i + 1)) "$label" "${desc:+ — $desc}"
    done
    local ans=""
    while true; do
      printf 'Select [1-%d, default %d, q=back]: ' "$count" $((default_idx + 1))
      if ! IFS= read -r ans; then
        printf '\n'
        return 1
      fi
      ans="${ans//[[:space:]]/}"
      if [[ -z "$ans" ]]; then
        _TUI_SELECTED_INDEX="$default_idx"
        return 0
      fi
      if [[ "$ans" == "q" || "$ans" == "Q" ]]; then
        return 1
      fi
      if [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= count )); then
        _TUI_SELECTED_INDEX=$((ans - 1))
        return 0
      fi
      printf 'Invalid selection "%s" — enter 1-%d, press Enter for %d, or q to go back.\n' "$ans" "$count" $((default_idx + 1)) >&2
    done
  fi

  local idx="$default_idx"
  local c_cyan="${_C_CYAN:-}" c_bold="${_C_BOLD:-}" c_dim="${_C_DIM:-}" c_reset="${_C_RESET:-}"
  _TUI_PREV_INT_TRAP="$(trap -p INT || true)"
  _TUI_PREV_TERM_TRAP="$(trap -p TERM || true)"
  trap '_tui_on_signal INT' INT
  trap '_tui_on_signal TERM' TERM
  trap '_tui_restore_traps' RETURN

  while true; do
    _tui_hide_cursor
    printf '\033[2J\033[H'
    tui_render_header
    printf '\n  %s%s%s\n' "$c_bold" "$title" "$c_reset"
    if [[ -n "$subtitle" ]]; then
      printf '  %s%s%s\n' "$c_dim" "$subtitle" "$c_reset"
    fi
    printf '\n'

    local i=0 label="" desc=""
    for (( i=0; i<count; i++ )); do
      label="${items[$i]%%|*}"
      desc="${items[$i]#*|}"
      if [[ "$desc" == "${items[$i]}" ]]; then
        desc=""
      fi
      if [[ "$i" -eq "$idx" ]]; then
        printf '  %s❯%s %s%d. %s%s\n' "$c_cyan" "$c_reset" "$c_bold" $((i + 1)) "$label" "$c_reset"
        if [[ -n "$desc" ]]; then
          printf '       %s%s%s\n' "$c_cyan" "$desc" "$c_reset"
        fi
      else
        printf '    %s%d. %s%s\n' "$c_dim" $((i + 1)) "$label" "$c_reset"
        if [[ -n "$desc" ]]; then
          printf '       %s%s%s\n' "$c_dim" "$desc" "$c_reset"
        fi
      fi
    done

    local max_jump="$count"
    (( max_jump > 9 )) && max_jump=9
    printf '\n  %s↑/↓ move · 1-%d jump · Enter select · q/Esc back%s\n' "$c_dim" "$max_jump" "$c_reset"

    local key="" seq1="" seq2=""
    if ! IFS= read -rsn1 key; then
      _tui_show_cursor
      return 1
    fi

    if [[ "$key" == $'\033' ]]; then
      seq1=""
      if IFS= read -rsn1 -t 0.05 seq1; then
        if [[ "$seq1" == "[" || "$seq1" == "O" ]]; then
          seq2=""
          IFS= read -rsn1 -t 0.05 seq2 || true
          case "$seq2" in
            A)
              idx=$(( (idx - 1 + count) % count ))
              ;;
            B)
              idx=$(( (idx + 1) % count ))
              ;;
          esac
        fi
      else
        _tui_show_cursor
        return 1
      fi
    elif [[ "$key" == "k" || "$key" == "K" ]]; then
      idx=$(( (idx - 1 + count) % count ))
    elif [[ "$key" == "j" || "$key" == "J" ]]; then
      idx=$(( (idx + 1) % count ))
    elif [[ "$key" == "q" || "$key" == "Q" ]]; then
      _tui_show_cursor
      return 1
    elif [[ -z "$key" ]]; then
      _tui_show_cursor
      _TUI_SELECTED_INDEX="$idx"
      return 0
    elif [[ "$key" =~ ^[1-9]$ ]] && (( key >= 1 && key <= count )); then
      _tui_show_cursor
      _TUI_SELECTED_INDEX=$((key - 1))
      return 0
    fi
  done
}

_tui_pause() {
  local msg="${1:-Press Enter to return to menu...}"
  printf '\n%s%s%s' "${_C_DIM:-}" "$msg" "${_C_RESET:-}"
  IFS= read -r _ || true
}

_tui_run_phase_menu() {
  local phase_items=(
    "Phase 1 — Base VPS Setup & Host Hardening|APT upgrade, hostname, timezone, swap, disk, SSH/sudo, Tailscale, UFW, Fail2ban"
    "Phase 2 — Docker & Traefik Edge Ingress|Docker CE, daemon.json, networks, Traefik v3, hardening, DNS records"
    "Phase 3 — Core Data, DNS & Observability|PostgreSQL + pgvector, Redis, Pi-hole DNS, Prometheus + exporters"
    "Phase 4 — Application & AI Stack|Windmill (server + 2 workers), OpenBot (+ optional DinD)"
    "Phase 5 — Automated R2 Backups|Restic setup, existing R2 cleanup, systemd GFS timers"
    "Phase 6 — Agents CLI & Google Drive Mount|Optional AI CLI tools (Agy, Codex, Claude, herdr, tokless) & rclone mount"
    "Back|Return to main menu"
  )
  while true; do
    if ! tui_select_menu "Run by Phase" "Choose a phase to execute or inspect." 0 "${phase_items[@]}"; then
      return 0
    fi
    if [[ "$_TUI_SELECTED_INDEX" -eq 6 ]]; then
      return 0
    fi
    local phase_num="$((_TUI_SELECTED_INDEX + 1))"
    tui_is_supported && printf '\033[2J\033[H'
    reset_run_counters
    run_selected_phases "$phase_num" ""
    print_run_summary
    _tui_pause
  done
}

_tui_run_block_menu() {
  local phase_items=(
    "Phase 1 — Host Hardening|10 selectable blocks"
    "Phase 2 — Docker & Traefik|7 selectable blocks"
    "Phase 3 — Core Data & Metrics|4 selectable blocks"
    "Phase 4 — Apps & AI|2 selectable blocks"
    "Phase 5 — R2 Backups|2 selectable blocks"
    "Phase 6 — Agents CLI & Drive|2 selectable blocks"
    "Back|Return to main menu"
  )
  while true; do
    if ! tui_select_menu "Run Individual Block — Choose Phase" "Select a phase to browse its individual modules." 0 "${phase_items[@]}"; then
      return 0
    fi
    if [[ "$_TUI_SELECTED_INDEX" -eq 6 ]]; then
      return 0
    fi
    local phase_num="$((_TUI_SELECTED_INDEX + 1))"
    local blocks=() aliases=()
    case "$phase_num" in
      1)
        blocks=(
          "apt-upgrade|System apt-get update && apt-get upgrade"
          "unattended-upgrades|Debian 13 security unattended-upgrades"
          "hostname|RFC 1123 hostname + /etc/hosts 127.0.1.1 sync"
          "timezone|VPS_TIMEZONE + systemd-timesyncd"
          "swap|Dynamic RAM-based swap & vm.swappiness"
          "disk|OpenBot loop-image disk layout & /srv tree"
          "ssh|Admin user (sudo) -> SSH keys -> hardening -> root lock"
          "admin-user|Admin user & guarded root SSH lock only"
          "network|Tailscale install/connect, MagicDNS & UFW"
          "fail2ban|systemd-backend sshd jail"
          "Back|Choose another phase"
        )
        aliases=(apt-upgrade unattended-upgrades hostname timezone swap disk ssh admin-user network fail2ban)
        ;;
      2)
        blocks=(
          "docker|All Docker blocks (engine, log-driver, networks)"
          "docker-engine|Docker Engine & Compose plugin only"
          "log-driver|Docker daemon.json local log driver only"
          "networks|Shared external networks (traefik-net, internal-net)"
          "traefik|Traefik v3 scaffold / detection"
          "traefik-hardening|Middlewares (tailscale-only/sec-headers), TLS & socket proxy"
          "dns-records|Automatic Tailscale DNS A records (Hostinger/Cloudflare)"
          "Back|Choose another phase"
        )
        aliases=(docker docker-engine log-driver networks traefik traefik-hardening dns-records)
        ;;
      3)
        blocks=(
          "postgres|PostgreSQL 16 + pgvector on internal-net"
          "redis|Redis 7 with auth & maxmemory guard"
          "pihole|Pi-hole DNS bound strictly to Tailscale IP"
          "prometheus|Prometheus + exporters + Tailscale remote_write"
          "Back|Choose another phase"
        )
        aliases=(postgres redis pihole prometheus)
        ;;
      4)
        blocks=(
          "windmill|Windmill server + 2 workers (optional LSP)"
          "openbot|OpenBot container (+ optional DinD sidecar)"
          "Back|Choose another phase"
        )
        aliases=(windmill openbot)
        ;;
      5)
        blocks=(
          "restic|Restic install, R2 credentials/cleanup & backup scripts"
          "backup-timer|systemd daily/weekly/monthly GFS backup timers"
          "Back|Choose another phase"
        )
        aliases=(restic backup-timer)
        ;;
      6)
        blocks=(
          "agents-cli|Per-tool Agents CLI installer (Agy, Codex, Claude, herdr, tokless)"
          "gdrive|rclone Google Drive FUSE3 mount & OpenBot bind"
          "Back|Choose another phase"
        )
        aliases=(agents-cli gdrive)
        ;;
    esac

    while true; do
      if ! tui_select_menu "Phase ${phase_num} — Choose Block" "Select an individual module to run." 0 "${blocks[@]}"; then
        break
      fi
      local back_idx="${#aliases[@]}"
      if [[ "$_TUI_SELECTED_INDEX" -eq "$back_idx" ]]; then
        break
      fi
      local mod_alias="${aliases[$_TUI_SELECTED_INDEX]}"
      tui_is_supported && printf '\033[2J\033[H'
      reset_run_counters
      run_selected_phases "$phase_num" "$mod_alias"
      print_run_summary
      _tui_pause
    done
  done
}

tui_run_main_menu() {
  local default_idx=0
  while true; do
    local dry_badge="OFF"
    if [[ "${DRY_RUN:-0}" == "1" ]]; then
      dry_badge="ON"
    fi
    local menu_items=(
      "Run Full Installation|Execute all phases (1–6) in recommended order"
      "Run by Phase|Select a single phase (Phases 1–6)"
      "Run Individual Block|Pick a specific module inside any phase"
      "Dry-Run / Inspect Mode: [${dry_badge}]|Toggle read-only preview mode (no host changes)"
      "Update config CLI|Download latest VPS-Onboard from GitHub and reload"
      "Exit|Quit VPS-Onboard config"
    )

    if ! tui_select_menu "Main Menu" "Select an action below (Full Installation is pre-selected)." "$default_idx" "${menu_items[@]}"; then
      printf '\n'
      return 0
    fi

    default_idx="$_TUI_SELECTED_INDEX"
    case "$_TUI_SELECTED_INDEX" in
      0)
        tui_is_supported && printf '\033[2J\033[H'
        reset_run_counters
        run_selected_phases "" ""
        print_run_summary
        if [[ "${COUNT_ERR:-0}" -gt 0 ]]; then
          return 1
        fi
        return 0
        ;;
      1)
        _tui_run_phase_menu
        ;;
      2)
        _tui_run_block_menu
        ;;
      3)
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
          if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
            log_warn "Cannot disable Dry-Run without root privileges. Re-run with: sudo config"
            _tui_pause "Press Enter to return to menu..."
            continue
          fi
          DRY_RUN=0
          export DRY_RUN
          if [[ ! -f "${ENV_FILE:-/srv/infra/.env}" || "${_VPS_LOADED_EXAMPLE_ENV:-0}" == "1" ]]; then
            local _k=""
            for _k in "${_VPS_EXAMPLE_LOADED_KEYS[@]:-}"; do
              [[ -n "$_k" ]] && unset "$_k"
            done
            ensure_env_file "${ENV_FILE:-/srv/infra/.env}"
            exec "${SCRIPT_DIR}/install.sh" --menu --env-file "${ENV_FILE:-/srv/infra/.env}"
          fi
        else
          DRY_RUN=1
          export DRY_RUN
        fi
        ;;
      4)
        tui_is_supported && printf '\033[2J\033[H'
        tui_render_header
        printf '\n'
        if [[ "${DRY_RUN:-0}" == "1" ]]; then
          self_update_cli || true
          _tui_pause "Press Enter to return to menu..."
        elif [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
          log_err "Updating config CLI requires root privileges. Run: sudo config --update"
          _tui_pause "Press Enter to return to menu..."
        elif self_update_cli; then
          _tui_pause "Updated! Press Enter to reload config menu..."
          local reload_args=(--menu --env-file "${ENV_FILE:-/srv/infra/.env}")
          exec "${VPS_ONBOARD_BIN_DIR}/config" "${reload_args[@]}"
        else
          _tui_pause "Update failed. Press Enter to return to menu..."
        fi
        ;;
      5)
        tui_is_supported && printf '\n'
        return 0
        ;;
    esac
  done
}
