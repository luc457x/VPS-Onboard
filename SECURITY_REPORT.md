# Security Report — VPS-Onboard

**Date:** 2026-12-11 (Updated) · **Scope:** `install.sh`, `install-keys.sh`, `lib/`, `phases/`, `examples/` (static review + Debian 13 container test suite)

## Summary
The overall security posture is strong. Both High-severity findings and the top two Medium supply-chain / privilege-boundary findings have been remediated: the admin user now requires a sudo password by default (with `NOPASSWD:ALL` and the root-equivalent `docker` group opt-in, plus a sudo-password anti-lockout guard on root SSH lockdown), Tailscale installs from its signed Debian APT repository (`Signed-By`), all Docker images are pinned to explicit release tags or immutable digests, and Traefik talks to Docker exclusively through a hardened read-only `docker-socket-proxy` on an `internal: true` network instead of mounting `docker.sock`.

## Findings

| # | Severity | Status | Finding | Location | Recommendation |
|---|----------|--------|---------|----------|----------------|
| 1 | **High** | **Resolved** | Passwordless sudo (`NOPASSWD:ALL`) for the admin user, who was also in the root-equivalent `docker` group. | `phases/phase1/07_ssh.sh` | **Fixed:** Defaults to `ADMIN_SUDO_NOPASSWD=false` (sudo password required, interactive prompt or `ADMIN_PASSWORD_HASH`, plus anti-lockout guard before `PermitRootLogin no`) and `ADMIN_DOCKER_GROUP=false` (use `sudo docker`; `docker` group is opt-in and documented as root-equivalent). |
| 2 | **High** | **Resolved** | `curl … \| sh` ran the Tailscale installer as root without checking its integrity. | `phases/phase1/08_network_firewall.sh` | **Fixed:** Replaced with Tailscale's official signed Debian APT repository (`/usr/share/keyrings/tailscale-archive-keyring.gpg` + DEB822 `/etc/apt/sources.list.d/tailscale.sources` with `Signed-By`). |
| 3 | Medium | Open | Phase 6 runs arbitrary install commands taken from env variables (`CLI_*_INSTALL_CMD`). Anyone who can write the `.env` file can run code. | `phases/phase6/01_agents_cli.sh:201-205` | Hard-code vetted commands or allow-list them. Make sure the `.env` file is owned by root with mode 600. |
| 4 | Medium | **Resolved** | Unpinned moving image tags (`:latest` for Pi-hole, Windmill LSP, OpenBot; `:main` for Windmill; floating minor tags). | `.env.example`, phases 2–4 | **Fixed:** Pinned all images to verified release tags or immutable digests (`traefik:v3.6.25`, `tecnativa/docker-socket-proxy:v0.5.0`, `pgvector/pgvector:1.0.0-pg16`, `redis:7.4.12-alpine`, `pihole/pihole:2026.11.0`, `ghcr.io/windmill-labs/windmill:1.907.0`, `windmill-lsp@sha256:...`, `ghcr.io/nightly-labs/openbot:0.88.0` + matching `v0.88.0` seccomp profile). |
| 5 | Medium | **Resolved** | Traefik mounted `docker.sock` directly (`:ro` does not restrict Docker API mutations). | `phases/phase2/02_traefik.sh`, `phases/phase2/03_traefik_hardening.sh` | **Fixed:** Added a read-only `traefik-socket-proxy` (`tecnativa/docker-socket-proxy:v0.5.0`, `POST=0`, `EXEC=0`, `SECRETS=0`, `read_only: true`, `no-new-privileges:true`) on a dedicated `internal: true` network (`socket-proxy-net`), removed `/var/run/docker.sock` from Traefik, and pointed Traefik to `tcp://traefik-socket-proxy:2375`. |
| 6 | Medium | Open | The optional Windmill webhook route (`/api/w/*/jobs/run/`) is public when enabled, with no IP allow-list or rate limit. | `phases/phase4/01_windmill.sh:269` | Add a rate-limit middleware, require webhook tokens, and keep the route opt-in. |
| 7 | Low | Open | The Redis password appears in process args and in the healthcheck (`--requirepass`, `redis-cli -a`), so it shows up in `docker inspect` and `ps`. | `phases/phase3/02_redis.sh:80,91` | Use a mounted `redis.conf` or ACL file, and `REDISCLI_AUTH` for the healthcheck. |
| 8 | Low | Open | Generated `docker-compose.yml` files are `chmod 644`. Values are interpolated from env files, but ensure no secret is ever written inline. | phases 3–4 | Use 640 or 600 for files under `/srv`. |
| 9 | Low | Open | Containers other than OpenBot/Traefik lack hardening options (`no-new-privileges`, `cap_drop`, `read_only`, `pids_limit`). | compose templates (non-OpenBot/Traefik) | Add `security_opt: [no-new-privileges:true]` and `cap_drop: [ALL]` where supported. |
| 10 | Low | Open | DB connections use `sslmode=disable`. Acceptable only because they stay on the isolated internal Docker network. | `phases/phase4/01_windmill.sh`, `phases/phase4/02_openbot.sh` | Keep Postgres off any published port, or enable TLS. |
| 11 | Low | Open | Optional rclone Google Drive FUSE mount uses `--allow-other --umask 002`, making `/srv/gdrive` world-readable to other local host users. | `phases/phase6/02_gdrive_mount.sh:359-362` | Tighten to `--umask 007` so only the configured UID/GID can access the mounted `.agents` folder. |
| 12 | Info | Open | The example Grafana setup falls back to `CHANGE_ME_LOCAL_GRAFANA_PASS`. Bound to 127.0.0.1, which limits exposure. | `examples/local-observability-receiver/docker-compose.yml:38` | Fail if no password is set (`${VAR:?}`). |
| 13 | Info | Open | SSH keys imported from GitHub trust the GitHub account. A compromised GitHub account grants server access. | `phases/phase1/07_ssh.sh`, `install-keys.sh` | Show key fingerprints and ask for confirmation before writing them. |

## Positive Controls
- Key-only SSH, password-required sudo by default (opt-in `NOPASSWD` and root-equivalent `docker` group), guarded `PermitRootLogin no` (requiring both verified SSH keys and usable sudo access), and fail2ban with Tailscale CGNAT addresses ignored.
- UFW default deny; only SSH, 80, 443, 41641/udp, and `tailscale0` are allowed.
- Signed APT repositories (`Signed-By`) for both Docker CE and Tailscale; zero `curl | sh` root installers in core phases 1–5.
- Traefik: read-only `docker-socket-proxy` on an `internal: true` network (no `docker.sock` mount on Traefik), `no-new-privileges:true`, `exposedByDefault: false`, HSTS and security headers, Tailscale-only admin UIs, `acme.json` set to 600, and DNS API tokens passed via `chmod 600` temp `curl -K` configs (never in CLI args).
- All container images pinned to verified release tags or immutable multi-arch digests.
- Postgres and Redis sit only on `internal-net`, with no published ports and live role/password reconciliation.
- OpenBot enforces a version-pinned custom seccomp profile, `no-new-privileges:true`, isolated loop-disk workspace, and allowlisted `curl` flag parsing for server imports.
- Unattended security upgrades, encrypted restic GFS backups to R2 (700-mode scripts), atomic `chmod 600` env files, and `chmod 700` reconfiguration archives.

## Remaining Priority Actions
1. Allow-list or hard-code Phase 6 `CLI_*_INSTALL_CMD` installers (Finding #3) and add rate-limiting middleware when optional `WINDMILL_PUBLIC_WEBHOOKS=true` is enabled (Finding #6).
2. Move Redis auth out of CLI arguments into a mounted config / `REDISCLI_AUTH` (Finding #7) and extend `no-new-privileges:true` / `cap_drop` to remaining containers (Finding #9).
