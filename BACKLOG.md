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
- [ ] **Polish non-interactive edge cases for human-only / missing-env steps** (`phases/phase4/02_openbot.sh`, `tests/test_in_docker.sh`)
  - *(Fixed)* `03_hostname.sh` `||`/`&&` precedence bug and exact whitespace-delimited `/etc/hosts` matching (`awk`) are now resolved.
  - Optionally support `OPENBOT_CLAIM` env var for unattended `openbot login --claim` (continuing to skip cleanly when unset).
  - Add an end-to-end automated `--non-interactive` test case in `tests/test_in_docker.sh` verifying zero hangs across all phases.

## Interactive Terminal UI & Host CLI (`config`)

- [x] **Install `config` (`vps-onboard`) as a persistent host command with a modern terminal menu** (`install.sh`, `bootstrap.sh`, `lib/self_install.sh`, `lib/tui.sh`)
  - Copies runtime files (`install.sh`, `.env.example`, `lib/`, `phases/`, `VERSION`) to `/usr/local/lib/vps-onboard/`, installs `/usr/local/bin/config` (+ `vps-onboard` symlink), adds `bootstrap.sh` for zero-residue `curl | sudo bash`, and provides `config --update` + menu **Update `config` CLI**.
  - Pure zero-dependency Bash ANSI TUI (`lib/tui.sh`) with arrow-key navigation, host status header, **Run Full Installation** (default), **Run by Phase**, **Run Individual Block**, **Dry-Run / Inspect Mode** toggle, **Update `config` CLI**, and **Exit**, plus plain-TTY fallback and full CLI flag parity.

## High-Priority Bug Fixes (Phases 1–5)

- [x] **Fix `.env` load ordering vs top-level module defaults** (`install.sh`, `lib/cleanup.sh`, `phases/phase2/02_traefik.sh`)
  - `install.sh` now loads `/srv/infra/.env` immediately after `lib/common.sh` (before `lib/cleanup.sh` and `phases/*`), and `lib/cleanup.sh` resolves archive retention defaults lazily inside functions so `.env` overrides take effect while caller env still wins.
- [x] **Fix timezone subshell export & symlink alias idempotency** (`phases/phase1/04_timezone_ntp.sh`)
  - `run_block_timezone_ntp` now exports `VPS_TIMEZONE="$resolved_tz"` in the parent shell, `timezone_ntp_check` compares canonical `readlink -f` zoneinfo targets (fixing `UTC` <-> `Etc/UTC` aliases), and `timezone_ntp_apply` rejects `..` path traversal.
- [x] **Fix OpenSSH drop-in precedence, rollback, and sudo-group guard** (`phases/phase1/07_ssh.sh`)
  - Renamed lock drop-in to `01-vps-onboard-root.conf` (with legacy `99-vps-onboard-root.conf` migration & rollback on `sshd -T` failure), `chmod 644` before `sshd_config` move, and updated `_admin_user_can_sudo` to require explicit `sudo` group / sudoers grant alongside password presence.
- [x] **Sync `SSH_PORT` changes across UFW & Fail2ban and fix Fail2ban reload** (`phases/phase1/07_ssh.sh`, `phases/phase1/08_network_firewall.sh`, `phases/phase1/09_fail2ban.sh`)
  - `ssh_apply` checks/allows the configured `SSH_PORT/tcp` in active UFW before reloading `sshd`, `ufw_check` verifies all `detect_ssh_ports` entries are allowed, `fail2ban_check` validates `port = ${SSH_PORT}`, and `fail2ban_apply` uses `service_reload_or_restart fail2ban`.
- [x] **Fix `.env` quote-escaping and Docker Compose `$` interpolation** (`lib/common.sh`, `lib/compose.sh`, `phases/phase5/01_restic_setup.sh`)
  - Escapes/unescapes `\\` and `\"` in `set_env_var` and `_parse_env_value` (including `run-backup.sh`'s embedded parser) so JSON values with spaces/quotes (e.g., `GDRIVE_RCLONE_TOKEN`) round-trip without truncation.
  - Uses literal single-quoting (or `"..."` with `$$` escaping when `'` is present) in `render_env_file` and `set_compose_env_var` so passwords containing `$` are not mangled by Docker Compose interpolation.

## Security & Backup Hardening (Follow-Up)

- [x] **Harden `run-backup.sh` `/tmp` paths and align `restore-runbook.sh`** (`phases/phase5/01_restic_setup.sh`, `SECURITY_REPORT.md` #19)
  - Moved `BACKUP_LOCK_FILE` to `/run/vps-backup.lock` (failing loudly on lock open failure) and staging to `umask 077` root-only `/srv/infra/backup/.staging` (`BACKUP_DIR` `chmod 700`).
  - Updated `restore-runbook.sh` with bare-VPS prerequisite notes, private `mktemp -d /srv/infra/backup/.restore.XXXXXX`, `mkdir -p` for destinations, `etc-pihole` + `/srv/traefik/.env` + Postgres `postgresql.conf`/`initdb` restore, `chown 65534:65534 /srv/infra/prometheus/data`, and custom `POSTGRES_SUPERUSER` support.
- [x] **Restrict Traefik `tailscaled.sock` access via non-root UID + `TS_PERMIT_CERT_UID`** (`phases/phase2/02_traefik.sh`, `phases/phase2/03_traefik_hardening.sh`, `.env.example`, `SECURITY_REPORT.md` #18)
  - Traefik now runs as `TRAEFIK_UID=65532` / `TRAEFIK_GID=65532` with `cap_drop: [ALL]` and `net.ipv4.ip_unprivileged_port_start=80`, owns `acme/` & `acme.json` (`0600`), and configures `tailscaled.service.d/10-vps-onboard-cert-uid.conf` (`TS_PERMIT_CERT_UID=65532`) in Tailscale mode.
- [ ] **Long-term OpenBot DinD security boundary hardening** (`phases/phase4/02_openbot.sh`, `SECURITY_REPORT.md` #16)
  - Evaluate migrating `openbot_dind` to rootless DinD (`docker:29.10.2-dind-rootless`) or fronting DinD with a filtering API proxy that blocks `--privileged`, `--pid=host`, `--net=host`, and host `--device` mounts.
- [x] **Eliminate secret-file creation TOCTOU windows & harden `install-keys.sh`** (`phases/phase2/02_traefik.sh`, `phases/phase3/04_prometheus_observability.sh`, `phases/phase6/02_gdrive_mount.sh`, `install-keys.sh`, `SECURITY_REPORT.md` #20)
  - `ensure_traefik_env_file`, `prometheus/remote_write_password`, `rclone.conf` (`tempfile.NamedTemporaryFile` `0o600`), fallback `ensure_env_file`, and `install-keys.sh` all create temp files with mode `0600` before populating secrets and swap atomically.
  - `install-keys.sh` validates GitHub usernames and SSH public keys before touching `authorized_keys` and writes `0600` backups.
- [x] **Add interactive cleanup option when existing R2 backups are detected** (`phases/phase5/01_restic_setup.sh`)
  - Displays snapshot count and latest timestamp and offers Keep (default), Forget & prune ALL snapshots (`restic forget --prune <ids...>`, keeping repo, guarded by typing `DELETE`), or Keep only latest snapshot & prune older ones (`restic forget --group-by '' --keep-last 1 --prune`, `[y/N]`).
- [ ] **Name Restic backups after the VPS hostname** (`phases/phase5/01_restic_setup.sh`, `.env.example`)
  - Default the Restic repository path/prefix (or bucket name) and snapshot host naming to the configured VPS hostname (`VPS_HOSTNAME` / `hostname -s`) instead of a generic name, so backups are clearly identified per host and multiple servers can share R2 cleanly without collisions.

## Operational Polish & Documentation Drift

- [x] **Add Tailscale IPv6 CIDR (`fd7a:115c:a1e0::/48`, `::1/128`) to Traefik allowlists** (`phases/phase2/03_traefik_hardening.sh`)
  - Included IPv6 Tailscale ULA & loopback in `tailscale-only`, `tailscale-only-tcp`, and `apex-vpn` (and checked in `traefik_hardening_check`).
- [ ] **Wire Traefik `/ws/` route for optional `windmill_lsp`** (`phases/phase4/01_windmill.sh`)
  - Add Traefik labels forwarding `/ws/` to `windmill_lsp:3001` behind `tailscale-only@file` when `WINDMILL_ENABLE_LSP=true`.
- [ ] **Scope Google Drive OpenBot restart to the `openbot` service** (`phases/phase6/02_gdrive_mount.sh`)
  - Change `docker compose ... up -d --force-recreate` to target `openbot` only (`up -d --force-recreate openbot`) so `openbot_dind` and its child containers are not disrupted.
- [x] **Clean up minor check/counter/backup hygiene issues** (`phases/phase3/01_postgres_pgvector.sh`, `phases/phase3/03_pihole.sh`, `phases/phase3/04_prometheus_observability.sh`, `phases/phase2/03_traefik_hardening.sh`, `phases/phase1/09_fail2ban.sh`)
  - Removed archive/cleanup side effects from read-only `postgres_check()`.
  - Stopped incrementing `COUNT_ERR` inside `pihole_apply` / `prometheus_apply` so successful interactive retries exit `0`.
  - Replaced plain `.bak` copies in `03_traefik_hardening.sh` and inline drop-in backups in `09_fail2ban.sh` with managed `archive_config_file` under `/srv/infra/.reconfig-archives/`.
- [ ] **Review default memory budget caps** (`.env.example`, `SPEC.md`)
  - *(Fixed)* `install.sh --list` Windmill description (`2 workers, optional LSP`) and `lib/common.sh` fallback `.env` template keys are now synced.
  - Default stack (`OPENBOT_ENABLE_DIND` = false / opt-in) fits within `16,384 MiB` total virtual memory (`14,398 MiB`; enabling optional DinD reaches `17,470 MiB`, see `SPEC.md` §2.1). Review `WINDMILL_WORKER_MEM_LIMIT` / `OPENBOT_DIND_MEM_LIMIT` if strict non-overcommit is desired even when DinD is enabled.

## Error Handling & User-Flow Resilience

- [ ] **Harden Restic + R2 setup error recovery & partial-config detection** (`phases/phase5/01_restic_setup.sh`)
  - *(Partially addressed)* Added pre-flight validation rejecting `cfat_*` API tokens and 32-char non-hex typos (`O` vs `0`), automatic R2 endpoint URL normalization, `timeout -s INT` probes, and fast-fail TLS/DNS/auth/bucket/password diagnostics.
  - Fix `restic_setup_check()` reporting `[OK] already configured` as soon as `/srv/infra/backup` scripts exist even when `restic init` previously failed or R2 credentials are incomplete/broken.
  - Improve reconfigure/retry UX so bad credentials can be cleanly replaced, cleared, or skipped without stalling.
- [ ] **Audit all phases & shared helpers for errors that can stall, trap, or break the user flow** (`lib/common.sh`, `lib/tui.sh`, `lib/self_install.sh`, `phases/phase1–phase6`)
  - **`SIGINT` (`Ctrl+C`) & `run_with_retry()` behavior (`lib/common.sh`, `lib/tui.sh`):** Distinguish user cancellation (`Ctrl+C` / exit 130) from command failure so interrupting a slow or failing command does not trap users in confusing retry prompts or abort without summary/cleanup.
  - **Duplicate `.env` keys silently shadowing edits (`lib/common.sh`):** `load_env_file()` currently keeps the *first* occurrence of a key inside `/srv/infra/.env` and `set_env_var()` only replaces the first match — if a user appends a corrected key at the bottom of `.env`, the stale earlier line silently wins. Switch intra-file parsing to last-wins (preserving caller-env precedence) and deduplicate/warn on duplicate keys in `set_env_var()`.
  - **Unbounded network calls & swallowed stderr:** Add `--connect-timeout`/`--max-time` and surface real curl/TLS/DNS errors instead of silent `2>/dev/null` / `000` fallbacks in `phases/phase2/04_dns_records.sh`, `phases/phase2/01_docker.sh`, and `lib/self_install.sh`; audit `tailscale up` (`phases/phase1/08_network_firewall.sh`) and `rclone` verification/mount calls (`phases/phase6/02_gdrive_mount.sh`) for hang/timeout handling.
  - **Partial-failure `[OK]` false positives & bad-secret persistence across all blocks:** Audit every `*_check` / `*_apply` pair (Traefik ACME/DNS tokens, Hostinger/Cloudflare DNS sync, Postgres/Redis/Pi-hole/Prometheus, Windmill/OpenBot, Google Drive rclone, Agents CLI) so partial failures never mark a block `[OK] already configured`, invalid credentials are validated before persisting to `.env`, and every failure exits cleanly into retry/skip without breaking downstream phases.
- [ ] **Make it easy to clear, redo, or undo wrong interactive input** (`lib/common.sh`, `phases/phase1–phase6`)
  - Support an explicit clear/reset sentinel (e.g., typing `-` or `clear`/`none`, documented in the prompt) in `prompt_value_or_env` / `prompt_secret_or_env` so users can unset or blank a previously entered value instead of pressing Enter always keeping the old default.
  - Add a confirm/edit/redo/cancel step after multi-field credential or config prompts (and a way to delete/remove mistaken entries from `/srv/infra/.env` or generated configs) so a typo doesn't get stuck across retries or require manual file editing.

## Code Quality / Static Analysis

- [x] **Clean up ShellCheck warnings and add CI workflow** (`.github/workflows/ci.yml`, `.shellcheckrc`, `lib/common.sh`, `phases/phase2/01_docker.sh`, `phases/phase2/02_traefik.sh`, `phases/phase4/02_openbot.sh`)
  - Fixed all 8 warnings (0 warnings at `shellcheck -S warning`), added `.shellcheckrc` (`external-sources=true`), and added `.github/workflows/ci.yml` running ShellCheck + `./tests/test_in_docker.sh`.
- [ ] **Modularize oversized scripts** (`lib/common.sh`, `phases/phase1/07_ssh.sh`, `phases/phase2/02_traefik.sh`, `phases/phase4/02_openbot.sh`)
  - *(Fixed)* `install.sh` and `SPEC.md` §3.0 now document the `set -uo pipefail` (no `-e`) strict-mode policy.
  - Consider splitting `lib/common.sh` (~1,200 LOC) into focused libraries (`log.sh`, `prompt.sh`, `env.sh`, `net.sh`) and splitting `07_ssh.sh`, `02_traefik.sh`, and `02_openbot.sh`.
