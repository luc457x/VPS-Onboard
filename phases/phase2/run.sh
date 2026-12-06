#!/usr/bin/env bash
# Phase 2 Runner: Docker Engine, Local Log Driver, Shared Networks & Traefik

PHASE2_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=01_docker.sh
source "${PHASE2_DIR}/01_docker.sh"
# shellcheck source=04_dns_records.sh
source "${PHASE2_DIR}/04_dns_records.sh"
# shellcheck source=02_traefik.sh
source "${PHASE2_DIR}/02_traefik.sh"
# shellcheck source=03_traefik_hardening.sh
source "${PHASE2_DIR}/03_traefik_hardening.sh"

phase2_has_selected_modules() {
  should_run_module "5" "docker" "docker-engine" "log-driver" "networks" \
    || should_run_module "6" "traefik" \
    || should_run_module "traefik-hardening" \
    || should_run_module "dns-records" "dns-sync"
}

run_phase2() {
  phase2_has_selected_modules || return 0

  log_section "PHASE 2: Docker & Traefik"

  if should_run_module "5" "docker"; then
    run_block_docker
  else
    if should_run_module "docker-engine"; then
      log_section "Docker Engine & Compose Plugin"
      run_phase2_docker_engine
    fi
    if should_run_module "log-driver"; then
      log_section "Docker Local Log Driver"
      run_phase2_docker_log_driver
    fi
    if should_run_module "networks"; then
      log_section "Shared External Docker Networks"
      run_phase2_docker_networks
    fi
  fi

  if should_run_module "6" "traefik"; then
    run_block_traefik
  fi

  if [[ -z "${ONLY_MODULES:-}" ]] || should_run_module "traefik-hardening"; then
    run_block_traefik_hardening
  fi

  if [[ -z "${ONLY_MODULES:-}" ]] || should_run_module "dns-records" "dns-sync"; then
    run_block_dns_records
  fi
}
