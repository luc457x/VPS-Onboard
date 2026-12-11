# Security Report — VPS-Onboard

**Date:** 2026-12-06 · **Scope:** `install.sh`, `install-keys.sh`, `lib/`, `phases/`, `examples/` (static review, nothing was run against a live host)

## Summary
The overall security posture is solid. SSH is key-only with an anti-lockout guard, UFW denies inbound traffic by default, admin UIs only accept Tailscale addresses (`tailscale-only@file`), and Pi-hole and Prometheus refuse to bind to `0.0.0.0`. Secrets are generated with `openssl rand` and written to `chmod 600` env files, DNS API tokens are passed via `chmod 600` temp `curl -K` configs, OpenBot runs with a custom seccomp profile and `no-new-privileges:true`, and `.gitignore` covers `.env` and `acme.json`. The remaining risks are mostly supply-chain trust and privilege scope.

## Findings

| # | Severity | Finding | Location | Recommendation |
|---|----------|---------|----------|----------------|
| 1 | **High** | Passwordless sudo (`NOPASSWD:ALL`) for the admin user, who is also in the `docker` group (effectively root). A stolen SSH key means instant root. | `phases/phase1/07_ssh.sh:454` | Require a sudo password by default, or make NOPASSWD opt-in. Document that the `docker` group is equivalent to root. |
| 2 | **High** | `curl … \| sh` runs the Tailscale installer as root without checking its integrity. | `phases/phase1/08_network_firewall.sh:26` | Use Tailscale's signed apt repo (keyring + `signed-by`), the same way Docker is installed. |
| 3 | Medium | Phase 6 runs arbitrary install commands taken from env variables (`CLI_*_INSTALL_CMD`). Anyone who can write the `.env` file can run code. | `phases/phase6/01_agents_cli.sh:201-205` | Hard-code vetted commands or allow-list them. Make sure the `.env` file is owned by root with mode 600. |
| 4 | Medium | Unpinned moving image tags (`:latest` for Pi-hole, Windmill LSP, OpenBot; `:main` for Windmill). | `phases/phase3/03_pihole.sh:86`, `phases/phase4/01_windmill.sh:167,307`, `phases/phase4/02_openbot.sh:705` | Pin to versions or digests and update them intentionally. |
| 5 | Medium | Traefik mounts `docker.sock`. `:ro` does not limit the Docker API, so a compromised Traefik means host root. | `phases/phase2/02_traefik.sh:616` | Put a docker-socket-proxy in front of it (GET on containers/networks only). |
| 6 | Medium | The optional Windmill webhook route (`/api/w/*/jobs/run/`) is public when enabled, with no IP allow-list or rate limit. | `phases/phase4/01_windmill.sh:269` | Add a rate-limit middleware, require webhook tokens, and keep the route opt-in. |
| 7 | Low | The Redis password appears in process args and in the healthcheck (`--requirepass`, `redis-cli -a`), so it shows up in `docker inspect` and `ps`. | `phases/phase3/02_redis.sh:80,91` | Use a mounted `redis.conf` or ACL file, and `REDISCLI_AUTH` for the healthcheck. |
| 8 | Low | Generated `docker-compose.yml` files are `chmod 644`. Values are interpolated from env files, but ensure no secret is ever written inline. | phases 3–4 | Use 640 or 600 for files under `/srv`. |
| 9 | Low | Containers other than OpenBot lack hardening options (`no-new-privileges`, `cap_drop`, `read_only`, `pids_limit`). | compose templates (non-OpenBot) | Add `security_opt: [no-new-privileges:true]` and `cap_drop: [ALL]` where supported. |
| 10 | Low | DB connections use `sslmode=disable`. Acceptable only because they stay on the isolated internal Docker network. | `phases/phase4/01_windmill.sh`, `phases/phase4/02_openbot.sh` | Keep Postgres off any published port, or enable TLS. |
| 11 | Low | Optional rclone Google Drive FUSE mount uses `--allow-other --umask 002`, making `/srv/gdrive` world-readable to other local host users. | `phases/phase6/02_gdrive_mount.sh:359-362` | Tighten to `--umask 007` so only the configured UID/GID can access the mounted `.agents` folder. |
| 12 | Info | The example Grafana setup falls back to `CHANGE_ME_LOCAL_GRAFANA_PASS`. Bound to 127.0.0.1, which limits exposure. | `examples/local-observability-receiver/docker-compose.yml:38` | Fail if no password is set (`${VAR:?}`). |
| 13 | Info | SSH keys imported from GitHub trust the GitHub account. A compromised GitHub account grants server access. | `phases/phase1/07_ssh.sh`, `install-keys.sh` | Show key fingerprints and ask for confirmation before writing them. |

## Positive Controls
- Key-only SSH, guarded `PermitRootLogin no`, and fail2ban with Tailscale CGNAT addresses ignored.
- UFW default deny; only SSH, 80, 443, 41641/udp, and `tailscale0` are allowed.
- Traefik: `exposedByDefault: false`, HSTS and security headers, Tailscale-only admin UIs, `acme.json` set to 600, and DNS API tokens passed via `chmod 600` temp `curl -K` configs (never in CLI args).
- Postgres and Redis sit only on `internal-net`, with no published ports and live role/password reconciliation.
- OpenBot enforces a custom seccomp profile, `no-new-privileges:true`, isolated loop-disk workspace, and allowlisted `curl` flag parsing for server imports.
- Unattended security upgrades, encrypted restic GFS backups to R2 (700-mode scripts), Docker installed from signed apt repo, atomic `chmod 600` env files, and `chmod 700` reconfiguration archives.

## Priority Actions
1. Remove `NOPASSWD:ALL` (or make it opt-in) and replace Tailscale's `curl | sh` with the signed apt repo.
2. Pin image versions and add a docker-socket-proxy for Traefik.
