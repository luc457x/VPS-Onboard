# Backlog

## Phase 4: Application & AI Stack

- [x] **[URGENT]** Fix JEV Embeddings (`jev_embeddings`) restart loop (`Restarting (1)`) (`phases/phase4/02_jev_embeddings.sh`, `.env.example`)
  - Root cause: `text-embeddings-inference:cpu-1.5` bundled `hf-hub 0.3.2`, which crashed on Hugging Face Hub relative `Location:` redirects (`relative URL without a base`).
  - Upgraded default `JEV_IMAGE` to `ghcr.io/huggingface/text-embeddings-inference:cpu-1.9` with automatic migration from legacy `:cpu-1.5`/`:cpu-1.6` in existing `.env` files, added `HOSTNAME: 0.0.0.0`, `/health` healthcheck, and crash-loop detection in `jev_check()`.
- [x] **[URGENT]** Fix Windmill (`windmill_server` & `windmill_worker`) restart loop (`Restarting (1)`) (`phases/phase4/01_windmill.sh`, `phases/phase3/01_postgres_pgvector.sh`)
  - Fixed missing `windmill_user` and `windmill_admin WITH BYPASSRLS` PostgreSQL roles, schema ownership/grants, `ALTER DEFAULT PRIVILEGES`, and extensions (`pgcrypto`, `uuid-ossp`, `pg_trgm`), with live reconciliation on already-running Postgres containers.
  - Added `BASE_URL`, `/api/version` healthcheck on `windmill_server`, `depends_on: condition: service_healthy` on `windmill_worker`, and crash-loop status detection in `windmill_check()`.

## Phase 5: Backups (Cloudflare R2 / Restic)

- [ ] **Interactive R2 credentials check & `.env` population** (`phases/phase5/01_restic_setup.sh`)
  - Check whether `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` are populated in `/srv/infra/.env`.
  - If any are missing in interactive mode, prompt the user for the missing values (masking secrets via `prompt_secret_or_env`), persist them to `/srv/infra/.env` (`chmod 600`), and proceed directly with `restic init` instead of skipping.
  - Keep `--non-interactive` behavior safe (warn and skip `restic init` when credentials are absent).
