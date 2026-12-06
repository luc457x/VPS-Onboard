# Backlog

## Phase 4: Application & AI Stack

- [x] **[URGENT]** Fix JEV Embeddings (`jev_embeddings`) restart loop (`Restarting (1)`) (`phases/phase4/02_jev_embeddings.sh`, `.env.example`)
  - Root cause: `text-embeddings-inference:cpu-1.5` bundled `hf-hub 0.3.2`, which crashed on Hugging Face Hub relative `Location:` redirects (`relative URL without a base`).
  - Upgraded default `JEV_IMAGE` to `ghcr.io/huggingface/text-embeddings-inference:cpu-1.9` with automatic migration from legacy `:cpu-1.5`/`:cpu-1.6` in existing `.env` files, added `HOSTNAME: 0.0.0.0`, `/health` healthcheck, and crash-loop detection in `jev_check()`.
- [x] **[URGENT]** Fix Windmill (`windmill_server` & `windmill_worker`) restart loop (`Restarting (1)`) (`phases/phase4/01_windmill.sh`, `phases/phase3/01_postgres_pgvector.sh`)
  - Fixed missing `windmill_user` and `windmill_admin WITH BYPASSRLS` PostgreSQL roles, schema ownership/grants, `ALTER DEFAULT PRIVILEGES`, and extensions (`pgcrypto`, `uuid-ossp`, `pg_trgm`), with live reconciliation on already-running Postgres containers.
  - Added `BASE_URL`, `/api/version` healthcheck on `windmill_server`, `depends_on: condition: service_healthy` on `windmill_worker`, and crash-loop status detection in `windmill_check()`.

## Phase 5: Backups (Cloudflare R2 / Restic)

- [x] **Interactive R2 credentials check & `.env` population** (`phases/phase5/01_restic_setup.sh`)
  - Check whether `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` are populated in `/srv/infra/.env`.
  - If any are missing in interactive mode, prompt the user for the missing values (masking secrets via `prompt_secret_or_env`), persist them to `/srv/infra/.env` (`chmod 600`), and proceed directly with `restic init` instead of skipping.
  - Keep `--non-interactive` behavior safe (warn and skip `restic init` when credentials are absent).

## Automated / Non-Interactive Execution (`--non-interactive`)

- [ ] **Prevent `/dev/tty` hangs in Phase 6 CLI installers under `--non-interactive`** (`phases/phase6/01_agents_cli.sh`)
  - `_agents_cli_exec_cmd` currently checks `[[ -t 0 && -r /dev/tty && "${FORCE_INTERACTIVE:-0}" != "1" ]]` without checking `is_interactive` / `NON_INTERACTIVE != 1`, so running `--non-interactive` from a TTY with `ENABLE_AGENTS_CLI=yes` can still attach `</dev/tty` and block waiting for human input.
- [ ] **Guard `tailscale up` when `TAILSCALE_AUTHKEY` is empty in `--non-interactive` mode** (`phases/phase1/02_network_firewall.sh`)
  - Bare `tailscale up` blocks indefinitely waiting for browser authentication; skip cleanly with a warning when `! is_interactive` and `TAILSCALE_AUTHKEY` is unset.
- [ ] **Add missing `.env` toggles so core Phase 1 & Phase 2 steps can run unattended in `--non-interactive`** (`phases/phase1/02_network_firewall.sh`, `phases/phase1/04_disk_layout.sh`, `phases/phase2/01_docker.sh`, `phases/phase2/02_traefik.sh`, `.env.example`)
  - Convert raw `run_check_or_prompt` / `prompt_yes_no` gates to `run_check_or_prompt_env` / `prompt_yn_or_env` for:
    - Tailscale install & connect (`ENABLE_TAILSCALE`)
    - OpenBot isolated loop disk (`ENABLE_OPENBOT_DISK`)
    - Docker Engine, `daemon.json` log-driver, daemon start/restart, and `traefik-net`/`internal-net` (`ENABLE_DOCKER`, `ENABLE_DOCKER_LOG_DRIVER`, `ENABLE_DOCKER_NETWORKS`)
    - Traefik scaffold and initial `docker compose up -d` (`ENABLE_TRAEFIK`)
- [ ] **Polish non-interactive edge cases for human-only / missing-env steps** (`phases/phase1_5/01_hostname.sh`, `phases/phase4/03_openbot.sh`, `tests/test_in_docker.sh`)
  - Log a clean `[SKIP]` (instead of `[ERR]` + `[WARN]`) when `ENABLE_HOSTNAME=yes` and `VPS_HOSTNAME` is empty in `--non-interactive`.
  - Optionally support `OPENBOT_CLAIM` env var for unattended `openbot login --claim` (continuing to skip cleanly when unset).
  - Add an end-to-end automated `--non-interactive` test case in `tests/test_in_docker.sh` verifying zero hangs across all phases.
