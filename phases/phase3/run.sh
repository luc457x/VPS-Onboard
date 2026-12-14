#!/usr/bin/env bash
# Phase 3 Runner: Core Data, DNS & Observability (PostgreSQL/pgvector, Redis, Pi-hole, Prometheus)

PHASE3_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_postgres_pgvector.sh
source "${PHASE3_DIR}/01_postgres_pgvector.sh"
# shellcheck source=02_redis.sh
source "${PHASE3_DIR}/02_redis.sh"
# shellcheck source=03_pihole.sh
source "${PHASE3_DIR}/03_pihole.sh"
# shellcheck source=04_prometheus_observability.sh
source "${PHASE3_DIR}/04_prometheus_observability.sh"

phase3_has_selected_modules() {
  should_run_module "postgres" "pgvector" "pg" \
    || should_run_module "redis" \
    || should_run_module "pihole" "dns" \
    || should_run_module "prometheus" "observability" "metrics"
}

run_phase3() {
  phase3_has_selected_modules || return 0

  log_section "PHASE 3: Core Data, DNS & Observability"

  if should_run_module "postgres" "pgvector" "pg"; then
    run_block_postgres_pgvector
  fi
  if should_run_module "redis"; then
    run_block_redis
  fi
  if should_run_module "pihole" "dns"; then
    run_block_pihole
  fi
  if should_run_module "prometheus" "observability" "metrics"; then
    run_block_prometheus_observability
  fi
}
