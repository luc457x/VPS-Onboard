# Backlog

## Automated / Non-Interactive Execution (`--non-interactive`)

- [x] **Prevent `/dev/tty` hangs in Phase 6 CLI installers under `--non-interactive`** (`phases/phase6/01_agents_cli.sh`)
  - `_agents_cli_exec_cmd` now guards `</dev/tty` attachment with `is_interactive`.
- [x] **Guard `tailscale up` when `TAILSCALE_AUTHKEY` is empty in `--non-interactive` mode** (`phases/phase1/08_network_firewall.sh`)
  - `tailscale_connected_apply` now skips cleanly with a warning instead of blocking indefinitely when `! is_interactive` and `TAILSCALE_AUTHKEY` is unset.
- [ ] **Add missing `.env` toggles so core Phase 1 & Phase 2 steps can run unattended in `--non-interactive`** (`phases/phase1/08_network_firewall.sh`, `phases/phase1/06_disk_layout.sh`, `phases/phase2/01_docker.sh`, `phases/phase2/02_traefik.sh`, `.env.example`)
  - Convert raw `run_check_or_prompt` / `prompt_yes_no` gates to `run_check_or_prompt_env` / `prompt_yn_or_env` for:
    - Tailscale install & connect (`ENABLE_TAILSCALE`)
    - OpenBot isolated loop disk (`ENABLE_OPENBOT_DISK`)
    - Docker Engine, `daemon.json` log-driver, daemon start/restart, and `traefik-net`/`internal-net` (`ENABLE_DOCKER`, `ENABLE_DOCKER_LOG_DRIVER`, `ENABLE_DOCKER_NETWORKS`)
    - Traefik scaffold and initial `docker compose up -d` (`ENABLE_TRAEFIK`)
- [ ] **Polish non-interactive edge cases for human-only / missing-env steps** (`phases/phase1/03_hostname.sh`, `phases/phase4/02_openbot.sh`, `tests/test_in_docker.sh`)
  - Fix Bash `||`/`&&` precedence bug at `03_hostname.sh:96` (lines 97–100 are currently unreachable in `--non-interactive`), log a clean `[SKIP]` when `ENABLE_HOSTNAME=yes` and `VPS_HOSTNAME` is empty in `--non-interactive`, and fix loose unescaped `\b${target}\b` `/etc/hosts` matching at `03_hostname.sh:33` (so `vps` does not false-match `vps-prod`).
  - Optionally support `OPENBOT_CLAIM` env var for unattended `openbot login --claim` (continuing to skip cleanly when unset).
  - Add an end-to-end automated `--non-interactive` test case in `tests/test_in_docker.sh` verifying zero hangs across all phases.

## Interactive Terminal UI & Host CLI (`raspi-config`-style)

- [ ] **Install `vps-onboard` as a persistent host command with a modern terminal menu** (`install.sh`, `lib/`, `phases/`)
  - **Self-install to host (~500 KB runtime footprint):** Copy only the required runtime files (`install.sh`, `.env.example`, `lib/`, `phases/`) into a system directory (e.g., `/usr/local/lib/vps-onboard/`) and expose a global command (e.g., `/usr/local/sbin/vps-onboard`), so the user can re-open the tool anytime like `raspi-config`.
  - **Modern, clean terminal UI:** Replace raw linear log output with a clean interactive TUI menu (e.g., `whiptail`/`dialog` or `gum`, with graceful plain-TTY fallback) while keeping `--non-interactive` and CLI flags (`--phase`, `--only`, `--dry-run`) working for automation.
  - **Menu navigation:**
    - Default top option: **Run Full Installation** (all phases in order).
    - **Run by Phase** (Phases 1–6) and **Run Individual Block** (granular drill-down into each phase's blocks).
    - **Dry-Run / Inspect Mode** toggle or menu option to preview changes safely without modifying the host.

## High-Priority Bug Fixes (Phases 1–5)

- [ ] **Fix `.env` load ordering vs top-level module defaults** (`install.sh`, `lib/cleanup.sh`, `phases/phase2/02_traefik.sh`)
  - `install.sh` currently sources `lib/cleanup.sh` and `phases/phase*/run.sh` before calling `load_env_file "$ENV_FILE"`, causing top-level `${VAR:-default}` assignments (`TRAEFIK_DIR`, `TRAEFIK_ENV_FILE`, `VPS_RECONFIG_KEEP_ARCHIVES`, `VPS_KEEP_INLINE_BACKUPS`) to permanently shadow `/srv/infra/.env`.
  - Load `/srv/infra/.env` immediately after `lib/common.sh` (or resolve defaults dynamically inside functions) and add regression tests in `tests/test_in_docker.sh`.
- [ ] **Fix timezone subshell export & symlink alias idempotency** (`phases/phase1/04_timezone_ntp.sh`)
  - `resolved_tz="$(resolve_vps_timezone "$ENV_FILE")"` runs in a subshell, dropping `export VPS_TIMEZONE="$tz"` so empty `VPS_TIMEZONE` falls back to `UTC` in `timezone_ntp_check` / `timezone_ntp_apply`.
  - Fix `readlink -f /etc/localtime` check so timezone symlink aliases (e.g., `UTC` -> `Etc/UTC`) pass idempotency cleanly.
- [ ] **Fix OpenSSH drop-in precedence, rollback, and sudo-group guard** (`phases/phase1/07_ssh.sh`)
  - Rename `99-vps-onboard-root.conf` to sort before provider drop-ins such as `50-cloud-init.conf` (e.g., `01-vps-onboard-root.conf`, since OpenSSH is first-match-wins), with migration cleanup of any existing `99-vps-onboard-root.conf` and rollback if post-reload `sshd -T` fails.
  - Ensure `_admin_user_can_sudo` verifies `sudo` group or sudoers rule membership in addition to password presence.
- [ ] **Sync `SSH_PORT` changes across UFW & Fail2ban and fix Fail2ban reload** (`phases/phase1/07_ssh.sh`, `phases/phase1/08_network_firewall.sh`, `phases/phase1/09_fail2ban.sh`)
  - Have `ufw_check` verify the configured `SSH_PORT` is allowed and `fail2ban_check` verify `port = ${SSH_PORT}` to prevent lockout when reconfiguring `SSH_PORT`.
  - Replace `systemctl enable --now fail2ban || systemctl restart fail2ban` at `09_fail2ban.sh:90` with `service_reload_or_restart fail2ban` so reconfigured jail limits actually reload.
- [ ] **Fix `.env` quote-escaping and Docker Compose `$` interpolation** (`lib/common.sh`, `lib/compose.sh`)
  - Properly escape/unescape quotes in `set_env_var` and `_parse_env_value` so JSON values with spaces (e.g., `GDRIVE_RCLONE_TOKEN`) round-trip without truncation.
  - Escape literal `$` -> `$$` (or single-quote values) in `render_env_file` so passwords containing `$` are not mangled by Docker Compose interpolation.

## Security & Backup Hardening (Follow-Up)

- [ ] **Harden `run-backup.sh` `/tmp` paths and align `restore-runbook.sh`** (`phases/phase5/01_restic_setup.sh`, `SECURITY_REPORT.md` #19)
  - Move `BACKUP_LOCK_FILE` from `/tmp/vps-backup.lock` to `/run/vps-backup.lock` (avoids Debian 13 `fs.protected_regular=2` silent lock bypass) and replace fixed `/tmp/vps-backup-staging` with `mktemp -d` under `/run/` or `/srv/infra/backup/` (`umask 077`).
  - Fix `restore-runbook.sh`: restore `etc-pihole` (not only `etc-dnsmasq.d`), `mkdir -p` destination dirs before `install`/`cp`, `chown 65534:65534 /srv/infra/prometheus/data`, honor custom `POSTGRES_SUPERUSER`, and either include service `docker-compose.yml`/`.env` files in `run-backup.sh` or document running `install.sh` prior to restore.
- [ ] **Restrict Traefik `tailscaled.sock` access via non-root UID + `TS_PERMIT_CERT_UID`** (`phases/phase2/02_traefik.sh`, `SECURITY_REPORT.md` #18)
  - Avoid running internet-facing Traefik as UID 0 against host `tailscaled.sock` (`SO_PEERCRED` root LocalAPI trust); run as a dedicated non-root UID with `TS_PERMIT_CERT_UID` (and `CAP_NET_BIND_SERVICE` / unprivileged entrypoints).
- [ ] **Long-term OpenBot DinD security boundary hardening** (`phases/phase4/02_openbot.sh`, `SECURITY_REPORT.md` #16)
  - Evaluate migrating `openbot_dind` to rootless DinD (`docker:29.10.2-dind-rootless`) or fronting DinD with a filtering API proxy that blocks `--privileged`, `--pid=host`, `--net=host`, and host `--device` mounts.
- [ ] **Eliminate secret-file creation TOCTOU windows & harden `install-keys.sh`** (`phases/phase2/02_traefik.sh`, `phases/phase3/04_prometheus_observability.sh`, `phases/phase6/02_gdrive_mount.sh`, `install-keys.sh`, `SECURITY_REPORT.md` #20)
  - Write `traefik/.env` (`ensure_traefik_env_file`), `prometheus/remote_write_password`, and `rclone.conf.tmp` atomically with mode `0600` before populating secrets.
  - Add GitHub username regex validation, SSH public-key validation, and mode-preserving (`0600`) backups to standalone `install-keys.sh`.

## Operational Polish & Documentation Drift

- [ ] **Add Tailscale IPv6 CIDR (`fd7a:115c:a1e0::/48`, `::1/128`) to Traefik allowlists** (`phases/phase2/03_traefik_hardening.sh`)
  - Include IPv6 Tailscale ULA & loopback in `tailscale-only`, `tailscale-only-tcp`, and `apex-vpn` so MagicDNS AAAA / Happy-Eyeballs clients hitting `:443` do not receive `403 Forbidden`.
- [ ] **Wire Traefik `/ws/` route for optional `windmill_lsp`** (`phases/phase4/01_windmill.sh`)
  - Add Traefik labels forwarding `/ws/` to `windmill_lsp:3001` behind `tailscale-only@file` when `WINDMILL_ENABLE_LSP=true`.
- [ ] **Scope Google Drive OpenBot restart to the `openbot` service** (`phases/phase6/02_gdrive_mount.sh`)
  - Change `docker compose ... up -d --force-recreate` to target `openbot` only (`up -d --force-recreate openbot`) so `openbot_dind` and its child containers are not disrupted.
- [ ] **Clean up minor check/counter/backup hygiene issues** (`phases/phase3/01_postgres_pgvector.sh`, `phases/phase3/03_pihole.sh`, `phases/phase3/04_prometheus_observability.sh`, `phases/phase2/03_traefik_hardening.sh`, `phases/phase1/09_fail2ban.sh`)
  - Remove archive/cleanup side effects from read-only `postgres_check()` (`01_postgres_pgvector.sh:22-25`).
  - Stop incrementing `COUNT_ERR` inside `pihole_apply` / `prometheus_apply` so successful interactive retries do not cause `install.sh` to exit `1`.
  - Replace plain `.bak` copies in `03_traefik_hardening.sh:291,328` and inline drop-in backups in `09_fail2ban.sh:35` with managed `archive_config_file` under `/srv/infra/.reconfig-archives/`.
- [ ] **Review 8 GB RAM budget caps & fix documentation drift** (`.env.example`, `install.sh`, `README.md`, `lib/common.sh`)
  - Re-verify aggregate container `mem_limit` ceilings (~11.1 GB sum with DinD + 2 Windmill workers on an 8 GB RAM target) and document expected swap headroom clearly.
  - Update `install.sh --list` Windmill description (`2 workers, optional LSP`), sync `README.md` file tree (`lib/cleanup.sh`, `04_dns_records.sh`, `install-keys.sh`), and update `lib/common.sh:479-494` fallback `.env` template keys.

## Code Quality / Static Analysis

- [ ] **Clean up ShellCheck warnings and add CI workflow** (`.github/workflows/`, `lib/common.sh`, `phases/phase2/01_docker.sh`, `phases/phase2/02_traefik.sh`, `phases/phase4/02_openbot.sh`)
  - Fix SC2155 (`02_traefik.sh:353`, `02_openbot.sh:511`) by declaring and assigning separately.
  - Review SC2163 (`common.sh:388,560,673`; `02_traefik.sh:29`): `export "$var"` should be `export "${var?}"` or use `declare -gx`.
  - Remove or export unused `DOCKER_SHARED_NETWORKS` (SC2034, `01_docker.sh:8`).
  - Annotate the intentional SC2088 at `02_openbot.sh:220` with `# shellcheck disable=SC2088`.
  - Add `.shellcheckrc` (`external-sources=true`) to silence the 29 SC1091 notices, and add a GitHub Actions workflow running `shellcheck -S warning` + `./tests/test_in_docker.sh`.
- [ ] **Modularize oversized scripts & document strict-mode policy** (`install.sh`, `lib/common.sh`, `phases/phase1/07_ssh.sh`, `phases/phase2/02_traefik.sh`, `phases/phase4/02_openbot.sh`)
  - Document why `install.sh` uses `set -uo pipefail` without `-e` and audit critical commands for explicit error handling.
  - Consider splitting `lib/common.sh` (~1,052 LOC) into focused libraries (`log.sh`, `prompt.sh`, `env.sh`, `net.sh`) and extracting OpenBot import helpers from `02_openbot.sh` (~1,048 LOC).
