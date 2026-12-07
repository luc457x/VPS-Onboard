# Backlog

## Automated / Non-Interactive Execution (`--non-interactive`)

- [ ] **Prevent `/dev/tty` hangs in Phase 6 CLI installers under `--non-interactive`** (`phases/phase6/01_agents_cli.sh`)
  - `_agents_cli_exec_cmd` currently checks `[[ -t 0 && -r /dev/tty && "${FORCE_INTERACTIVE:-0}" != "1" ]]` without checking `is_interactive` / `NON_INTERACTIVE != 1`, so running `--non-interactive` from a TTY with `ENABLE_AGENTS_CLI=yes` can still attach `</dev/tty` and block waiting for human input.
- [ ] **Guard `tailscale up` when `TAILSCALE_AUTHKEY` is empty in `--non-interactive` mode** (`phases/phase1/08_network_firewall.sh`)
  - Bare `tailscale up` blocks indefinitely waiting for browser authentication; skip cleanly with a warning when `! is_interactive` and `TAILSCALE_AUTHKEY` is unset.
- [ ] **Add missing `.env` toggles so core Phase 1 & Phase 2 steps can run unattended in `--non-interactive`** (`phases/phase1/08_network_firewall.sh`, `phases/phase1/06_disk_layout.sh`, `phases/phase2/01_docker.sh`, `phases/phase2/02_traefik.sh`, `.env.example`)
  - Convert raw `run_check_or_prompt` / `prompt_yes_no` gates to `run_check_or_prompt_env` / `prompt_yn_or_env` for:
    - Tailscale install & connect (`ENABLE_TAILSCALE`)
    - OpenBot isolated loop disk (`ENABLE_OPENBOT_DISK`)
    - Docker Engine, `daemon.json` log-driver, daemon start/restart, and `traefik-net`/`internal-net` (`ENABLE_DOCKER`, `ENABLE_DOCKER_LOG_DRIVER`, `ENABLE_DOCKER_NETWORKS`)
    - Traefik scaffold and initial `docker compose up -d` (`ENABLE_TRAEFIK`)
- [ ] **Polish non-interactive edge cases for human-only / missing-env steps** (`phases/phase1/03_hostname.sh`, `phases/phase4/03_openbot.sh`, `tests/test_in_docker.sh`)
  - Log a clean `[SKIP]` (instead of `[ERR]` + `[WARN]`) when `ENABLE_HOSTNAME=yes` and `VPS_HOSTNAME` is empty in `--non-interactive`.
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
