#!/usr/bin/env bash
# Phase 4 Runner: Application & AI Stack (Windmill, JEV Embeddings, OpenBot)

PHASE4_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_windmill.sh
source "${PHASE4_DIR}/01_windmill.sh"
# shellcheck source=02_jev_embeddings.sh
source "${PHASE4_DIR}/02_jev_embeddings.sh"
# shellcheck source=03_openbot.sh
source "${PHASE4_DIR}/03_openbot.sh"

phase4_has_selected_modules() {
  should_run_module "windmill" \
    || should_run_module "jev" "embeddings" \
    || should_run_module "openbot" "bot"
}

run_phase4() {
  phase4_has_selected_modules || return 0

  log_section "PHASE 4: Application & AI Stack"

  if should_run_module "windmill"; then
    run_block_windmill
  fi
  if should_run_module "jev" "embeddings"; then
    run_block_jev_embeddings
  fi
  if should_run_module "openbot" "bot"; then
    run_block_openbot
  fi
}
