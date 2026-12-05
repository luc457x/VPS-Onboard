# Backlog

## Phase 4: Application & AI Stack

- [ ] **[URGENT]** Fix JEV Embeddings (`jev_embeddings`) restart loop (`Restarting (1)`) (`phases/phase4/02_jev_embeddings.sh`)
  - Observed `jev_embeddings` crashing with exit code 1 in a restart loop on the live VPS (`docker ps`).
  - Inspect `docker logs jev_embeddings --tail 100`, verify `ghcr.io/huggingface/text-embeddings-inference:cpu-1.5` CPU/AVX compatibility, environment variables (`MODEL_ID`, `PORT`, `EMBEDDING_DIM`), and memory/model-download behavior, then fix the Compose/module configuration.
- [ ] **[URGENT]** Fix Windmill (`windmill_server` & `windmill_worker`) restart loop (`Restarting (1)`) (`phases/phase4/01_windmill.sh`)
  - Observed both `windmill_server` and `windmill_worker` crashing with exit code 1 in a restart loop while `windmill_lsp` and `postgres` are Up/healthy.
  - Inspect `docker logs windmill_server --tail 100` and `docker logs windmill_worker --tail 100`, verify `DATABASE_URL` / PostgreSQL role and database initialization (`01-init-databases.sh`), and `WM_BASE_URL` domain configuration, then fix the module/init script.

## Phase 5: Backups (Cloudflare R2 / Restic)

- [ ] **Interactive R2 credentials check & `.env` population** (`phases/phase5/01_restic_setup.sh`)
  - Check whether `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` are populated in `/srv/infra/.env`.
  - If any are missing in interactive mode, prompt the user for the missing values (masking secrets via `prompt_secret_or_env`), persist them to `/srv/infra/.env` (`chmod 600`), and proceed directly with `restic init` instead of skipping.
  - Keep `--non-interactive` behavior safe (warn and skip `restic init` when credentials are absent).
