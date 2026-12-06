# Security Report — VPS-Onboard

**Date:** 2026-12-05 · **Scope:** `install.sh`, `lib/`, `phases/`, `examples/` (static review, nothing was run against a live host)

## Summary
The overall security posture is good. SSH is key-only and has a guard so you can't lock yourself out. UFW denies inbound traffic by default. Admin UIs only accept Tailscale addresses (`tailscale-only@file`), and Pi-hole and Prometheus refuse to bind to `0.0.0.0`. Secrets are generated with `openssl rand` and written to `chmod 600` env files, and `.gitignore` covers `.env` and `acme.json`. The remaining risks are mostly supply-chain trust and how much privilege is granted.

## Findings

| # | Severity | Finding | Location | Recommendation |
|---|----------|---------|----------|----------------|
| 1 | **High** | Passwordless sudo (`NOPASSWD:ALL`) for the admin user, who is also in the `docker` group (effectively root). A stolen SSH key means instant root. | `phases/phase1/01_ssh.sh:431` | Require a sudo password by default, or make NOPASSWD opt-in. Document that the `docker` group is equivalent to root. |
| 2 | **High** | `curl … \| sh` runs the Tailscale installer as root without checking its integrity. | `phases/phase1/02_network_firewall.sh:26` | Use Tailscale's signed apt repo (keyring + `signed-by`), the same way Docker is installed. |
| 3 | Medium | Phase 6 runs arbitrary install commands taken from env variables (`CLI_*_INSTALL_CMD`). Anyone who can write the `.env` file can run code. | `phases/phase6/01_agents_cli.sh:144-159` | Hard-code vetted commands or allow-list them. Make sure the `.env` file is owned by root with mode 600. |
| 4 | Medium | Unpinned `:latest` images (Pi-hole, Windmill LSP, OpenBot). | `phase3/03_pihole.sh:44`, `phase4/01_windmill.sh:129`, `phase4/03_openbot.sh:38` | Pin to versions or digests and update them on purpose. |
| 5 | Medium | Traefik mounts `docker.sock`. `:ro` does not limit the Docker API, so a compromised Traefik means host root. | `phases/phase2/02_traefik.sh:194` | Put a docker-socket-proxy in front of it (GET on containers/networks only). |
| 6 | Medium | The Windmill webhook route (`/api/w/*/jobs/run/`) is public, with no IP allow-list or rate limit. | `phases/phase4/01_windmill.sh:96-100` | Add a rate-limit middleware, require webhook tokens, and keep the route opt-in. |
| 7 | Low | The Redis password appears in process args and in the healthcheck (`--requirepass`, `redis-cli -a`), so it shows up in `docker inspect` and `ps`. | `phases/phase3/02_redis.sh:60,71` | Use a mounted `redis.conf` or ACL file, and `REDISCLI_AUTH` for the healthcheck. |
| 8 | Low | Generated `docker-compose.yml` files are `chmod 644`. Values are interpolated from env files, but check that no secret is ever written inline. | phases 3–4 | Use 640 or 600 for files under `/srv`. |
| 9 | Low | Containers have no hardening options (`no-new-privileges`, `cap_drop`, `read_only`, `pids_limit`, non-root `user`). | all compose templates | Add `security_opt: [no-new-privileges:true]` and `cap_drop: [ALL]` where possible, especially for OpenBot, which has a writable workspace. |
| 10 | Low | DB connections use `sslmode=disable`. This is acceptable only because they stay on the internal Docker network. | `phase4/03_openbot.sh` | Keep Postgres off any published port, or enable TLS. |
| 11 | Info | The example Grafana setup falls back to the password `CHANGE_ME_LOCAL_GRAFANA_PASS`. It is bound to 127.0.0.1, which limits the risk. | `examples/local-observability-receiver/docker-compose.yml:38` | Fail if no password is set (`${VAR:?}`). |
| 12 | Info | SSH keys imported from GitHub trust the GitHub account. A compromised GitHub account gives server access. | `phases/phase1/01_ssh.sh` | Show key fingerprints and ask for confirmation before writing them. |

## Positive Controls
- Key-only SSH, `PermitRootLogin no` (guarded), and fail2ban with Tailscale CGNAT addresses ignored.
- UFW default deny. Only 22, 80, 443, 41641/udp and `tailscale0` are allowed.
- Traefik: `exposedByDefault: false`, HSTS and security headers, the dashboard only reachable via Tailscale, and `acme.json` set to 600.
- Postgres and Redis sit only on `internal-net`, with no published ports.
- Unattended security upgrades. Encrypted restic backups to R2, with 700-mode scripts.
- Docker is installed from the signed apt repo, and env files are written atomically with mode 600.

## Priority Actions
1. Remove `NOPASSWD:ALL` (or make it opt-in) and replace Tailscale's `curl | sh` with the signed repo.
2. Pin image versions and add a docker-socket-proxy for Traefik.
3. Add rate limiting to the Windmill webhooks and baseline container hardening.
