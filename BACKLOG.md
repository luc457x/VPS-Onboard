# Backlog

## Phase 5: Backups (Cloudflare R2 / Restic)

- [ ] **Interactive R2 credentials check & `.env` population** (`phases/phase5/01_restic_setup.sh`)
  - Check whether `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD` are populated in `/srv/infra/.env`.
  - If any are missing in interactive mode, prompt the user for the missing values (masking secrets via `prompt_secret_or_env`), persist them to `/srv/infra/.env` (`chmod 600`), and proceed directly with `restic init` instead of skipping.
  - Keep `--non-interactive` behavior safe (warn and skip `restic init` when credentials are absent).
