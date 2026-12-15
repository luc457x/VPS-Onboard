# **Technical Specification & Orchestrator Plan: `VPS-Onboard` Phases 1, 2, 3, 4, 5, and 6 (Debian 13\)**

Modular orchestration framework, host hardening, memory governance, and production deployment blueprints for self-hosted AI, workflow automation, and infrastructure services on Debian 13 (Trixie).

# **1\. Repository File Tree & Extension Plan**

Modular repository layout:

```text
VPS-Onboard/
├── .env.example                            # Version-controlled master config & prompt-override schema
├── .github/
│   └── workflows/
│       └── ci.yml                          # GitHub Actions CI: ShellCheck + Docker test suite
├── .shellcheckrc                           # ShellCheck config (`external-sources=true`)
├── BACKLOG.md                              # Tracked fixes & upcoming improvements
├── README.md                               # Quick-start guide and CLI usage reference
├── SECURITY_REPORT.md                      # Static security review findings & controls
├── bootstrap.sh                            # Zero-residue curl|sudo bash installer for `/usr/local/bin/config`
├── install-keys.sh                         # Standalone GitHub SSH authorized_keys installer helper (validated + 0600 atomic)
├── install.sh                              # Extended entrypoint: loads .env before module defaults, supports `config` TUI, --phase, --only, --update, --install-cli
├── lib/
│   ├── common.sh                           # Safe .env parser (escaped quotes), prompts, tz resolver, swap math, multi-file secret fallback
│   ├── cleanup.sh                          # Interactive reconfiguration archiving & safe cleanup helpers
│   ├── compose.sh                          # Shared helpers: render/validate Compose, $-safe render_env_file() / set_compose_env_var(), health wait
│   ├── self_install.sh                     # Runtime installation to /usr/local/lib/vps-onboard, /usr/local/bin/config wrapper, and --update
│   └── tui.sh                              # Zero-dependency ANSI TUI menus & plain-TTY fallback
├── phases/
│   ├── phase1/                             # Base VPS Setup & Host Hardening
│   │   ├── run.sh
│   │   ├── 01_apt_upgrade.sh               # System apt-get update && apt-get upgrade with safe conffile defaults
│   │   ├── 02_unattended_upgrades.sh       # Debian 13 trixie-security unattended-upgrades + apt-listchanges
│   │   ├── 03_hostname.sh                  # Optional RFC 1123 hostname (hostnamectl + /etc/hosts 127.0.1.1 sync)
│   │   ├── 04_timezone_ntp.sh              # VPS_TIMEZONE (default America/Sao_Paulo, OS fallback) + timesyncd
│   │   ├── 05_swap.sh                      # Dynamic RAM-based swap (SWAP_MODE=full|half|quarter|skip|ask; recommended: full=8G)
│   │   ├── 06_disk_layout.sh               # 45G Linux reserve + auto remainder OpenBot ext4 loop image & /srv tree
│   │   ├── 07_ssh.sh                       # Unified: admin user (sudo; password required by default, docker group opt-in) -> SSH keys -> key-only hardening -> guarded root lock
│   │   ├── 08_network_firewall.sh          # Tailscale (signed APT repo), Tailscale DNS & UFW allow-list
│   │   └── 09_fail2ban.sh                  # systemd-backend sshd jail ignoring loopback & Tailscale CGNAT
│   ├── phase2/
│   │   ├── run.sh
│   │   ├── 01_docker.sh                    # Docker CE + Compose, daemon.json local log driver + userland-proxy=false, shared networks
│   │   ├── 02_traefik.sh                   # Traefik v3 detection ("Do Not Touch" preserved) + Tailscale/Hostinger/Cloudflare TLS scaffold
│   │   ├── 03_traefik_hardening.sh         # Additive middlewares.yml (tailscale-only@file, sec-headers@file) + ACME TLS sync
│   │   └── 04_dns_records.sh               # Automatic Tailscale DNS A-record upsert via Hostinger or Cloudflare API
│   ├── phase3/                             # Core Data, DNS & Observability (Portainer omitted)
│   │   ├── run.sh
│   │   ├── 01_postgres_pgvector.sh         # /srv/data/postgres + Windmill/App/pg_monitor roles + pgvector extension
│   │   ├── 02_redis.sh                     # /srv/data/redis + password auth + maxmemory guardrail
│   │   ├── 03_pihole.sh                    # /srv/infra/pihole + strict ${TAILSCALE_IP}:53 binding guard
│   │   └── 04_prometheus_observability.sh  # /srv/infra/prometheus + exporters + Tailscale remote_write (60s scrape, 3d/2GB local)
│   ├── phase4/                             # Application & AI Stack
│   │   ├── run.sh
│   │   ├── 01_windmill.sh                  # /srv/windmill (2 workers, optional LSP off by default, dual-route UI vs optional webhook, live DB role reconcile)
│   │   └── 02_openbot.sh                   # /srv/openbot (4 GB RAM + 2 GB swap, optional opt-in openbot_dind sidecar (default off), import & optional GDrive bind)
│   ├── phase5/                             # Automated Encrypted Cloudflare R2 Backups
│   │   ├── run.sh
│   │   ├── 01_restic_setup.sh              # Install restic, interactive R2 auth, init repo, deploy GFS backup/restore scripts
│   │   └── 02_backup_timer.sh              # systemd GFS daily/weekly/monthly timers + 4 GB->3 GB monthly cap guard
│   └── phase6/                             # Optional Interactive Agents CLI & Developer Tools (auto-skipped when unattended)
│       ├── run.sh                          # Phase 6 runner (honors --skip-agents-cli & --non-interactive)
│       ├── 01_agents_cli.sh                # Per-tool interactive install/skip: Agy, Codex, ClaudeCode, herdr, tokless
│       └── 02_gdrive_mount.sh              # Optional rclone Google Drive FUSE3 mount (.agents) + OpenBot /workspace/gdrive bind
├── examples/
│   ├── README.md                           # Examples overview
│   └── local-observability-receiver/       # Local PC Prometheus remote_write receiver + Grafana stack
└── tests/
    └── test_in_docker.sh                   # Extended Debian 13 container test suite covering Phases 1–6
```

### Host Runtime Layout (`/srv` & `/usr/local`)

* `/usr/local/lib/vps-onboard/` (~500 KB runtime footprint): Persistent runtime installation containing `install.sh`, `.env.example`, `lib/`, `phases/`, and `VERSION` (excludes `.git/` and `tests/`).
* `/usr/local/bin/config` (with symlink `/usr/local/bin/vps-onboard` → `config`): Global host CLI entrypoint. Bare `config` on an interactive TTY opens the TUI menu (with **Run Full Installation** pre-selected); passing mode flags (`--phase`, `--only`, `--dry-run`, `--non-interactive`, `--list`, `--update`, `--no-menu`) executes directly. Auto-escalates via `sudo -E` on interactive TTY for mutating runs when invoked as a non-root user.
* `/srv/infra/.env` (`root:root`, `chmod 600`): Canonical single source of truth on the host. Phase modules generate service-scoped `.env` files (`chmod 600`) without overwriting manual customizations.
* `/srv/infra/.reconfig-archives/` (`chmod 700`): Timestamped backups of modified config files created during interactive reconfiguration (retaining `VPS_RECONFIG_KEEP_ARCHIVES=3` per component).
* `/srv/infra/pihole/`: Contains Pi-hole Compose blueprint, service `.env` (`chmod 600`), `etc-pihole/`, and `etc-dnsmasq.d/`.
* `/srv/infra/prometheus/`: Contains Prometheus + exporters Compose blueprint, `prometheus.yml`, service `.env` (`chmod 600`), optional `remote_write_password` (`chmod 600`), and `data/` TSDB blocks (3d / 2 GB local retention, excluded from Phase 5 offsite backups).
* `/srv/infra/backup/` (`chmod 700`): Root-only backup directory housing `run-backup.sh`, `restore-runbook.sh`, `excludes.txt`, ephemeral private staging/restore dirs (`.staging/`, `.restore.*`), lock file `/run/vps-backup.lock`, and runtime log `/var/log/vps-backup.log`.
* `/srv/data/postgres/`: Contains Compose definition, service `.env` (`chmod 600`), `initdb/` (roles, databases, and `pgvector` extension), `conf/postgresql.conf`, and `pgdata/`.
* `/srv/data/redis/`: Contains Redis Compose definition, service `.env` (`chmod 600`), and persistent `data/` volume.
* `/srv/traefik/`: Houses Compose blueprint, `.env` (`chmod 600`), `conf/traefik.yml`, `dynamic/` (`middlewares.yml`, optional `postgres-tcp.yml`, optional `apex-redirect.yml`), `.dns-records-synced`, and `acme/` + `acme/acme.json` (`chmod 600`, owned by `TRAEFIK_UID:TRAEFIK_GID`, default `65532:65532`).
* `/srv/windmill/`: Contains Windmill stack Compose, service `.env` (`chmod 600`), and `worker_logs/`.
* `/srv/openbot/`: Contains OpenBot Compose blueprint, service `.env` (`chmod 600`), `seccomp.json`, root-owned `dind/{certs,cli}/` DinD mTLS/CLI staging, and isolated ext4 loopback mount point `/srv/openbot/workspace` (default `OPENBOT_DISK_GB=auto` = remaining disk after `45 GB` Linux `/` reserve and `8 GB` `/swapfile`, ~`42–47 GB` on a 100 GB VPS; excluded from Phase 5 offsite backups).
* `/srv/gdrive/` *(optional, Phase 6)*: rclone FUSE3 mountpoint for Google Drive `.agents` subfolder, optionally bind-mounted into OpenBot at `/workspace/gdrive:rslave`.

## 2. Master `.env.example` Schema & 8 GB RAM Budget Math

### 2.1 8 GB RAM + Swap Budget Verification Table

Host Physical RAM: **8,192 MiB (8 GB)** | Host Swap: **8,192 MiB (`SWAP_MODE=full`, 8 GB)** (`vm.swappiness=10`) | Total Host Virtual Memory: **16,384 MiB (16 GB)**.

| Service / Component | Idle RAM | Hard Limit (`mem_limit`) | Swap Cushion (`SWAP_ADD`) | Total Ceiling (`memswap_limit`) | CPU Cap | Network Scope |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Host OS + Tailscale + Dockerd** | ~450 MiB | Uncapped | N/A | Host Managed | Uncapped | Host / `tailscale0` |
| **Traefik v3 Edge Proxy** | ~65 MiB | 256 MiB | 256 MiB | 512 MiB | Uncapped | `traefik-net` + `internal-net` + `socket-proxy-net` (`:80`, `:443`, Tailscale `:5432`, `:8443–8445`) |
| **Traefik Docker Socket Proxy (RO)** | ~10 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `socket-proxy-net` (`internal: true`, no ports) |
| **PostgreSQL 16 + pgvector** | ~220 MiB | 768 MiB | 512 MiB | 1,280 MiB | Uncapped | `internal-net` (No public ports) |
| **Redis 7 (`maxmemory 256mb`)** | ~25 MiB | 382 MiB | 128 MiB | 510 MiB | Uncapped | `internal-net` (No public ports) |
| **Pi-hole DNS Server** | ~95 MiB | 384 MiB | 128 MiB | 512 MiB | Uncapped | `traefik-net` + `${TAILSCALE_IP}:53` |
| **Prometheus (3d / 2 GB TSDB, 60s scrape)** | ~90 MiB | 384 MiB | 256 MiB | 640 MiB | Uncapped | `internal-net` + `traefik-net` (+ optional `${TAILSCALE_IP}:9090`) |
| **Node Exporter** | ~15 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **cAdvisor (`--housekeeping_interval=60s`)** | ~45 MiB | 128 MiB | 64 MiB | 192 MiB | Uncapped | `internal-net` only |
| **PostgreSQL Exporter (`pg_monitor` role)** | ~20 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **Redis Exporter** | ~15 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **Windmill Server** | ~130 MiB | 512 MiB | 512 MiB | 1,024 MiB | Uncapped | `traefik-net` + `internal-net` |
| **Windmill Worker (`NUM_WORKERS=2`)** | ~220 MiB | 2,048 MiB | 1,024 MiB | 3,072 MiB | Uncapped | `internal-net` only |
| **Windmill LSP** *(Opt-in, `WINDMILL_ENABLE_LSP=false`)* | *(~90 MiB)* | *(384 MiB)* | *(256 MiB)* | *(640 MiB)* | Uncapped | `internal-net` only *(excluded from default totals)* |
| **OpenBot** | ~250 MiB | 4,096 MiB | 2,048 MiB | 6,144 MiB | Uncapped | `internal-net` *(+ `openbot-dind-net` if opted in)* |
| **OpenBot DinD** *(Opt-in, `OPENBOT_ENABLE_DIND=ask`, default false)* | *(~100 MiB)* | *(2,048 MiB)* | *(1,024 MiB)* | *(3,072 MiB)* | Uncapped | `openbot-dind-net` only *(excluded from default totals)* |
| **TOTALS (Default Stack)** | **~1,650 MiB** | **9,214 MiB** | **5,184 MiB** | **14,398 MiB** | **Uncapped** | **Zero Public DB/DNS/Metrics Ports** |

#### Budget Analysis
* **Steady-State Footprint (~1.65 GB / 8.0 GB):** Leaves ~6.35 GB of unallocated physical RAM available for the Linux virtual memory manager, page caching, PostgreSQL shared/effective cache hits, and burst allocations without swapping.
* **Split-Retention Observability:** Grafana is **not** deployed on the VPS. Prometheus runs lean with `3d` / `2GB` WAL-compressed local TSDB retention and a `60s` scrape interval, pushing samples via `remote_write` over the private Tailscale mesh (`100.64.0.0/10` / MagicDNS) to a local PC receiver (Prometheus `--web.enable-remote-write-receiver` or VictoriaMetrics) where Grafana provides long-term (`30d–180d+`) retention.
* **Spike Safety & Opt-In DinD Headroom:** With `SWAP_MODE=full` (8 GB `/swapfile` created in Phase 1), total host virtual memory is **16,384 MiB (16.0 GiB)**. Under the default stack (`OPENBOT_ENABLE_DIND` = false / opt-in), worst-case aggregate ceilings sum to `14,398 MiB` (`9,214 MiB` RAM + `5,184 MiB` swap cushion), staying strictly within total host virtual memory (~`2.0 GiB` margin). Enabling optional `openbot_dind` (`+3,072 MiB`) brings peak ceilings to `17,470 MiB` (`11,262 MiB` RAM + `6,208 MiB` swap), relying on `vm.swappiness=10` and statistical non-coincidence of peak bursts across `openbot`, `openbot_dind`, and `windmill_worker` (or tuning down `OPENBOT_DIND_MEM_LIMIT` / `WINDMILL_WORKER_MEM_LIMIT`).

### 2.2 Complete `.env.example`

```dotenv
# ==============================================================================
# VPS-Onboard Master Configuration (.env.example)
# Copy/generate to /srv/infra/.env (chmod 600). NEVER commit real secrets to Git.
# ==============================================================================

# Global Installer & Host Defaults
INFRA_ENV_PATH=/srv/infra/.env
VPS_TIMEZONE=America/Sao_Paulo          # If empty, auto-detected from host OS timezone
BASE_DOMAIN=example.com                 # Custom root domain (e.g. mydomain.com) or Tailscale MagicDNS FQDN (*.ts.net)
VPS_RECONFIG_KEEP_ARCHIVES=3            # Number of historical config archives kept per component on reconfigure
VPS_KEEP_INLINE_BACKUPS=1               # Number of inline .bak.* backups kept alongside modified files

# Phase 1: Base VPS Setup & Host Hardening
ENABLE_APT_UPGRADE=ask                  # yes | no | ask (apt-get update && apt-get upgrade)

ENABLE_UNATTENDED_UPGRADES=ask          # yes | no | ask
UNATTENDED_AUTO_REBOOT=false            # Keep false to avoid unexpected agent interruptions

ENABLE_HOSTNAME=ask                     # yes | no | ask
VPS_HOSTNAME=                           # Optional RFC 1123 hostname (e.g. vps-debian13); prompted interactively if empty

SWAP_MODE=ask                           # full | half | quarter | skip | ask (recommended: full=8G on 8G VPS)
SWAPPINESS=10

LINUX_RESERVE_GB=45                     # Minimum free/usable GB reserved on / for Linux, Docker, Postgres, Prometheus
OPENBOT_DISK_GB=auto                    # auto (remainder after 45G Linux + 8G swap, ~42-47G on 100G VPS) or explicit integer GB

SSH_PORT=22
GITHUB_USER=                            # GitHub username for SSH authorized_keys import
ENABLE_ADMIN_USER=ask                   # yes | no | ask (create non-root login user BEFORE importing SSH keys)
ADMIN_USER=deploy                       # Non-root sudo login user that receives the SSH keys
ADMIN_SUDO_NOPASSWD=false               # false (default, require sudo password) | true (opt-in NOPASSWD:ALL)
ADMIN_DOCKER_GROUP=false                # false (default, use `sudo docker`) | true (opt-in; NOTE: docker group is root-equivalent)
ADMIN_PASSWORD_HASH=                    # Optional crypt hash (e.g. `openssl passwd -6`) for unattended sudo password setup
ENABLE_SSH_HARDENING=ask                # yes | no | ask (PasswordAuthentication no, PubkeyAuthentication yes)
LOCK_ROOT_SSH=ask                       # yes | no | ask (PermitRootLogin no; requires verified ADMIN_USER key + sudo access)

TAILSCALE_AUTHKEY=                      # Optional tskey-auth-... for unattended tailscale up
TAILSCALE_ACCEPT_DNS=ask                # yes | no | ask
TAILSCALE_DISABLE_SNAT=true             # true = run 'tailscale set --snat-subnet-routes=false' so Docker/Traefik see real Tailscale client IPs
ENABLE_UFW=ask                          # yes | no | ask (skip if Hostinger external firewall used)

ENABLE_FAIL2BAN=ask                     # yes | no | ask
FAIL2BAN_BANTIME=1h
FAIL2BAN_FINDTIME=10m
FAIL2BAN_MAXRETRY=5

# Phase 2: Docker & Traefik Edge Ingress
DOCKER_LOG_DRIVER=local
TRAEFIK_NET_NAME=traefik-net
INTERNAL_NET_NAME=internal-net

ENABLE_TRAEFIK_HARDENING=ask            # yes | no | ask
TRAEFIK_DIR=/srv/traefik
TRAEFIK_IMAGE=traefik:v3.6.25
TRAEFIK_UID=65532
TRAEFIK_GID=65532
TRAEFIK_MEM_LIMIT=256m
TRAEFIK_SWAP_ADD=256m
TRAEFIK_SOCKET_PROXY_IMAGE=tecnativa/docker-socket-proxy:v0.5.0
TRAEFIK_SOCKET_PROXY_MEM_LIMIT=64m
TRAEFIK_SOCKET_PROXY_SWAP_ADD=64m
TRAEFIK_DOMAIN_MODE=ask                 # tailscale (default/recommended, zero API tokens) | custom | ask
TRAEFIK_DASHBOARD_DOMAIN=traefik.example.com

TRAEFIK_ACME_EMAIL=admin@example.com
TRAEFIK_ACME_MODE=ask                   # tailscale (default, zero API tokens) | dns01 | http01 | ask
TRAEFIK_DNS_PROVIDER=ask                # tailscale (default) | hostinger | cloudflare | none | ask
TRAEFIK_CERT_RESOLVER=letsencrypt       # letsencrypt | tailscale (auto-synced from TRAEFIK_ACME_MODE)
HOSTINGER_API_TOKEN=                    # Required if TRAEFIK_DNS_PROVIDER=hostinger (hPanel -> Profile -> API)
CF_DNS_API_TOKEN=                       # Required if TRAEFIK_DNS_PROVIDER=cloudflare (Zone:DNS:Edit)
ENABLE_DNS_AUTO_RECORDS=ask             # yes | no | ask (auto-upsert Tailscale A records for traefik/pihole/windmill/prometheus/postgres)
TRAEFIK_APEX_EXTERNAL_REDIRECT_URL=     # Optional public redirect URL for apex BASE_DOMAIN outside VPN (e.g. https://lucas7x.win); inside Tailscale redirects to Traefik services UI
TRAEFIK_EXPOSE_POSTGRES_TCP=true        # true = route PostgreSQL through Traefik TCP strictly on ${TAILSCALE_IP}:5432 (tailscale-only-tcp@file)
POSTGRES_DOMAIN=postgres.example.com

# Phase 3: PostgreSQL (pgvector), Redis, Pi-hole
ENABLE_POSTGRES=ask                     # yes | no | ask
POSTGRES_IMAGE=pgvector/pgvector:1.0.0-pg16
POSTGRES_MEM_LIMIT=768m
POSTGRES_SWAP_ADD=512m
POSTGRES_SUPERUSER=postgres
POSTGRES_SUPERUSER_PASSWORD=CHANGE_ME_STRONG_PG_SUPERPASS
POSTGRES_SHARED_BUFFERS=192MB
POSTGRES_EFFECTIVE_CACHE_SIZE=512MB
POSTGRES_WORK_MEM=4MB
POSTGRES_MAINTENANCE_WORK_MEM=64MB
POSTGRES_MAX_CONNECTIONS=60

WINDMILL_DB_NAME=windmill
WINDMILL_DB_USER=windmill
WINDMILL_DB_PASSWORD=CHANGE_ME_STRONG_WM_DBPASS

APP_DB_NAME=openbot_memory
APP_DB_USER=openbot_app
APP_DB_PASSWORD=CHANGE_ME_STRONG_APP_DBPASS

ENABLE_REDIS=ask                        # yes | no | ask
REDIS_IMAGE=redis:7.4.12-alpine
REDIS_MEM_LIMIT=382m
REDIS_SWAP_ADD=128m
REDIS_MAXMEMORY=256mb
REDIS_MAXMEMORY_POLICY=allkeys-lru
REDIS_PASSWORD=CHANGE_ME_STRONG_REDIS_PASS

ENABLE_PIHOLE=ask                       # yes | no | ask
PIHOLE_IMAGE=pihole/pihole:2026.11.0
PIHOLE_MEM_LIMIT=384m
PIHOLE_SWAP_ADD=128m
PIHOLE_DOMAIN=pihole.example.com
PIHOLE_WEBPASSWORD=CHANGE_ME_STRONG_PIHOLE_PASS
PIHOLE_UPSTREAM_DNS_1=1.1.1.1
PIHOLE_UPSTREAM_DNS_2=9.9.9.9
PIHOLE_DNSSEC=true                      # Validate DNSSEC replies (1.1.1.1 & 9.9.9.9 support DNSSEC)
PIHOLE_DOMAIN_NEEDED=true               # Never forward non-FQDN A/AAAA queries upstream
PIHOLE_BOGUS_PRIV=true                  # Never forward reverse lookups for RFC 1918 private ranges
PIHOLE_RATE_LIMIT_COUNT=2000            # Max queries per client per interval (0 = disable)
PIHOLE_RATE_LIMIT_INTERVAL=60           # Rate-limit window in seconds (0 = disable)
PIHOLE_REV_SERVERS=                     # Auto-derived for Tailscale MagicDNS (100.64.0.0/10 -> 100.100.100.100); set 'none' to disable

# Phase 3 Observability: Prometheus + Exporters + Tailscale remote_write (No Grafana on VPS)
ENABLE_PROMETHEUS=ask                   # yes | no | ask
PROMETHEUS_IMAGE=prom/prometheus:v2.55.1
PROMETHEUS_MEM_LIMIT=384m
PROMETHEUS_SWAP_ADD=256m
PROMETHEUS_RETENTION_TIME=3d
PROMETHEUS_RETENTION_SIZE=2GB
PROMETHEUS_SCRAPE_INTERVAL=60s
PROMETHEUS_SCRAPE_TIMEOUT=15s
PROMETHEUS_BIND_TAILSCALE_PORT=false    # true = bind ${TAILSCALE_IP}:9090:9090 (strict CGNAT guard)
PROMETHEUS_EXPOSE_TRAEFIK=true          # true = expose Prometheus UI via Traefik (Tailscale :8445 or prometheus.<BASE_DOMAIN>, tailscale-only)
PROMETHEUS_DOMAIN=prometheus.example.com
PROMETHEUS_EXTERNAL_LABEL_INSTANCE=vps-debian13
PROMETHEUS_REMOTE_WRITE_ENABLED=ask     # yes | no | ask (true prompts for URL if empty)
PROMETHEUS_REMOTE_WRITE_URL=            # e.g. http://<local-pc-tailscale-ip>:9090/api/v1/write
PROMETHEUS_REMOTE_WRITE_USER=           # Optional Basic Auth username
PROMETHEUS_REMOTE_WRITE_PASSWORD=       # Optional Basic Auth password

NODE_EXPORTER_IMAGE=prom/node-exporter:v1.9.0
NODE_EXPORTER_MEM_LIMIT=64m
NODE_EXPORTER_SWAP_ADD=64m

CADVISOR_IMAGE=gcr.io/cadvisor/cadvisor:v0.51.0
CADVISOR_MEM_LIMIT=128m
CADVISOR_SWAP_ADD=64m

POSTGRES_EXPORTER_IMAGE=prometheuscommunity/postgres-exporter:v0.16.0
POSTGRES_EXPORTER_MEM_LIMIT=64m
POSTGRES_EXPORTER_SWAP_ADD=64m
POSTGRES_EXPORTER_USER=postgres_exporter
POSTGRES_EXPORTER_PASSWORD=CHANGE_ME_STRONG_PG_EXPORTER_PASS

REDIS_EXPORTER_IMAGE=oliver006/redis_exporter:v1.67.0-alpine
REDIS_EXPORTER_MEM_LIMIT=64m
REDIS_EXPORTER_SWAP_ADD=64m

# Phase 4: Windmill, OpenBot
ENABLE_WINDMILL=ask                     # yes | no | ask
WINDMILL_IMAGE=ghcr.io/windmill-labs/windmill:1.907.0
WINDMILL_LSP_IMAGE=ghcr.io/windmill-labs/windmill-lsp@sha256:4e76621383915a938b8d45a9fab4bf4b8769068a73c079fccbbbc23be8da092e
WINDMILL_DOMAIN=windmill.example.com
WINDMILL_WORKERS=2
WINDMILL_SERVER_MEM_LIMIT=512m
WINDMILL_SERVER_SWAP_ADD=512m
WINDMILL_WORKER_MEM_LIMIT=2048m
WINDMILL_WORKER_SWAP_ADD=1024m
WINDMILL_ENABLE_LSP=false
WINDMILL_LSP_MEM_LIMIT=384m
WINDMILL_LSP_SWAP_ADD=256m
WINDMILL_PUBLIC_WEBHOOKS=false          # true = expose /api/w/*/jobs/run/* publicly without tailscale-only

ENABLE_OPENBOT=ask                      # yes | no | ask
OPENBOT_IMAGE=ghcr.io/nightly-labs/openbot:0.88.0
OPENBOT_SECCOMP_URL=https://raw.githubusercontent.com/nightly-labs/openbot/v0.88.0/docker/seccomp.json
OPENBOT_SHM_SIZE=1g
OPENBOT_STOP_GRACE_PERIOD=60s
OPENBOT_GIT_NAME=openbot
OPENBOT_GIT_EMAIL=openbot@users.noreply.github.com
OPENBOT_MEM_LIMIT=4g
OPENBOT_SWAP_ADD=2g
OPENBOT_CPUS=                           # Empty = uncapped CPU
OPENBOT_EXPOSE_TRAEFIK=false            # Upstream OpenBot has no inbound HTTP UI (connects outbound via WebRTC to openbot.run/app)
OPENBOT_DOMAIN=openbot.example.com
OPENBOT_ENABLE_DIND=ask                 # yes | no | ask (default: false; yes = opt-in privileged openbot-dind sidecar for nested containers)
OPENBOT_DIND_IMAGE=docker:29.10.2-dind  # Pinned multi-arch Docker-in-Docker image (never :latest or :dind)
OPENBOT_DIND_MEM_LIMIT=2g               # RAM ceiling shared by openbot-dind + OpenBot's child containers
OPENBOT_DIND_SWAP_ADD=1g                # Swap ceiling added on top of OPENBOT_DIND_MEM_LIMIT
OPENBOT_DIND_CPUS=                      # Empty = uncapped CPU
ENABLE_OPENBOT_IMPORT=ask               # yes | no | ask (import an existing OpenBot server archive/folder)
OPENBOT_IMPORT_SOURCE=                  # Optional local path (zip/folder/tar), HTTP(S) URL, or curl command

# Phase 5: Encrypted Automated Backups to Cloudflare R2 (Free Tier Safe)
ENABLE_R2_BACKUP=ask                    # yes | no | ask
R2_ACCOUNT_ID=
R2_BUCKET=vps-onboard-backups
R2_ACCESS_KEY_ID=
R2_SECRET_ACCESS_KEY=
RESTIC_PASSWORD=CHANGE_ME_STRONG_RESTIC_ENCRYPTION_PASS

BACKUP_DAILY_ONCALENDAR="*-*-* 00:00:00"
BACKUP_WEEKLY_ONCALENDAR="Fri *-*-* 23:00:00"
BACKUP_MONTHLY_ONCALENDAR="*-*-01 01:00:00"
BACKUP_RANDOMIZED_DELAY=0
BACKUP_KEEP_DAILY=6                     # Daily snapshots (days 1-6; oldest promoted to weekly on Fri 23:00 -> day 7)
BACKUP_KEEP_WEEKLY=3                    # Weekly snapshots (weeks 1-3; oldest promoted to monthly on 1st 01:00 -> week 4)
R2_MAX_GB=4                             # Max repo size cap (GiB); triggers monthly-only pruning down to R2_PRUNE_TARGET_GB
R2_PRUNE_TARGET_GB=3                    # Target size (GiB) after pruning oldest monthly snapshots

# Phase 6: Optional Interactive Agents CLI & Developer Tools (Skipped in Pure Automated Installs)
ENABLE_AGENTS_CLI=ask                   # yes | no | ask (auto-skipped on --non-interactive or --skip-agents-cli)
INSTALL_CLI_AGY=ask                     # yes | no | ask (Antigravity CLI: agy)
INSTALL_CLI_CODEX=ask                   # yes | no | ask (OpenAI Codex CLI: codex)
INSTALL_CLI_CLAUDE=ask                  # yes | no | ask (Anthropic Claude Code CLI: claude)
INSTALL_CLI_HERDR=ask                   # yes | no | ask (Herdr terminal runtime / agent multiplexer: herdr)
INSTALL_CLI_TOKLESS=ask                 # yes | no | ask (Tokless coding-agent setup tool: tokless)
CLI_AGY_INSTALL_CMD="curl -fsSL https://antigravity.google/cli/install.sh | bash"
CLI_CODEX_INSTALL_CMD="npm install -g @openai/codex@latest"
CLI_CLAUDE_INSTALL_CMD="curl -fsSL https://claude.ai/install.sh | bash"
CLI_HERDR_INSTALL_CMD="curl -fsSL https://herdr.dev/install.sh | sh"
CLI_TOKLESS_INSTALL_CMD="curl -fsSL https://raw.githubusercontent.com/HoangP8/tokless/main/scripts/install.sh | bash"

ENABLE_GDRIVE_MOUNT=ask                 # yes | no | ask (mount Google Drive subfolder via rclone + FUSE3)
GDRIVE_REMOTE_NAME=gdrive               # rclone remote name
GDRIVE_REMOTE_FOLDER=.agents            # Folder inside Google Drive to create/mount (isolated from rest of Drive)
GDRIVE_MOUNT_PATH=/srv/gdrive           # Host FUSE mountpoint (bind-mounted into OpenBot as /workspace/gdrive:rslave)
GDRIVE_CLIENT_ID=                       # Optional Google Cloud OAuth Client ID (leave empty for rclone shared key)
GDRIVE_CLIENT_SECRET=                   # Optional Google Cloud OAuth Client Secret (leave empty for rclone shared key)
GDRIVE_RCLONE_TOKEN=                    # Optional pre-authorized rclone JSON token (for unattended/env setup)
GDRIVE_VFS_CACHE_MAX_SIZE=2G            # Max local disk cache size for rclone VFS
GDRIVE_VFS_CACHE_MAX_AGE=24h            # Max age for untouched cached files
GDRIVE_BIND_OPENBOT=true                # Bind-mount GDRIVE_MOUNT_PATH -> /workspace/gdrive:rslave in OpenBot & restart
```

# **3\. Cross-Cutting Helpers (`lib/common.sh`, `lib/cleanup.sh`, `lib/compose.sh`, `lib/self_install.sh` & `lib/tui.sh`)**

## **3.0 Strict-Mode Policy (`set -uo pipefail`)**

`install.sh` intentionally runs under `set -uo pipefail` **without `-e`**:

* Check-first probes (`*_check` functions, `grep`, `systemctl is-active`, `docker inspect`) return non-zero normally as predicates rather than errors.
* Interactive mutating steps are wrapped in `run_with_retry`, which catches non-zero exits and lets the user fix typos or retry in place.
* Per-block failures increment `COUNT_WARN`/`COUNT_ERR` and report a final summary without aborting independent downstream modules. Critical commands inside `*_apply` handle errors explicitly (`|| return 1`).

## **3.1 Safe `.env` Loader & Multi-File Secret Resolution (`load_env_file`, `resolve_existing_or_generate_secret`)**

To prevent injection attacks and syntax failures, environment files must never be blindly sourced via `source` or `eval`.

* Parse line-by-line using Bash regex matching `^[A-Za-z_][A-Za-z0-9_]*=`.  
* Strip leading/trailing whitespace, inline `#` comments, and enclosing single or double quotes. In double-quoted values, `set_env_var` escapes `\` → `\\` and `"` → `\"` and `_parse_env_value` (plus `run-backup.sh`'s embedded parser) unescapes `\"`/`\\` cleanly so JSON values with spaces and quotes (e.g., `GDRIVE_RCLONE_TOKEN`) round-trip without truncation; single-quoted values remain literal.  
* Docker Compose `$`-safe rendering (`lib/compose.sh` `render_env_file`, `set_compose_env_var`, and `load_compose_env_var`): Values containing `$`, whitespace, `#`, quotes, or backslashes are single-quoted (treated strictly literally with zero `$` interpolation by Docker Compose v2), or double-quoted with `\\`, `\"`, and `$$` escaping when the value itself contains a literal `'`; `load_compose_env_var` unescapes Compose `$$` back to `$` so cross-service secret resolution round-trips intact.
* Export key-value pairs into the shell environment only if the variable is not already defined in the caller shell. `install.sh` invokes `ensure_env_file` and `load_env_file` immediately after sourcing `lib/common.sh` (before sourcing `lib/cleanup.sh`, `lib/compose.sh`, and `phases/*`), and `lib/cleanup.sh` resolves archive/inline retention defaults lazily inside functions — enforcing strict precedence: **caller env > `/srv/infra/.env` > module defaults**.
* Auto-provisioning logic: On initial execution, if `/srv/infra/.env` does not exist, atomically copy `.env.example` via `mktemp` (`chmod 600`) to `/srv/infra/.env`, dynamically replacing every `CHANGE_ME_*` string with high-entropy cryptographic strings generated via `openssl rand -hex 24` (with an atomic `chmod 600` canonical fallback template if `.env.example` is absent). On subsequent executions, scan for keys present in `.env.example` that are missing from `/srv/infra/.env` and append them idempotently without overwriting configured secrets.
* Multi-file secret fallback (`resolve_existing_or_generate_secret <var> <env1> [env2 ...]`): Resolves shared secrets in strict priority order — caller/master env → producer service `.env` (e.g., `/srv/data/postgres/.env`, `/srv/data/redis/.env`) → consumer service `.env` → fresh 48-hex secret — and each service syncs its resolved passwords into its scoped `.env` via `set_compose_env_var` to prevent cross-service credential drift.

## **3.2 Unified Prompt / Override Helper (`prompt_yn_or_env`, `prompt_value_or_env`, `prompt_secret_or_env`)**

* Inspect the target variable by name using Bash indirect expansion `${!VAR_NAME}`.  
* Values `yes|true|1` return `0` (affirmative) automatically without user interaction.  
* Values `no|false|0` return `1` (negative) automatically without user interaction.  
* When set to `ask` or left empty:  
  * In non-interactive environments (e.g., CI, pipelines, or `--non-interactive`), return default (`N` / fallback value).  
  * In interactive TTY sessions, trigger an interactive `read -r` (or `read -rs` for `prompt_secret_or_env`) prompt showing defaults.
* Shared Tailscale CGNAT helpers (`is_valid_tailscale_cgnat_ip` / `resolve_tailscale_ip`): Validate IPs strictly against RFC 6598 `100.64.0.0/10` (with octet bounds `<= 255`) for Pi-hole (`:53`) and optional Prometheus (`:9090`) bindings.

## **3.3 Timezone Resolver (`resolve_vps_timezone`)**

* Resolve `VPS_TIMEZONE` from caller env / pre-loaded `/srv/infra/.env` (`load_env_file`).  
* If empty, detect system state using `timedatectl show -p Timezone --value 2>/dev/null` or verify `/etc/timezone` / `/etc/localtime`.  
* If detection fails entirely, fall back safely to `UTC`.  
* Export the resulting identifier, persist it back to `/srv/infra/.env`, and propagate `export VPS_TIMEZONE="$resolved_tz"` into the caller shell of `run_block_timezone_ntp` (rather than losing it in a command-substitution subshell).

## **3.4 Memory & Swap Math Helper (`calc_memswap_limit`)**

* Accepts two human-readable arguments: base memory cap (`mem_limit`, e.g., `256m`, `4g`) and swap cushion (`swap_add`, e.g., `512m`, `2g`).  
* Normalizes strings into integers representing MiB (`1g` \-\> `1024`, `256m` \-\> `256`).  
* Computes `memswap_limit = mem_mib + swap_add_mib`.  
* Returns formatted unit string (e.g., `1280m` or `6144m`) for standard `docker-compose.yml` injection.

## **3.5 Interactive Retry-on-Failure Helper (`run_with_retry`)**

* Wraps interactive prompts and mutating apply steps across the installer (`run_check_or_prompt`, `run_check_or_prompt_env`, SSH admin username & GitHub key import/overwrite in `07_ssh.sh`, Prometheus `remote_write` URL validation in `04_prometheus_observability.sh`, and Phase 6 Agents CLI installers in `01_agents_cli.sh`).  
* When an action exits non-zero (e.g., misspelled GitHub username, invalid URL/username, transient network or `apt` error):  
  * In **interactive** mode (`is_interactive` and `DRY_RUN != 1`), prompts `"<label> failed. Retry? [y/N]: "` and re-runs the step in-place if confirmed.  
  * In **`--non-interactive`**, **`--dry-run`**, on EOF, or when declined (`N`), returns non-zero without looping so the installer still degrades gracefully (`[WARN]` and continues).

## **3.6 Interactive Reconfiguration & Safe Cleanup (`lib/cleanup.sh`)**

* In interactive mode, already-configured modules report `[OK]` and prompt `[y/N]` via `prompt_reconfigure` (default `N`, never prompting in `--non-interactive` or `--dry-run`). Confirmed reconfigurations run with `VPS_RECONFIGURING=1`.
* Before modifying config files, `archive_config_file` saves timestamped copies under `/srv/infra/.reconfig-archives/<component>/` (`chmod 700`, keeping `VPS_RECONFIG_KEEP_ARCHIVES=3` per filename prefix including `.env`) or inline `.bak.*` (keeping `VPS_KEEP_INLINE_BACKUPS=1`, e.g., `sshd_config.d`), keeping live drop-in directories (`/etc/apt/apt.conf.d`, `/etc/fail2ban/jail.d`, `/etc/systemd/system`, `/srv/traefik/dynamic`) clean.
* After validation succeeds, `prune_old_archives`, `safe_remove_file`, and `cleanup_post_reconfigure_summary` prune obsolete config/secret artifacts while strictly protecting persistent data (`pgdata`, Redis AOF, Pi-hole, Prometheus TSDB, OpenBot workspace, `acme.json`, `/srv/infra/.env`).

## **3.7 Persistent `config` CLI & Self-Update (`lib/self_install.sh`, `bootstrap.sh`)**

* `bootstrap.sh` (`curl -fsSL https://raw.githubusercontent.com/luc457x/VPS-Onboard/master/bootstrap.sh | sudo bash`) unpacks the repository into a `trap`-cleaned `mktemp -d` directory, runs `install.sh --install-cli`, cleans up the temp directory, and launches `config` on `/dev/tty` without leaving `/tmp/vps-onboard` artifacts on disk.
* `self_install_cli` stages only runtime files (`install.sh`, `.env.example`, `lib/`, `phases/`, `VERSION`) into `/usr/local/lib/vps-onboard/` (`bash -n` validated prior to atomic directory swap) and installs `/usr/local/bin/config` (with symlink `/usr/local/bin/vps-onboard` → `config`), refusing to overwrite an unrelated non-VPS-Onboard `config` binary.
* `config --update` (and the interactive menu's **Update `config` CLI** action) downloads the latest `master` tarball into a cleaned `mktemp -d`, validates syntax with `bash -n`, atomically swaps `/usr/local/lib/vps-onboard/`, and refreshes `/usr/local/bin/config`.
* Interactive root runs (`install.sh` without `--dry-run` or `--non-interactive`) auto-sync `/usr/local/lib/vps-onboard/` and `/usr/local/bin/config` unless `VPS_NO_SELF_INSTALL=1`.

## **3.8 Zero-Dependency ANSI TUI (`lib/tui.sh`)**

* Pure Bash ANSI menu and status chrome (zero external binary dependencies; plain-ASCII fallback on `NO_COLOR=1`, `TERM=dumb`, or non-TTY pipes; non-TTY log tokens `[OK]`/`[SKIP]`/`[RUN]`/`[WARN]`/`[ERR]` preserved unchanged for automation/tests).
* Bare `config` on an interactive TTY displays a host status header (OS, hostname, Tailscale IP, `.env` path, CLI version, Dry-Run badge) and opens the interactive menu with **1. Run Full Installation** pre-selected, alongside **2. Run by Phase** (Phases 1–6), **3. Run Individual Block** (Phase → Module drill-down), **4. Dry-Run / Inspect Mode** toggle, **5. Update `config` CLI** (runs `self_update_cli` and reloads the menu), and **6. Exit**.
* Explicit mode flags (`--phase`, `--only`, `--dry-run`, `--non-interactive`, `--list`, `--update`, `--install-cli`, `--no-menu`) bypass the menu directly (`--menu` forces the menu in interactive mode).

# **4\. Detailed Specification by Phase & Module**

## **Phase 1: Base VPS Setup & Host Hardening (`phases/phase1/`)**

Phase 1 runs in the ordered sequence `01_apt_upgrade.sh` → `02_unattended_upgrades.sh` → `03_hostname.sh` → `04_timezone_ntp.sh` → `05_swap.sh` → `06_disk_layout.sh` → `07_ssh.sh` → `08_network_firewall.sh` → `09_fail2ban.sh`.

### **1\. `01_apt_upgrade.sh`**

* Evaluates `ENABLE_APT_UPGRADE` (`yes | no | ask`). Runs `DEBIAN_FRONTEND=noninteractive apt-get update -qq` and `apt-get upgrade -y -qq` with `--force-confdef` / `--force-confold`.
* Records a stamp file (`/var/lib/apt/vps-onboard-upgraded`) and checks `apt-get -s upgrade` for idempotent `[OK]` re-runs.

### **2\. `02_unattended_upgrades.sh`**

* Evaluates `ENABLE_UNATTENDED_UPGRADES`. Installs `unattended-upgrades`, `apt-listchanges`, and `bsd-mailx`.  
* Configures `/etc/apt/apt.conf.d/52vps-onboard-security` targeting Debian 13 (Trixie):

```
Unattended-Upgrade::Origins-Pattern {
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
};
Unattended-Upgrade::Package-Blacklist {};
Unattended-Upgrade::AutoFixInterruptedDpkg "true";
Unattended-Upgrade::MinimalSteps "true";
Unattended-Upgrade::InstallOnShutdown "false";
Unattended-Upgrade::Automatic-Reboot "${UNATTENDED_AUTO_REBOOT}";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
```

* Validates setup and ensures timer activation: `systemctl enable --now unattended-upgrades.service`.

### **3\. `03_hostname.sh`**

* Evaluates `ENABLE_HOSTNAME` (`yes | no | ask`). Displays current hostname and prompts interactively for `VPS_HOSTNAME` if empty (with `run_with_retry` validation against RFC 1123); in `--non-interactive` mode, logs an error and returns non-zero if `ENABLE_HOSTNAME=yes` and `VPS_HOSTNAME` is empty.  
* Applies hostname via `hostnamectl set-hostname "${VPS_HOSTNAME}"` (falling back to `/etc/hostname` + `hostname` inside non-systemd containers) before Tailscale connects.  
* Idempotently checks and updates or appends the `127.0.1.1 ${VPS_HOSTNAME}` mapping in `/etc/hosts` using exact whitespace-delimited `awk` token matching (so `vps` does not false-match `vps-prod` and FQDN dots are not regex wildcards) and persists `VPS_HOSTNAME` to `/srv/infra/.env` (`chmod 600`).

### **4\. `04_timezone_ntp.sh`**

* Invokes `resolve_vps_timezone` and exports `VPS_TIMEZONE` into the module shell; validates timezone identifiers via `_timezone_is_valid_name` (rejecting leading `/` and `..` path traversal).  
* `timezone_ntp_check` canonicalizes both active zone / `/etc/localtime` and `/usr/share/zoneinfo/${VPS_TIMEZONE}` via `readlink -f`, handling symlink aliases (e.g., `UTC` ↔ `Etc/UTC`) idempotently.  
* Executes `timedatectl set-timezone "${VPS_TIMEZONE}"`, falling back to `ln -snf /usr/share/zoneinfo/${VPS_TIMEZONE} /etc/localtime` and `/etc/timezone` inside non-systemd containers, and ensures NTP synchronization via `systemctl enable --now systemd-timesyncd`.

### **5\. `05_swap.sh` & 6\. `06_disk_layout.sh` (Swap & Disk Allocation)**

* **Swap (`05_swap.sh`, `SWAP_MODE`):** Supports `full` (`1× RAM` = `8,192 MiB` / `8 GB` on an 8 GB VPS, **recommended default**), `half` (`4 GB`), `quarter` (`2 GB`), `skip`, or `ask`. Configures `/swapfile` (`chmod 600`, persistent `/etc/fstab`) and `vm.swappiness=10`.
* **100 GB Disk Budget (`06_disk_layout.sh`, `LINUX_RESERVE_GB` & `OPENBOT_DISK_GB`):**
  * **Linux `/` Reserve (`LINUX_RESERVE_GB=45`):** Reserves `45 GB` on `/` for Debian 13, Docker images/layers, PostgreSQL + `pgvector`, Redis, Prometheus TSDB (`2 GB`), and root-only backup staging (`/srv/infra/backup/.staging`).
  * **Host Swap (`/swapfile`):** `8 GB` allocated in `05_swap.sh` prior to disk layout.
  * **OpenBot Isolated Loop Image (`OPENBOT_DISK_GB=auto`):** When set to `auto` (default), dynamically allocates the remaining space on `/` after `LINUX_RESERVE_GB` (and the already-allocated `8 GB` `/swapfile`) — yielding `~47 GB` on a 100 GB volume (`~40–42 GB` on a ~93–95 GiB formatted VPS) — into `/var/lib/openbot-images/openbot.img` (`ext4`, mounted at `/srv/openbot/workspace`). Setting an explicit integer (e.g., `OPENBOT_DISK_GB=40`) overrides auto-calculation. If remaining free space is below `LINUX_RESERVE_GB`, aborts safely rather than starving `/`.
  * **Interactive Reconfiguration:** Supports non-destructive ext4 growth (comparing exact image bytes to reject shrinking/equal sizes, verifying host free-space headroom, stopping `openbot` then `openbot-dind`, running `e2fsck -f -p` and `resize2fs`, and restarting containers in reverse order) or an explicit `REBUILD`-confirmed wipe & recreate.

### **7\. `07_ssh.sh` (Admin User \-\> SSH Keys \-\> Hardening \-\> Root Lock)**

The SSH block runs in the secure order **create login user \-\> add keys to that user \-\> disable passwords \-\> lock root**, so keys never need to land in `/root/.ssh/authorized_keys`:

* **7A. Admin user (`ENABLE_ADMIN_USER`, `ADMIN_USER`, default `deploy`):** Creates the non-root user in the `sudo` group, writes `/etc/sudoers.d/90-vps-onboard-${ADMIN_USER}` (`0440`, `visudo -cf` validated), and sets up `/home/${ADMIN_USER}/.ssh` (`0700`) with `authorized_keys` (`0600`, `chown -R`). By default, sudo requires a password (`ADMIN_SUDO_NOPASSWD=false`; prompted interactively or applied via `ADMIN_PASSWORD_HASH`) and the user is **not** added to the `docker` group (`ADMIN_DOCKER_GROUP=false`; use `sudo docker`, since `docker` group membership is root-equivalent on the host). Keys already present in `/root/.ssh/authorized_keys` (e.g., cloud-init) are carried over. In interactive mode the username is prompted (default `deploy`). Declining falls back to `${SUDO_USER:-root}` as the key target.  
* **7B. SSH key import:** Imports GitHub public keys (`GITHUB_USER`, or interactive prompt) **directly into the selected target user's `authorized_keys`** (no second "which local user" question once the admin user is selected). Existing keys can optionally be overwritten (with timestamped backup).  
* **7C. Key-only hardening (`ENABLE_SSH_HARDENING`, `SSH_PORT`):** Writes `00-bootstrap-hardening.conf` (`PasswordAuthentication no`, `PubkeyAuthentication yes`, and `Port ${SSH_PORT}` when non-22) with `chmod 644` (including on `$SSH_MAIN_CONF` when inserting `Include`), only if at least one valid key exists (anti-lockout guard); proactively opens `${SSH_PORT}/tcp` in active UFW before reloading `sshd`, validates with `sshd -t`, and verifies `sshd -T` reports key-only auth + target `port`.  
* **7D. Guarded root lock (`LOCK_ROOT_SSH`):** Only if a non-root user has at least one valid key (`ssh-rsa`, `ssh-ed25519`, `ecdsa-`...) **and** usable sudo access (`sudo` group or sudoers entry, plus a password set when `ADMIN_SUDO_NOPASSWD=false` or opt-in `NOPASSWD:ALL`). Writes `/etc/ssh/sshd_config.d/01-vps-onboard-root.conf` (`PermitRootLogin no`, sorting before provider drop-ins such as `50-cloud-init.conf`, migrating any legacy `99-vps-onboard-root.conf`), runs `sshd -t`, reloads sshd, and verifies `sshd -T` reports `permitrootlogin no` (reverting on failure). Also proactively opens any active `SSH_PORT/tcp` in UFW on SSH reconfiguration before reloading `sshd`. Without a verified non-root key or usable sudo access it refuses (`LOCK_ROOT_SSH=yes`) or skips/warns.
* Standalone: `--only admin-user` runs 7A \+ 7D only.
* Standalone `install-keys.sh` validates GitHub usernames against RFC-safe characters, validates fetched SSH public keys before modifying `authorized_keys`, creates mode `0600` backups, and writes `authorized_keys` atomically via `mktemp` (`chmod 600`).

### **8\. `08_network_firewall.sh`**

* Installs Tailscale from its official signed Debian APT repository (`/usr/share/keyrings/tailscale-archive-keyring.gpg` + DEB822 `/etc/apt/sources.list.d/tailscale.sources` with `Signed-By`, no `curl | sh`), connects Tailscale (using the hostname already configured in `03_hostname.sh`), disables Tailscale subnet SNAT (`tailscale set --snat-subnet-routes=false`, controlled by `TAILSCALE_DISABLE_SNAT=true`) so Docker/Traefik see real Tailscale client IPs instead of `172.x.0.1`, optionally enables Tailscale DNS, and configures/verifies UFW allow-list rules across all detected `SSH_PORT` values.

### **9\. `09_fail2ban.sh`**

* Evaluates `ENABLE_FAIL2BAN`. Installs `fail2ban` and `python3-systemd` (for `backend = systemd` on Debian 13).  
* Configures `/etc/fail2ban/jail.d/sshd.local`:

```
[sshd]
enabled = true
mode = normal
port = 22
backend = systemd
maxretry = 5
findtime = 10m
bantime = 1h
ignoreip = 127.0.0.1/8 ::1 100.64.0.0/10
```

* Verifies syntax via `fail2ban-client -t` and active `SSH_PORT` parity in `fail2ban_check`, archives previous `sshd.local` to `/srv/infra/.reconfig-archives/fail2ban/` (never leaving `.bak.*` inside `/etc/fail2ban/jail.d/`), and enables/reloads cleanly via `service_reload_or_restart fail2ban`.

## **Phase 2 Refinements (`phases/phase2/03_traefik_hardening.sh` & `04_dns_records.sh`)**

* Non-destructive policy: Scans `/srv/traefik/conf/traefik.yml`. If marked external or pre-configured, existing entrypoints and TLS resolvers remain untouched. Archives managed `traefik.yml` and `docker-compose.yml` under `/srv/infra/.reconfig-archives/traefik/` (`chmod 700`) prior to updates (avoiding raw `.bak` clutter in `/srv/traefik/`), and creates initial `/srv/traefik/.env` atomically with `mktemp` (`chmod 600`) before writing API tokens.  
* Deploys dynamic middleware `/srv/traefik/dynamic/middlewares.yml`:  
  * `tailscale-only@file`: Uses `ipAllowList` with `sourceRange: ["100.64.0.0/10", "fd7a:115c:a1e0::/48", "127.0.0.1/32", "::1/128"]`. Blocks non-Tailscale IPv4 and IPv6 traffic at the reverse-proxy boundary while allowing Tailscale MagicDNS IPv6 (`AAAA`) clients.  
  * `sec-headers@file`: Enforces `HSTS`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, and `referrerPolicy: "strict-origin-when-cross-origin"`.  
  * `tailscale-only-tcp@file`: TCP `ipAllowList` (`100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `127.0.0.1/32`, `::1/128`) guarding the Traefik PostgreSQL TCP entrypoint.  
* Domain & ACME Challenge Support (`TRAEFIK_DOMAIN_MODE`, `TRAEFIK_ACME_MODE`, `TRAEFIK_DNS_PROVIDER`, `TRAEFIK_CERT_RESOLVER`):  
  * `tailscale` *(default / recommended, zero API tokens)*: Uses the node's Tailscale MagicDNS FQDN (`*.ts.net`) with Traefik's built-in `tailscale` cert resolver (`TRAEFIK_CERT_RESOLVER=tailscale`).  
  * `dns01`: Supports **Hostinger** (`HOSTINGER_API_TOKEN`) and **Cloudflare** (`CF_DNS_API_TOKEN`) DNS-01 providers, enabling Let's Encrypt wildcards and valid certificates on VPN-only endpoints without public port 80 exposure.  
  * `http01`: Standard automated Let's Encrypt challenge on ports 80/443.  
* Split-Horizon Apex Redirect (`TRAEFIK_APEX_EXTERNAL_REDIRECT_URL`): When configured alongside a custom `BASE_DOMAIN`, generates `/srv/traefik/dynamic/apex-redirect.yml` with `apex-vpn` (priority `200`, `ClientIP` `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `127.0.0.1/32`, `::1/128`) redirecting `https://<BASE_DOMAIN>` to `https://<TRAEFIK_DASHBOARD_DOMAIN>/dashboard/#/http/services` (`noop@internal`) and `apex-public` (priority `100`) redirecting external visitors to `TRAEFIK_APEX_EXTERNAL_REDIRECT_URL`, paired with Pi-hole `FTLCONF_dns_hosts` so Tailscale clients resolve apex `BASE_DOMAIN` to `${TAILSCALE_IP}`.  
* Tailscale-Only PostgreSQL TCP Routing (`TRAEFIK_EXPOSE_POSTGRES_TCP=true`): Adds Traefik TCP entrypoint `postgres` (`:5432` bound strictly to `${TAILSCALE_IP}:5432:5432`, never `0.0.0.0:5432`) and `/srv/traefik/dynamic/postgres-tcp.yml` forwarding `HostSNI(\`*\`)` -> `postgres:5432` behind `tailscale-only-tcp@file`, while keeping the `postgres` container strictly on `internal-net` with zero published ports.  
* Automatic Tailscale DNS A Records (`04_dns_records.sh`, `--only dns-records` / `ENABLE_DNS_AUTO_RECORDS`): Idempotently upserts Tailscale CGNAT `A` records (`traefik`, `pihole`, `windmill`, `prometheus`, `postgres`) via the Hostinger or Cloudflare API and tracks state via `.dns-records-synced`.  
* Non-Root Traefik Execution & Scoped `tailscaled.sock` Access: Managed `/srv/traefik/docker-compose.yml` runs `traefik` under `user: "${TRAEFIK_UID}:${TRAEFIK_GID}"` (default `65532:65532`) with `cap_drop: [ALL]`, `security_opt: [no-new-privileges:true]`, and `sysctls: [net.ipv4.ip_unprivileged_port_start=80]`, with `acme/` and `acme.json` (`chmod 600`) owned by `65532:65532`. In `tailscale` mode, configures `/etc/systemd/system/tailscaled.service.d/10-vps-onboard-cert-uid.conf` (`TS_PERMIT_CERT_UID=65532`) so `tailscaled.sock` permits TLS certificate retrieval only rather than UID-0 LocalAPI access.
* Read-Only Docker Socket Proxy (`traefik-socket-proxy`): Managed `/srv/traefik/docker-compose.yml` isolates `/var/run/docker.sock:ro` behind `tecnativa/docker-socket-proxy:v0.5.0` (`read_only: true`, `no-new-privileges:true`, `POST=0`, `EXEC=0`, `SECRETS=0`, allowing only read-only `CONTAINERS`, `NETWORKS`, `EVENTS`, `INFO`, `PING`, `VERSION`) on a dedicated `internal: true` network (`socket-proxy-net`). Traefik never mounts `docker.sock` and connects via `providers.docker.endpoint: "tcp://traefik-socket-proxy:2375"`. Running `--only traefik-hardening` automatically migrates existing VPS-Onboard-managed Traefik stacks to the socket proxy, non-root `65532:65532`, and `TS_PERMIT_CERT_UID`.
* Internal Metrics Entrypoint: New Traefik scaffolds expose `metrics.prometheus` on internal entrypoint `:8082` (with `addEntryPointsLabels: true`, `addRoutersLabels: true`, `addServicesLabels: true`) and attach to `internal-net` (zero public port `8082` exposure) for scraping by Prometheus.
* Source IP Preservation (`NoSNAT=true`, `userland-proxy: false`, IPv4 `:80`/`:443`): Prevents `tailscale-only@file` from returning HTTP `403 Forbidden` due to Docker bridge gateway NAT (`172.x.0.1`). `01_docker.sh` configures `"userland-proxy": false` alongside `"log-driver": "local"` in `/etc/docker/daemon.json` (stopping `docker-proxy` from translating MagicDNS IPv6 `fd7a:115c:a1e0::/48` traffic to IPv4 bridge gateway addresses on IPv4-only `traefik-net`), `02_traefik.sh` binds ports `"0.0.0.0:80:80"` and `"0.0.0.0:443:443"` explicitly to IPv4, and `08_network_firewall.sh`/`02_traefik.sh`/`03_traefik_hardening.sh` enforce `tailscale set --snat-subnet-routes=false` (`NoSNAT: true` when `TAILSCALE_DISABLE_SNAT=true`) so `ts-postrouting` does not masquerade `100.64.0.0/10` source IPs before they reach Traefik.
* Tailscale-Gated Routing & Entrypoints: When `TRAEFIK_DASHBOARD_DOMAIN` is non-empty, `/srv/traefik/docker-compose.yml` registers `traefik-dashboard` (`Host(\`${TRAEFIK_DASHBOARD_DOMAIN}\`)` -> `api@internal`) protected by `tailscale-only@file,sec-headers@file`. In `tailscale` MagicDNS mode (single `*.ts.net` hostname), Traefik serves Windmill on `:443` (`websecure`), Pi-hole on `${TAILSCALE_IP}:8443` (`pihole`), Traefik Dashboard on `${TAILSCALE_IP}:8444` (`traefik-ui`), and Prometheus on `${TAILSCALE_IP}:8445` (`prometheus`), each with valid native Tailscale HTTPS certificates.

## **Phase 3: Core Data & Infra Services (`phases/phase3/`)**

*(Portainer omitted).*

### **1\. `01_postgres_pgvector.sh` (`/srv/data/postgres`)**

* **100% `.env`-Driven & Network-Isolated:** Image (`POSTGRES_IMAGE`), memory/swap limits (`POSTGRES_MEM_LIMIT`, `POSTGRES_SWAP_ADD` via `calc_memswap_limit`, `cpus` unset), and PostgreSQL tuning parameters come exclusively from `/srv/infra/.env` (credentials -> `/srv/data/postgres/.env` `chmod 600`; tuning parameters -> `/srv/data/postgres/conf/postgresql.conf`). Bound strictly to `internal-net` with **zero `ports:`** bindings and **zero Traefik labels**.  
* **Automated Storage:** Persists `/srv/data/postgres/pgdata`. `postgres_check()` remains strictly read-only (archive pruning and stale temp cleanup happen only during mutating `postgres_apply()`).  
* **Tuned Configuration (`/srv/data/postgres/conf/postgresql.conf`):** Optimized for 8 GB shared architecture:  
  * `shared_buffers = 192MB` (`${POSTGRES_SHARED_BUFFERS}`)  
  * `effective_cache_size = 512MB` (`${POSTGRES_EFFECTIVE_CACHE_SIZE}`)  
  * `work_mem = 4MB` (`${POSTGRES_WORK_MEM}`)  
  * `maintenance_work_mem = 64MB` (`${POSTGRES_MAINTENANCE_WORK_MEM}`)  
  * `max_connections = 60` (`${POSTGRES_MAX_CONNECTIONS}`)  
  * `listen_addresses = '*'`  
* **Idempotent Database & Role Provisioning (`/srv/data/postgres/initdb/01-init-databases.sh` + live reconcile):**  
  * Provisions `WINDMILL_DB_NAME` owned by `WINDMILL_DB_USER`, plus Windmill internal roles (`windmill_user`, `windmill_admin WITH BYPASSRLS`) and schema/default privileges required by Windmill SQLx migrations & RLS.  
  * Provisions `APP_DB_NAME` (`openbot_memory`) owned by `APP_DB_USER` (`openbot_app`).  
  * Provisions read-only monitoring role `POSTGRES_EXPORTER_USER` (`GRANT pg_monitor TO ${POSTGRES_EXPORTER_USER};`).  
  * Uses `CREATE ROLE` / `ALTER ROLE ... LOGIN PASSWORD` (SQL-escaped) and re-applies live against a running `postgres` container (mirrored by consumer reconciliation in `01_windmill.sh`, `02_openbot.sh`, and `04_prometheus_observability.sh`) so credentials stay synchronized.  
  * Executes `CREATE EXTENSION IF NOT EXISTS vector;` across both application databases (`pgcrypto`, `uuid-ossp`, `pg_trgm` also enabled on `${WINDMILL_DB_NAME}`).

### **2\. `02_redis.sh` (`/srv/data/redis`)**

* Image: `redis:7.4.12-alpine` (`${REDIS_IMAGE}`).  
* Network Isolation: Bound exclusively to `internal-net`. Zero published host ports.  
* Memory Guards: Limits set to `mem_limit: 382m`, `memswap_limit: 510m`. Command sets runtime limits and AOF persistence: `--requirepass ${REDIS_PASSWORD} --maxmemory 256mb --maxmemory-policy allkeys-lru --appendonly yes`.  
* Storage: Persistent AOF volume mapped to `/srv/data/redis/data`.

### **3\. `03_pihole.sh` (`/srv/infra/pihole`)**

* IP Guard: Executes `tailscale ip -4` dynamically. Verifies the retrieved IP matches RFC 6598 CGNAT pattern `^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.`. If unverified or missing, halts with diagnostic error; never binds DNS to `0.0.0.0`.  
* Port Binding: Binds strictly to `${TAILSCALE_IP}:53:53/tcp` and `${TAILSCALE_IP}:53:53/udp`.  
* Edge Ingress: Attached **only** to `traefik-net` (not `internal-net`); UI published via Traefik labels (`pihole` entrypoint `:8443` in Tailscale mode or `websecure` in custom mode) protected by `tailscale-only@file`, `sec-headers@file`, and `pihole-root-redirect@docker` (redirects `/` to `/admin/` so visiting the base URL never returns 404).  
* Upstream DNS & Hardening: Configures upstream resolvers to Cloudflare (`1.1.1.1`) and Quad9 (`9.9.9.9`) with Pi-hole v6 defaults (`FTLCONF_dns_listeningMode=ALL`, `FTLCONF_dns_dnssec=true`, `FTLCONF_dns_domainNeeded=true`, `FTLCONF_dns_bogusPriv=true`, `FTLCONF_dns_rateLimit_count=2000`, `FTLCONF_dns_rateLimit_interval=60`) plus automatic Tailscale MagicDNS reverse forwarding (`FTLCONF_dns_revServers=true,100.64.0.0/10,100.100.100.100[,<tailnet>.ts.net]`) so remote tailnet clients resolve by hostname for per-device Groups.

### **4\. `04_prometheus_observability.sh` (`/srv/infra/prometheus`)**

* **Split-Retention Architecture:** Deploys lean Prometheus + 4 exporters (`node_exporter`, `cadvisor`, `postgres_exporter`, `redis_exporter`) on the VPS with short local TSDB retention (`PROMETHEUS_RETENTION_TIME=3d`, `PROMETHEUS_RETENTION_SIZE=2GB`, `--storage.tsdb.wal-compression`) and `60s` scrape interval (`15s` timeout). Grafana is **not** deployed on the VPS; long-term retention (`30d–180d+`) and dashboards run on the user's local PC via `remote_write` over Tailscale.
* **Missing `.env` Receiver Variable Prompt Fallback:**
  * Evaluates `PROMETHEUS_REMOTE_WRITE_ENABLED`.
  * If enabled and `PROMETHEUS_REMOTE_WRITE_URL` is undeclared or empty in `/srv/infra/.env`:
    * In interactive mode (`is_interactive`), prompts the user for the local PC receiver URL (and optional Basic Auth username/password) and persists them to `/srv/infra/.env` (`chmod 600`); `remote_write_password` is written atomically via `mktemp` (`chmod 600`, `chown 65534:65534`) before moving into place.
    * In `--non-interactive`, `--dry-run`, or if left blank, safely skips `remote_write` without failing or hanging stdin.
  * Neither `pihole_apply` nor `prometheus_apply` directly mutates `COUNT_ERR`, so successful interactive retries via `run_with_retry` exit `0` (hard security aborts use `mark_apply_hard_error`).
* **Strict Security & Resource Constraints:**
  * Exporters (`node_exporter`, `cadvisor` with `--housekeeping_interval=60s` and narrowed `/var/run/docker.sock:/var/run/docker.sock:ro` mount instead of `/var/run`, `postgres_exporter` using read-only `pg_monitor` role, `redis_exporter`) attach **only** to `internal-net` with zero `ports:` bindings, zero Traefik labels, and `security_opt: [no-new-privileges:true]` across all 5 services.
  * Prometheus attaches to `internal-net`, optionally binds `${TAILSCALE_IP}:9090:9090` only when `PROMETHEUS_BIND_TAILSCALE_PORT=true` AND `TAILSCALE_IP` passes RFC 6598 `100.64.0.0/10` validation (aborts rather than binding `0.0.0.0:9090`), and when `PROMETHEUS_EXPOSE_TRAEFIK=true` (default) also joins `traefik-net` to expose the Prometheus UI on `${PROMETHEUS_TRAEFIK_ENTRYPOINT}` (`:8445` in Tailscale mode or `websecure` in custom mode) behind `tailscale-only@file,sec-headers@file`.
  * Every container defines explicit `mem_limit`, `memswap_limit` (`mem_limit + swap_add`), and `TZ=${VPS_TIMEZONE}`, with **no `cpus` cap**.

## **Phase 4: Application & AI Stack (`phases/phase4/`)**

### **1\. `01_windmill.sh` (`/srv/windmill`)**

* Architecture: Deploys Windmill Server, 2 Windmill Workers (`NUM_WORKERS=2`, `2048m` RAM + `1024m` swap), and optional language server `windmill_lsp` (`WINDMILL_ENABLE_LSP=false` by default).  
* Internal Database Routing & Live Reconcile: Connects directly via internal Docker network (`postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable`) and reconciles `WINDMILL_DB_USER`, `windmill_user`, `windmill_admin` (`BYPASSRLS`), database ownership, and extensions on the running `postgres` container before `compose up`.  
* Ingress Control: Traefik routes administrative UI to `${WINDMILL_DOMAIN}` governed by `tailscale-only@file`. If `WINDMILL_PUBLIC_WEBHOOKS=true`, generates isolated route for `/api/w/*/jobs/run/*` bypassing IP restriction for webhook consumers while leaving UI secured.

### **2\. `02_openbot.sh` (`/srv/openbot`)**

* Downloads the official `nightly-labs/openbot` seccomp profile (`OPENBOT_SECCOMP_URL`) into `/srv/openbot/seccomp.json` and enforces `security_opt` (`seccomp=/srv/openbot/seccomp.json`, `no-new-privileges:true`), `shm_size: 1g`, and `stop_grace_period: 60s`. Upstream OpenBot has no inbound HTTP web UI (connects outbound via WebRTC to `openbot.run/app`), so `OPENBOT_EXPOSE_TRAEFIK` defaults to `false`.
* Mounts `/srv/openbot/workspace/data:/data` (owned by `UID:GID 1000:1000` for the non-root container) and `/srv/openbot/workspace:/workspace`, so all OpenBot data and workspaces sit inside the dedicated Phase 1 `openbot.img` loop disk under a single hard disk ceiling. When Phase 6 Google Drive mount is active and `GDRIVE_BIND_OPENBOT=true`, also binds `${GDRIVE_MOUNT_PATH}:/workspace/gdrive:rslave` into the `openbot` service.  
* **Optional Operational Docker-in-Docker Sidecar (`OPENBOT_ENABLE_DIND=ask`, default `false`):** Interactive installs (and reconfigurations) prompt `[y/N]` (default `false`; unattended `--non-interactive` resolves `ask` → `false`) to keep `privileged: true` DinD off unless nested container builds are needed. When enabled (`yes`/`true`), deploys a dedicated `openbot_dind` sidecar (`docker:29.10.2-dind`, `privileged: true`) on a private bridge network (`openbot-dind-net`) with mutual TLS (`DOCKER_TLS_VERIFY=1`, `DOCKER_HOST=tcp://openbot-dind:2376`, `DOCKER_CERT_PATH=/certs/client`), its daemon state stored under `/srv/openbot/workspace/.dind/docker` (mode `700`, inside the `openbot.img` loop disk), while mTLS certs and static Docker CLI + Compose plugins live outside `/workspace` under root-owned `/srv/openbot/dind/{certs,cli}` (mounted read-only into `openbot` at `/certs/client`, `/opt/docker-cli`, and `/usr/local/libexec/docker/cli-plugins`, with `/data/.local/bin/docker` symlinked) and `/workspace/.dind` shadowed inside `openbot` via a read-only `mode=0000` `tmpfs` mount. `host.docker.internal:host-gateway` provides explicit host/Tailscale reachability. OpenBot **never** mounts the host `/var/run/docker.sock`, keeping host containers (`postgres`, `redis`, `traefik`, `windmill`, `pihole`, `prometheus`) out of OpenBot's Docker namespace for operational isolation (note: because `openbot_dind` runs `privileged: true`, DinD provides operational namespace isolation rather than a kernel security boundary against an adversarial agent).  
* Server Import (`ENABLE_OPENBOT_IMPORT`, `OPENBOT_IMPORT_SOURCE`): Optionally stages and imports an existing OpenBot server archive/folder (local path, HTTP(S) URL, or `curl` command) with strict tar/zip/directory path & symlink validation (`filter="data"`, `realpath` containment), `curl` `@file`/cookie-file rejection, and atomic `0600` pre-import backups of existing `/data`.  
* Resource Governance:  
  * **`openbot`:** Capped at `mem_limit: 4g` (4 GB max RAM) and `memswap_limit: 6g` (`6144m`, `4g` RAM \+ `2g` max swap cushion). Uncapped CPU by default (`OPENBOT_CPUS` empty).  
  * **`openbot_dind`:** Capped at `mem_limit: 2g` (`OPENBOT_DIND_MEM_LIMIT`) and `memswap_limit: 3g` (`3072m`, `OPENBOT_DIND_MEMSWAP_LIMIT`), uncapped CPU by default (`OPENBOT_DIND_CPUS` empty).
* Inter-service Integration & Live DB Reconcile: Connects over `internal-net` to PostgreSQL (`${APP_DB_NAME}`) and Redis (`/1`). Reconciles `APP_DB_USER`, password, `APP_DB_NAME` ownership, and `vector` extension on the running `postgres` container before `compose up`.  
* Post-start Authentication: Offers to run `docker exec -it openbot openbot login` interactively (or prints the command in non-interactive runs).

## **Phase 6: Optional Interactive Agents CLI & Google Drive Mount (`phases/phase6/`)**

Executed as the **final step** of `install.sh` (after Phase 5 backups) so host hardening, Docker, data services, and backups are already in place before optional interactive developer tooling is offered:

### **1\. `01_agents_cli.sh`**

* **Pure Automated Install Auto-Skip:**
  * Running `install.sh --non-interactive` automatically skips Phase 6 without prompting or hanging (defaults `ENABLE_AGENTS_CLI=ask`, `INSTALL_CLI_*=ask`, and `ENABLE_GDRIVE_MOUNT=ask` to `No`).
  * Passing `--skip-agents-cli` unconditionally skips `01_agents_cli.sh` even if `ENABLE_AGENTS_CLI=yes` in `/srv/infra/.env` (ensuring pure automated/headless installs never block on interactive CLI installers; `--only gdrive` remains directly runnable).
  * Setting `ENABLE_AGENTS_CLI=no` in `/srv/infra/.env` disables `01_agents_cli.sh` persistently (`ENABLE_GDRIVE_MOUNT=no` disables `02_gdrive_mount.sh`).
* **Top-Level Interactive Opt-In:**
  * Evaluates `ENABLE_AGENTS_CLI`. When `ask` in an interactive session, prompts: `"Do you want to install optional Agents CLI & developer tools (Agy, Codex, Claude Code, herdr, tokless)?" [y/N]`. Declining skips all 5 tools immediately.
* **Per-Tool Interactive Install or Skip (Check-First & Idempotent):**
  * When opted in, iterates through each tool individually — checking first whether its binary is already installed for the target user (`[OK]` and skip if present), otherwise prompting `[y/N]` (or honoring `INSTALL_CLI_*=yes|no|ask`) and running the `.env`-configurable installer interactively:
    1. **Agy** (`INSTALL_CLI_AGY`, binary `agy`, default `CLI_AGY_INSTALL_CMD="curl -fsSL https://antigravity.google/cli/install.sh | bash"`).
    2. **Codex** (`INSTALL_CLI_CODEX`, binary `codex`, default `CLI_CODEX_INSTALL_CMD="npm install -g @openai/codex@latest"` — ensures `node`/`npm` prerequisite is present only if Codex is selected).
    3. **Claude Code** (`INSTALL_CLI_CLAUDE`, binary `claude`, default `CLI_CLAUDE_INSTALL_CMD="curl -fsSL https://claude.ai/install.sh | bash"`).
    4. **herdr** (`INSTALL_CLI_HERDR`, binary `herdr`, default `CLI_HERDR_INSTALL_CMD="curl -fsSL https://herdr.dev/install.sh | sh"`).
    5. **tokless** (`INSTALL_CLI_TOKLESS`, binary `tokless`, default `CLI_TOKLESS_INSTALL_CMD="curl -fsSL https://raw.githubusercontent.com/HoangP8/tokless/main/scripts/install.sh | bash"`).
* **Target User & `PATH` Hygiene:**
  * User-scoped CLIs (`agy`, `claude`, `herdr`, `tokless`) install under the provisioned non-root `ADMIN_USER` (e.g., `deploy` if it exists, otherwise `root`) with `$HOME/.local/bin` idempotently ensured on `PATH` in `~/.bashrc` and `~/.profile`, and `curl` + `ca-certificates` verified upfront when needed.
  * When interactive on a real TTY, user-scoped commands run under `su -P - <user>` (pseudo-terminal allocation) so the target user owns `/dev/tty` for post-install interactive pickers such as `tokless`. If a binary installs successfully but its post-install configurator exits non-zero, `01_agents_cli.sh` preserves the installed binary and offers to launch `<bin>` directly (or prints `tokless doctor` guidance) instead of falsely reporting a download failure.
  * Selectable standalone via `--phase 6` or `--only agents-cli` (aliases: `cli`, `agents`).

### **2\. `02_gdrive_mount.sh`**

* Evaluates `ENABLE_GDRIVE_MOUNT` (`yes | no | ask`). Installs `rclone` and `fuse3`, pre-saves `[${GDRIVE_REMOTE_NAME}]` (`client_id`, masked `client_secret`) to `rclone.conf` (via `tempfile.NamedTemporaryFile` `0600` atomic write **before** OAuth), and offers a clear 3-option headless authorization menu: `[1]` paste OAuth token (accepts raw JSON, `--->`/`<---` wrapped `rclone authorize` output, or base64-encoded JSON), `[2]` SSH tunnel + `rclone config reconnect` (never re-asking saved Client ID/Secret), or `[3]` advanced raw `rclone config` editing the pre-created remote.
* Deploys a persistent systemd service mounting `${GDRIVE_REMOTE_NAME}:${GDRIVE_REMOTE_FOLDER}` (default `.agents`) to `${GDRIVE_MOUNT_PATH}` (default `/srv/gdrive`) with `--umask 007` and bounded VFS caching (`GDRIVE_VFS_CACHE_MAX_SIZE=2G`, `GDRIVE_VFS_CACHE_MAX_AGE=24h`).
* When `GDRIVE_BIND_OPENBOT=true`, binds `${GDRIVE_MOUNT_PATH}:/workspace/gdrive:rslave` strictly inside the `openbot` service in `/srv/openbot/docker-compose.yml` and restarts the stack. Selectable standalone via `--phase 6 --only gdrive` (aliases: `rclone`, `drive`).

# **5\. Compose Stack Blueprints (Phase 3 & Phase 4\)**

## **5.1 PostgreSQL \+ `pgvector` (`/srv/data/postgres/docker-compose.yml`)**

```
services:
  postgres:
    image: ${POSTGRES_IMAGE}
    container_name: postgres
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      POSTGRES_USER: ${POSTGRES_SUPERUSER}
      POSTGRES_PASSWORD: ${POSTGRES_SUPERUSER_PASSWORD}
      WINDMILL_DB_NAME: ${WINDMILL_DB_NAME}
      WINDMILL_DB_USER: ${WINDMILL_DB_USER}
      WINDMILL_DB_PASSWORD: ${WINDMILL_DB_PASSWORD}
      APP_DB_NAME: ${APP_DB_NAME}
      APP_DB_USER: ${APP_DB_USER}
      APP_DB_PASSWORD: ${APP_DB_PASSWORD}
      POSTGRES_EXPORTER_USER: ${POSTGRES_EXPORTER_USER}
      POSTGRES_EXPORTER_PASSWORD: ${POSTGRES_EXPORTER_PASSWORD}
    command: ["postgres", "-c", "config_file=/etc/postgresql/postgresql.conf"]
    volumes:
      - ./pgdata:/var/lib/postgresql/data
      - ./conf/postgresql.conf:/etc/postgresql/postgresql.conf:ro
      - ./initdb:/docker-entrypoint-initdb.d:ro
    networks:
      - internal-net
    mem_limit: ${POSTGRES_MEM_LIMIT}
    memswap_limit: ${POSTGRES_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_SUPERUSER}"]
      interval: 15s
      timeout: 5s
      retries: 5

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.2 Redis (`/srv/data/redis/docker-compose.yml`)**

```
services:
  redis:
    image: ${REDIS_IMAGE}
    container_name: redis
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
    command: >
      redis-server
      --requirepass ${REDIS_PASSWORD}
      --maxmemory ${REDIS_MAXMEMORY}
      --maxmemory-policy ${REDIS_MAXMEMORY_POLICY}
      --appendonly yes
    volumes:
      - ./data:/data
    networks:
      - internal-net
    mem_limit: ${REDIS_MEM_LIMIT}
    memswap_limit: ${REDIS_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD", "redis-cli", "-a", "${REDIS_PASSWORD}", "ping"]
      interval: 15s
      timeout: 5s
      retries: 5

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.3 Pi-hole (`/srv/infra/pihole/docker-compose.yml`)**

```
services:
  pihole:
    image: ${PIHOLE_IMAGE}
    container_name: pihole
    restart: unless-stopped
    ports:
      - "${TAILSCALE_IP}:53:53/tcp"
      - "${TAILSCALE_IP}:53:53/udp"
    environment:
      TZ: ${VPS_TIMEZONE}
      FTLCONF_webserver_api_password: ${PIHOLE_WEBPASSWORD}
      FTLCONF_dns_upstreams: "${PIHOLE_UPSTREAM_DNS_1};${PIHOLE_UPSTREAM_DNS_2}"
      FTLCONF_dns_listeningMode: ALL
      FTLCONF_dns_dnssec: "${PIHOLE_DNSSEC}"
      FTLCONF_dns_domainNeeded: "${PIHOLE_DOMAIN_NEEDED}"
      FTLCONF_dns_bogusPriv: "${PIHOLE_BOGUS_PRIV}"
      FTLCONF_dns_rateLimit_count: "${PIHOLE_RATE_LIMIT_COUNT}"
      FTLCONF_dns_rateLimit_interval: "${PIHOLE_RATE_LIMIT_INTERVAL}"
      # Auto-derived Tailscale MagicDNS reverse forwarding (omitted if PIHOLE_REV_SERVERS=none):
      FTLCONF_dns_revServers: "${PIHOLE_REV_SERVERS}"
      # Optional (added when TRAEFIK_APEX_EXTERNAL_REDIRECT_URL is set on a custom BASE_DOMAIN):
      # FTLCONF_dns_hosts: "${TAILSCALE_IP} ${PIHOLE_APEX_SPLIT_HOST}"
    volumes:
      - ./etc-pihole:/etc/pihole
      - ./etc-dnsmasq.d:/etc/dnsmasq.d
    networks:
      - traefik-net
    mem_limit: ${PIHOLE_MEM_LIMIT}
    memswap_limit: ${PIHOLE_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.regex=^(https?://[^/]+)/?$"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.replacement=$${1}/admin/"
      - "traefik.http.middlewares.pihole-root-redirect.redirectregex.permanent=false"
      - "traefik.http.routers.pihole.rule=Host(`${PIHOLE_DOMAIN}`)"
      - "traefik.http.routers.pihole.entrypoints=${PIHOLE_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.pihole.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.pihole.middlewares=tailscale-only@file,sec-headers@file,pihole-root-redirect@docker"
      - "traefik.http.services.pihole.loadbalancer.server.port=80"

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
```

## **5.4 Windmill (`/srv/windmill/docker-compose.yml`)**

```yaml
services:
  windmill_server:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_server
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable
      BASE_URL: https://${WINDMILL_DOMAIN}
      WM_BASE_URL: https://${WINDMILL_DOMAIN}
      MODE: server
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${WINDMILL_SERVER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_SERVER_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:8000/api/version >/dev/null || wget -qO- http://127.0.0.1:8000/api/version >/dev/null"]
      interval: 15s
      timeout: 5s
      retries: 10
      start_period: 30s
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.windmill-admin.rule=Host(`${WINDMILL_DOMAIN}`)"
      - "traefik.http.routers.windmill-admin.entrypoints=websecure"
      - "traefik.http.routers.windmill-admin.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.windmill-admin.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.windmill.loadbalancer.server.port=8000"
      # Optional (added when WINDMILL_PUBLIC_WEBHOOKS=true):
      # - "traefik.http.routers.windmill-webhooks.rule=Host(`${WINDMILL_DOMAIN}`) && PathRegexp(`^/api/w/[^/]+/jobs/run/`)"
      # - "traefik.http.routers.windmill-webhooks.entrypoints=websecure"
      # - "traefik.http.routers.windmill-webhooks.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      # - "traefik.http.routers.windmill-webhooks.priority=100"
      # - "traefik.http.routers.windmill-webhooks.middlewares=sec-headers@file"
      # - "traefik.http.routers.windmill-webhooks.service=windmill"

  windmill_worker:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_worker
    restart: unless-stopped
    depends_on:
      windmill_server:
        condition: service_healthy
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable
      MODE: worker
      WORKER_GROUP: default
      NUM_WORKERS: ${WINDMILL_WORKERS}
    volumes:
      - ./worker_logs:/tmp/windmill/logs
    networks:
      - internal-net
    mem_limit: ${WINDMILL_WORKER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_WORKER_MEMSWAP_LIMIT}

  # Optional (included only when WINDMILL_ENABLE_LSP=true; false by default):
  # windmill_lsp:
  #   image: ${WINDMILL_LSP_IMAGE}
  #   container_name: windmill_lsp
  #   restart: unless-stopped
  #   environment:
  #     TZ: ${VPS_TIMEZONE}
  #   networks:
  #     - internal-net
  #   mem_limit: ${WINDMILL_LSP_MEM_LIMIT}
  #   memswap_limit: ${WINDMILL_LSP_MEMSWAP_LIMIT}

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.5 OpenBot (`/srv/openbot/docker-compose.yml`)**

*(Note: `openbot_dind`, `openbot-dind-net`, `depends_on`, `extra_hosts`, `/certs/client`, `/opt/docker-cli`, `/usr/local/libexec/docker/cli-plugins`, `tmpfs: /workspace/.dind`, and `DOCKER_*` env vars shown below are rendered only when `OPENBOT_ENABLE_DIND` is opted in (`true`/`yes`), which defaults to `false` under `OPENBOT_ENABLE_DIND=ask`. Optional `cpus:` is rendered only if `OPENBOT_CPUS`/`OPENBOT_DIND_CPUS` is set, and `traefik-net` + Traefik labels are rendered only when `OPENBOT_EXPOSE_TRAEFIK=true`.)*

```yaml
services:
  openbot:
    image: ${OPENBOT_IMAGE}
    container_name: openbot
    restart: unless-stopped
    security_opt:
      - seccomp=/srv/openbot/seccomp.json
      - no-new-privileges:true
    shm_size: ${OPENBOT_SHM_SIZE}
    stop_grace_period: ${OPENBOT_STOP_GRACE_PERIOD}
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${APP_DB_USER}:${APP_DB_PASSWORD}@postgres:5432/${APP_DB_NAME}?sslmode=disable
      REDIS_URL: redis://:${REDIS_PASSWORD}@redis:6379/1
      GIT_AUTHOR_NAME: ${OPENBOT_GIT_NAME}
      GIT_AUTHOR_EMAIL: ${OPENBOT_GIT_EMAIL}
      DOCKER_HOST: tcp://openbot-dind:2376
      DOCKER_TLS_VERIFY: "1"
      DOCKER_CERT_PATH: /certs/client
    depends_on:
      openbot_dind:
        condition: service_healthy
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - /srv/openbot/workspace/data:/data
      - /srv/openbot/workspace:/workspace
      - /srv/openbot/dind/certs/client:/certs/client:ro
      - /srv/openbot/dind/cli/bin:/opt/docker-cli:ro
      - /srv/openbot/dind/cli/cli-plugins:/usr/local/libexec/docker/cli-plugins:ro
      # Optional (added when Phase 6 GDrive mount is active and GDRIVE_BIND_OPENBOT=true):
      # - /srv/gdrive:/workspace/gdrive:rslave
    tmpfs:
      - /workspace/.dind:ro,size=1m,mode=0000
    networks:
      - internal-net
      - openbot-dind-net
    mem_limit: ${OPENBOT_MEM_LIMIT}
    memswap_limit: ${OPENBOT_MEMSWAP_LIMIT}

  openbot_dind:
    image: ${OPENBOT_DIND_IMAGE}
    container_name: openbot-dind
    hostname: openbot-dind
    restart: unless-stopped
    privileged: true
    environment:
      TZ: ${VPS_TIMEZONE}
      DOCKER_TLS_CERTDIR: /certs
      DOCKER_TLS_SAN: DNS:openbot-dind,DNS:openbot_dind
    entrypoint:
      - /bin/sh
      - -ec
      - |
        mkdir -p /dind-cli/bin /dind-cli/cli-plugins
        cp -f /usr/local/bin/docker /dind-cli/bin/docker
        if [ -d /usr/local/libexec/docker/cli-plugins ]; then
          cp -f /usr/local/libexec/docker/cli-plugins/* /dind-cli/cli-plugins/ 2>/dev/null || true
        fi
        chmod -R a+rX /dind-cli
        exec dockerd-entrypoint.sh "$$@"
      - --
    command:
      - --log-driver=local
      - --log-opt
      - max-size=10m
      - --log-opt
      - max-file=3
    volumes:
      - /srv/openbot/workspace/.dind/docker:/var/lib/docker
      - /srv/openbot/dind/certs:/certs
      - /srv/openbot/dind/cli:/dind-cli
      - /srv/openbot/workspace:/workspace
    extra_hosts:
      - "host.docker.internal:host-gateway"
    healthcheck:
      test: ["CMD-SHELL", "test -f /certs/client/cert.pem && test -x /dind-cli/bin/docker && DOCKER_HOST= docker info >/dev/null 2>&1"]
      interval: 5s
      timeout: 5s
      retries: 12
      start_period: 5s
    networks:
      - openbot-dind-net
    mem_limit: ${OPENBOT_DIND_MEM_LIMIT}
    memswap_limit: ${OPENBOT_DIND_MEMSWAP_LIMIT}

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
  openbot-dind-net:
    driver: bridge
```

## **5.6 Prometheus \+ Exporters (`/srv/infra/prometheus/docker-compose.yml` & `prometheus.yml`)**

```yaml
services:
  prometheus:
    image: ${PROMETHEUS_IMAGE}
    container_name: prometheus
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--config.file=/etc/prometheus/prometheus.yml"
      - "--storage.tsdb.path=/prometheus"
      - "--storage.tsdb.retention.time=${PROMETHEUS_RETENTION_TIME}"
      - "--storage.tsdb.retention.size=${PROMETHEUS_RETENTION_SIZE}"
      - "--storage.tsdb.wal-compression"
    volumes:
      - ./prometheus.yml:/etc/prometheus/prometheus.yml:ro
      - ./data:/prometheus
      # Optional (added when remote_write Basic Auth is configured):
      # - ./remote_write_password:/etc/prometheus/remote_write_password:ro
    networks:
      - internal-net
      - traefik-net # Included when PROMETHEUS_EXPOSE_TRAEFIK=true (default)
    mem_limit: ${PROMETHEUS_MEM_LIMIT}
    memswap_limit: ${PROMETHEUS_MEMSWAP_LIMIT}
    labels: # Included when PROMETHEUS_EXPOSE_TRAEFIK=true (default)
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.prometheus.rule=Host(`${PROMETHEUS_DOMAIN}`)"
      - "traefik.http.routers.prometheus.entrypoints=${PROMETHEUS_TRAEFIK_ENTRYPOINT}"
      - "traefik.http.routers.prometheus.tls.certresolver=${TRAEFIK_CERT_RESOLVER}"
      - "traefik.http.routers.prometheus.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.prometheus.loadbalancer.server.port=9090"
    # Optional (only when PROMETHEUS_BIND_TAILSCALE_PORT=true):
    # ports:
    #   - "${TAILSCALE_IP}:9090:9090"

  node_exporter:
    image: ${NODE_EXPORTER_IMAGE}
    container_name: node_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--path.rootfs=/host"
    pid: host
    volumes:
      - /:/host:ro,rslave
    networks:
      - internal-net
    mem_limit: ${NODE_EXPORTER_MEM_LIMIT}
    memswap_limit: ${NODE_EXPORTER_MEMSWAP_LIMIT}

  cadvisor:
    image: ${CADVISOR_IMAGE}
    container_name: cadvisor
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--housekeeping_interval=60s"
      - "--docker_only=true"
      - "--disable_metrics=percpu,sched,tcp,udp,disk,diskIO,hugetlb,referenced_memory,cpu_topology,resctrl"
    volumes:
      - /:/rootfs:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - /sys:/sys:ro
      - /var/lib/docker/:/var/lib/docker:ro
    networks:
      - internal-net
    mem_limit: ${CADVISOR_MEM_LIMIT}
    memswap_limit: ${CADVISOR_MEMSWAP_LIMIT}

  postgres_exporter:
    image: ${POSTGRES_EXPORTER_IMAGE}
    container_name: postgres_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
      DATA_SOURCE_URI: postgres:5432/postgres?sslmode=disable
      DATA_SOURCE_USER: ${POSTGRES_EXPORTER_USER}
      DATA_SOURCE_PASS: ${POSTGRES_EXPORTER_PASSWORD}
    networks:
      - internal-net
    mem_limit: ${POSTGRES_EXPORTER_MEM_LIMIT}
    memswap_limit: ${POSTGRES_EXPORTER_MEMSWAP_LIMIT}

  redis_exporter:
    image: ${REDIS_EXPORTER_IMAGE}
    container_name: redis_exporter
    restart: unless-stopped
    security_opt:
      - no-new-privileges:true
    environment:
      TZ: ${VPS_TIMEZONE}
      REDIS_ADDR: redis://redis:6379
      REDIS_PASSWORD: ${REDIS_PASSWORD}
    networks:
      - internal-net
    mem_limit: ${REDIS_EXPORTER_MEM_LIMIT}
    memswap_limit: ${REDIS_EXPORTER_MEMSWAP_LIMIT}

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
  traefik-net: # Included when PROMETHEUS_EXPOSE_TRAEFIK=true (default)
    external: true
    name: ${TRAEFIK_NET_NAME}
```

`prometheus.yml` scrapes `prometheus` (`localhost:9090`), `node_exporter` (`node_exporter:9100`), `cadvisor` (`cadvisor:8080`), `postgres_exporter` (`postgres_exporter:9187`), `redis_exporter` (`redis_exporter:9121`), and `traefik` (`traefik:8082`) at `scrape_interval: 60s` (`scrape_timeout: 15s`), and includes `remote_write` with a lean `queue_config` (`capacity: 2500`, `max_shards: 4`, `min_shards: 1`, `max_samples_per_send: 500`, `batch_send_deadline: 30s`) when enabled.

# **6\. Phase 5: Encrypted Cloudflare R2 Backup Spec, Free-Tier Math & Restore Runbook**

## **6.1 Cloudflare R2 Free-Tier Usage Math**

| Metric Dimension | Cloudflare R2 Monthly Free Tier | VPS-Onboard Estimated Consumption | Utilization Margin | Free Tier Compliance |
| :---- | :---- | :---- | :---- | :---- |
| **Standard Storage** | 10 GB-month | \~150 MiB – 600 MiB (Deduplicated) | Hard-capped at 4.0 GiB (`R2_MAX_GB`) → prunes oldest monthly down to 3.0 GiB (`R2_PRUNE_TARGET_GB`) | **Pass (\> 60% headroom)** |
| **Class A Operations** (PUT, LIST, POST) | 1,000,000 operations | \~15 – 30 ops/day (\~450 – 900 ops/month) | \< 0.1% of quota | **Pass (\> 99.9% headroom)** |
| **Class B Operations** (GET, HEAD) | 10,000,000 operations | \~20 – 50 ops/day (\~600 – 1,500 ops/month) | \< 0.02% of quota | **Pass (\> 99.98% headroom)** |
| **Egress Bandwidth** | Unlimited (\$0.00 / GB) | Disaster restore \~600 MiB | Zero egress charge | **Pass (100% free)** |

## **6.2 Backup Script Workflow (`/srv/infra/backup/run-backup.sh`)**

1. During setup (`01_restic_setup.sh`), creates `/srv/infra/backup` (`chmod 700`), checks `/srv/infra/.env` for `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD`; in interactive mode prompts for any missing values (masking secrets via `prompt_secret_or_env`) and persists them to `/srv/infra/.env` (`chmod 600`). When the Restic repository is already initialized and contains snapshots in interactive mode, reports the snapshot count and latest timestamp and offers a 3-option menu: **(1) Keep existing backups** (default), **(2) Forget & prune ALL snapshots** (`restic forget --prune <snapshot-ids...>`, keeping the initialized repo, guarded by typing `DELETE`), or **(3) Keep only the latest snapshot & prune older ones** (`restic forget --group-by '' --keep-last 1 --prune`, guarded by `[y/N]`). At runtime (`umask 077`), `run-backup.sh` imports `/srv/infra/.env` via `load_env_file_safe` (supporting `\"`/`\\` unescaping, no `source`/`eval`), opens and acquires an exclusive `flock` lock (`/run/vps-backup.lock`, failing loudly if the lock cannot be opened), and verifies R2 credentials.  
2. Exports AWS S3 API variables for Cloudflare R2 compatibility:  
   * `AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"`  
   * `AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"`  
   * `RESTIC_REPOSITORY="s3:https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${R2_BUCKET}"`  
   * `RESTIC_PASSWORD="${RESTIC_PASSWORD}"`  
3. Initializes private root-only staging directory `/srv/infra/backup/.staging` (`chmod 700`, trapped for automatic cleanup on script exit).  
4. Dumps entire database cluster via streaming command (logging a warning if `postgres` is not running):

```
docker exec postgres pg_dumpall -U "${POSTGRES_SUPERUSER:-postgres}" --clean --if-exists > /srv/infra/backup/.staging/pg_dumpall.sql
```

5. Executes encrypted, deduplicated `restic backup --tag daily` targeting state files on `daily` runs (while `weekly` and `monthly` promote existing snapshots via `restic tag`):  
   * Included: `/srv/infra/backup/.staging/pg_dumpall.sql`, `/srv/infra/.env`, `/srv/traefik/.env`, `/srv/traefik/docker-compose.yml`, `/srv/traefik/acme/acme.json`, `/srv/traefik/conf`, `/srv/traefik/dynamic`, `/srv/data/postgres/conf/postgresql.conf`, `/srv/data/postgres/initdb`, `/srv/infra/pihole/etc-pihole`, `/srv/infra/pihole/etc-dnsmasq.d`, `/srv/infra/prometheus/prometheus.yml`, `/srv/infra/prometheus/docker-compose.yml`, `/etc/docker/daemon.json`, `/etc/fstab`, and `/etc/fail2ban/jail.d`.  
   * Explicitly Excluded: `/srv/openbot` (ephemeral workspace code), `/srv/data/redis` (ephemeral caching), `/srv/infra/prometheus/data` (short-retention TSDB blocks), and `/var/lib/docker`.  
6. Enforces GFS tier retention: keeps `BACKUP_KEEP_DAILY=6` daily snapshots and `BACKUP_KEEP_WEEKLY=3` weekly snapshots (promoting to weekly on `Fri 23:00` and monthly on `1st 01:00`).  
7. Quota Cap Guard (`4 GiB → 3 GiB`): Queries current repository size via `restic stats --mode raw-data --json`. If repository size exceeds `R2_MAX_GB` (`4 GiB`), prunes oldest **monthly** snapshots one-by-one until size drops below `R2_PRUNE_TARGET_GB` (`3 GiB`) while preserving all daily and weekly snapshots, logging warnings/critical alerts to `/var/log/vps-backup.log`.

## **6.3 Systemd GFS Units & Timers (`/etc/systemd/system/vps-backup-{daily,weekly,monthly}.{service,timer}`)**

Deploys three paired oneshot services and timers (`Nice=19`, `IOSchedulingClass=idle`, logging to `/var/log/vps-backup.log`, `Persistent=true`, `RandomizedDelaySec` omitted when `BACKUP_RANDOMIZED_DELAY=0`):

* **Daily (`vps-backup-daily.{service,timer}`):** `OnCalendar=*-*-* 00:00:00` (`BACKUP_DAILY_ONCALENDAR`) → `run-backup.sh daily`
* **Weekly (`vps-backup-weekly.{service,timer}`):** `OnCalendar=Fri *-*-* 23:00:00` (`BACKUP_WEEKLY_ONCALENDAR`) → `run-backup.sh weekly`
* **Monthly (`vps-backup-monthly.{service,timer}`):** `OnCalendar=*-*-01 01:00:00` (`BACKUP_MONTHLY_ONCALENDAR`) → `run-backup.sh monthly`

## **6.4 Disaster Recovery Restore Runbook (`/srv/infra/backup/restore-runbook.sh`)**

```
#!/usr/bin/env bash
set -euo pipefail
umask 077

# Prerequisite on a bare VPS:
# Run `install.sh` (Phases 1-4) first so Docker networks, Compose files, and
# directory layouts exist before running this disaster-recovery restore.

# 1. Export Cloudflare R2 & Restic environment
export RESTIC_REPOSITORY="s3:https://<R2_ACCOUNT_ID>.r2.cloudflarestorage.com/<R2_BUCKET>"
export AWS_ACCESS_KEY_ID="<R2_ACCESS_KEY_ID>"
export AWS_SECRET_ACCESS_KEY="<R2_SECRET_ACCESS_KEY>"
export RESTIC_PASSWORD="<RESTIC_PASSWORD>"

# 2. Restore latest snapshot to a private root-only staging area
mkdir -p /srv/infra/backup
chmod 700 /srv/infra/backup
RESTORE_DIR="$(mktemp -d /srv/infra/backup/.restore.XXXXXX)"
cleanup() {
  if [[ -n "${RESTORE_DIR:-}" && "${RESTORE_DIR}" != "/" && ! -L "${RESTORE_DIR}" ]]; then
    rm -rf "$RESTORE_DIR"
  fi
}
trap cleanup EXIT

restic restore latest --target "$RESTORE_DIR"

# 3. Restore secrets, configuration files, and certificates with strict permissions
mkdir -p \
  /srv/infra \
  /srv/traefik/acme \
  /srv/traefik/conf \
  /srv/traefik/dynamic \
  /srv/data/postgres/conf \
  /srv/data/postgres/initdb \
  /srv/infra/pihole/etc-pihole \
  /srv/infra/pihole/etc-dnsmasq.d \
  /srv/infra/prometheus/data

install -m 600 "${RESTORE_DIR}/srv/infra/.env" /srv/infra/.env
if [[ -f "${RESTORE_DIR}/srv/traefik/.env" ]]; then
  install -m 600 "${RESTORE_DIR}/srv/traefik/.env" /srv/traefik/.env
fi
if [[ -f "${RESTORE_DIR}/srv/traefik/acme/acme.json" ]]; then
  install -m 600 "${RESTORE_DIR}/srv/traefik/acme/acme.json" /srv/traefik/acme/acme.json
  chown "${TRAEFIK_UID:-65532}:${TRAEFIK_GID:-65532}" /srv/traefik/acme /srv/traefik/acme/acme.json
fi

if [[ -f "${RESTORE_DIR}/srv/traefik/docker-compose.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/docker-compose.yml" /srv/traefik/docker-compose.yml
fi
if [[ -d "${RESTORE_DIR}/srv/traefik/conf" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/conf/." /srv/traefik/conf/
fi
if [[ -d "${RESTORE_DIR}/srv/traefik/dynamic" ]]; then
  cp -a "${RESTORE_DIR}/srv/traefik/dynamic/." /srv/traefik/dynamic/
fi
if [[ -f "${RESTORE_DIR}/srv/data/postgres/conf/postgresql.conf" ]]; then
  cp -a "${RESTORE_DIR}/srv/data/postgres/conf/postgresql.conf" /srv/data/postgres/conf/postgresql.conf
fi
if [[ -d "${RESTORE_DIR}/srv/data/postgres/initdb" ]]; then
  cp -a "${RESTORE_DIR}/srv/data/postgres/initdb/." /srv/data/postgres/initdb/
fi
if [[ -d "${RESTORE_DIR}/srv/infra/pihole/etc-pihole" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/pihole/etc-pihole/." /srv/infra/pihole/etc-pihole/
fi
if [[ -d "${RESTORE_DIR}/srv/infra/pihole/etc-dnsmasq.d" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/pihole/etc-dnsmasq.d/." /srv/infra/pihole/etc-dnsmasq.d/
fi
if [[ -f "${RESTORE_DIR}/srv/infra/prometheus/prometheus.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/prometheus/prometheus.yml" /srv/infra/prometheus/prometheus.yml
fi
if [[ -f "${RESTORE_DIR}/srv/infra/prometheus/docker-compose.yml" ]]; then
  cp -a "${RESTORE_DIR}/srv/infra/prometheus/docker-compose.yml" /srv/infra/prometheus/docker-compose.yml
fi
chown 65534:65534 /srv/infra/prometheus/data

POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-$(awk -F= '/^[[:space:]]*POSTGRES_SUPERUSER=/{sub(/^[^=]*=/,""); gsub(/^[[:space:]"'\'']+|[[:space:]"'\'']+$/, ""); print; exit}' /srv/infra/.env 2>/dev/null || true)}"
POSTGRES_SUPERUSER="${POSTGRES_SUPERUSER:-postgres}"

PG_DUMP_FILE="${RESTORE_DIR}/srv/infra/backup/.staging/pg_dumpall.sql"
if [[ ! -f "$PG_DUMP_FILE" && -f "${RESTORE_DIR}/tmp/vps-backup-staging/pg_dumpall.sql" ]]; then
  PG_DUMP_FILE="${RESTORE_DIR}/tmp/vps-backup-staging/pg_dumpall.sql"
fi

# 4. Bring up core data layer & ingest database dump
docker compose -f /srv/data/postgres/docker-compose.yml up -d
echo "Waiting for postgres to become healthy..."
docker compose -f /srv/data/postgres/docker-compose.yml exec -T postgres \
  sh -c 'until pg_isready -U "$1"; do sleep 2; done' _ "$POSTGRES_SUPERUSER"
if [[ -f "$PG_DUMP_FILE" ]]; then
  docker exec -i postgres psql -U "$POSTGRES_SUPERUSER" < "$PG_DUMP_FILE"
else
  echo "Warning: pg_dumpall.sql not found in snapshot; skipping SQL import." >&2
fi

# 5. Bring up remaining infrastructure and application stacks
docker compose -f /srv/traefik/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/pihole/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/prometheus/docker-compose.yml up -d
docker compose -f /srv/data/redis/docker-compose.yml up -d
docker compose -f /srv/windmill/docker-compose.yml up -d
docker compose -f /srv/openbot/docker-compose.yml up -d

echo "Disaster recovery restore completed successfully."
```

# **7\. Debian 13 Docker Test Plan (`tests/test_in_docker.sh` Extensions)**

The automated containerized verification script executes inside a standard `debian:13` container to validate the end-to-end framework prior to host deployment.

## **7.1 Configuration & Override Verification**

* **Test Case 1.1 (Parser Security):** Feeds malformed configurations, trailing inline comments, and syntax variants to `load_env_file`. Asserts that no variable content executes as shell code and variable names strictly match `^[A-Za-z_][A-Za-z0-9_]*$`.  
* **Test Case 1.2 (Prompt Overrides & Swap/Disk Defaults):** Validates that in `--non-interactive` mode, unset prompt variables fall back to safe defaults, while explicit declarations (`ENABLE_ADMIN_USER=yes`, `SWAP_MODE=full`) bypass prompts without hanging standard input; verifies `05_swap.sh` supports `full` (`8192 MiB`), `half` (`4096 MiB`), and `quarter` (`2048 MiB`), and `06_disk_layout.sh` computes `OPENBOT_DISK_GB=auto` cleanly after reserving `LINUX_RESERVE_GB=45`.
* **Test Case 1.3 (Interactive Retry-on-Failure):** Validates that `run_with_retry` prompts to retry on failure in interactive mode (including recovering from a misspelled GitHub username during SSH key import on the second attempt), while `--non-interactive` exits gracefully after a single failed attempt without prompting or hanging.
* **Test Case 1.4 (`.env` Load Ordering & Lazy Cleanup Defaults):** Verifies `install.sh` loads `/srv/infra/.env` before module defaults (so `.env` overrides `TRAEFIK_DIR`, `VPS_RECONFIG_KEEP_ARCHIVES`, and `VPS_KEEP_INLINE_BACKUPS`) while explicit caller env still overrides `.env`, and confirms `lib/cleanup.sh` resolves retention limits lazily after sourcing.

## **7.2 Timezone & OS Fallback Verification**

* **Test Case 2.1 (Explicit Timezone):** Validates that `VPS_TIMEZONE=America/Sao_Paulo` configures the host time correctly.  
* **Test Case 2.2 (Subshell Export, Fallback Logic & Alias Idempotency):** Unsets `VPS_TIMEZONE`, executes `resolve_vps_timezone`, and verifies `/etc/timezone` detection without defaulting to UTC unless completely undefined; re-runs `--only timezone --non-interactive` with empty `VPS_TIMEZONE=` in `.env` to confirm parent-shell export preserves `America/Sao_Paulo` (`[OK]`); verifies `VPS_TIMEZONE=UTC` re-run reports `[OK]` idempotently via canonical `readlink -f` (`Etc/UTC`); and confirms `../../etc/passwd` traversal input fails cleanly.

## **7.3 Phase 1 Host Hardening Verification**

* **Test Case 3.1 (Admin User Provisioning):** Asserts creation of `ADMIN_USER` *before* any SSH key import (Suite C1), confirms `0440` sudoers drop-in requiring a password by default (`ALL=(ALL:ALL) ALL`, no `NOPASSWD`), validates `sudo` group membership (and **absence** of the root-equivalent `docker` group by default), and verifies GitHub keys land in `/home/${ADMIN_USER}/.ssh/authorized_keys` (not `/root`).  
* **Test Case 3.2 (SSH Root Lockdown Guard, Precedence & UFW `SSH_PORT` Sync):** Simulates empty authorized keys, missing sudo password, and passworded non-sudo user (`_admin_user_can_sudo`) to assert `07_ssh.sh` (`--only admin-user`) refuses `PermitRootLogin no`. With valid keys and sudo access, verifies `sshd -t`, `01-vps-onboard-root.conf` overriding `50-cloud-init.conf`, migration/removal of legacy `99-vps-onboard-root.conf`, and Suite C2 `ufw_check` / `ufw_apply` sync for custom `SSH_PORT=2222`.  
* **Test Case 3.2b (System APT Update & Upgrade):** Validates `01_apt_upgrade.sh` runs `apt-get update` and `apt-get upgrade`, writes `$APT_UPGRADE_STAMP`, and skips idempotently (`[OK]`) on re-run when no packages are upgradable.  
* **Test Case 3.3 (Debian 13 Unattended Upgrades):** Validates package installation and asserts `/etc/apt/apt.conf.d/52vps-onboard-security` matches Trixie distribution codename formats.  
* **Test Case 3.4 (Fail2ban Configuration & Port Sync):** Validates that `/etc/fail2ban/jail.d/sshd.local` uses `backend = systemd`, `100.64.0.0/10` is whitelisted, `fail2ban-client -t` passes cleanly, `fail2ban_check` detects `SSH_PORT=2222` drift, and `fail2ban_apply` updates `port = 2222` and invokes `service_reload_or_restart` on an active service.
* **Test Case 3.5 (Hostname & `/etc/hosts` Sync):** Validates RFC 1123 hostname validation with interactive retry on invalid input, updates `/etc/hostname` and `127.0.1.1` in `/etc/hosts` without duplicates, persists `VPS_HOSTNAME` to `.env` (`chmod 600`), and skips idempotently (`[OK]`) on re-run.

## **7.4 Compose Topology & Resource Limit Verification**

* **Test Case 4.1 (Compose Syntax & Schema):** Parses and validates generated Compose YAML + `.env` (`chmod 600`) across all modules (`/srv/data/postgres`, `/srv/data/redis`, `/srv/infra/pihole`, `/srv/infra/prometheus`, `/srv/windmill`, `/srv/openbot`) in Python inside the `debian:13` container (alongside real `docker compose config -q` when Compose is present).  
* **Test Case 4.2 (Zero Public DB Exposure & No CPU Caps):** Parses compiled configuration for `postgres` and `redis`. Asserts `ports:` definitions and Traefik labels do not exist, and confirms `cpus:` is unset on `postgres`.  
* **Test Case 4.3 (Strict Pi-hole Binding):** Tests binding resolution with mock `TAILSCALE_IP=100.80.90.100`. Asserts port maps strictly to `100.80.90.100:53:53` and `pihole` attaches only to `traefik-net` (not `internal-net`). Runs secondary test with unset `TAILSCALE_IP` and verifies deployment aborts rather than binding `0.0.0.0:53`.  
* **Test Case 4.4 (Memory & Swap Ceiling Math):** Evaluates all compiled containers. Confirms exact formula equivalence: `memswap_limit == mem_limit + SWAP_ADD` across every service definition.  
* **Test Case 4.5 (OpenBot Resource Caps & Opt-In DinD Isolation):** Verifies `OPENBOT_ENABLE_DIND=ask` defaults to `false` in `--non-interactive` and on interactive `Enter`, and enables `openbot_dind` on interactive `y` or explicit `OPENBOT_ENABLE_DIND=yes`; when opted in, asserts `openbot` enforces `mem_limit: 4g` (`4096 MiB`), `memswap_limit: 6g` (`6144 MiB`), `cpus` unset, `/srv/openbot/dind/{certs,cli}` read-only mounts, and `/workspace/.dind:ro,size=1m,mode=0000` `tmpfs` mask, and verifies `openbot_dind` (`docker:29.10.2-dind`, `2048 MiB` RAM / `3072 MiB` ceiling, `openbot-dind-net` only, `.dind/docker` mode `0700`, zero host `docker.sock`).
* **Test Case 4.6 (Traefik Middleware Isolation, Non-Root Execution & `TS_PERMIT_CERT_UID`):** Confirms that internal UIs (`traefik-dashboard`, `pihole` with `pihole-root-redirect`, `windmill-admin`, `prometheus`) register `tailscale-only@file` and `sec-headers@file`; asserts Traefik Compose enforces `user: "65532:65532"`, `cap_drop: [ALL]`, `net.ipv4.ip_unprivileged_port_start=80`, and IPv4-only `"0.0.0.0:80:80"` / `"0.0.0.0:443:443"` port bindings, owns `acme/acme.json` (`600`, `65532:65532`), deploys `TS_PERMIT_CERT_UID=65532` in Tailscale mode, and migrates legacy root Traefik stacks during `traefik-hardening`.
* **Test Case 4.7 (Prometheus + Exporters Topology & Constraints):** Verifies `/srv/infra/prometheus/{docker-compose.yml,prometheus.yml,.env}` schema, `60s` scrape interval, `3d`/`2GB`/`--storage.tsdb.wal-compression` retention flags, `--housekeeping_interval=60s` and narrowed `/var/run/docker.sock:/var/run/docker.sock:ro` on `cadvisor` (never full `/var/run`), `no-new-privileges:true` across all 5 services, read-only `pg_monitor` role (`postgres_exporter`, avoiding reserved `pg_*` prefix) in `postgres/initdb/01-init-databases.sh`, zero `ports:` on exporters, `traefik-net` routing on `prometheus` only (plus `PROMETHEUS_EXPOSE_TRAEFIK=false` opt-out), no `cpus:` limits, and `memswap_limit == mem_limit + SWAP_ADD`.
* **Test Case 4.8 (Strict Tailscale 9090 Binding Guard):** With `PROMETHEUS_BIND_TAILSCALE_PORT=true`, verifies deployment aborts non-zero if `TAILSCALE_IP` is unset/invalid and binds strictly to `${TAILSCALE_IP}:9090:9090` when valid.
* **Test Case 4.9 (`remote_write` Missing `.env` Prompt Fallback):** Validates that `--non-interactive` with `PROMETHEUS_REMOTE_WRITE_ENABLED=yes` and empty `PROMETHEUS_REMOTE_WRITE_URL` safely skips `remote_write`; `--force-interactive` prompts for the local PC URL, persists it to `/srv/infra/.env` (`chmod 600`), and writes `remote_write:` to `prometheus.yml`; pre-configured Basic Auth writes a `chmod 600` `remote_write_password` file.
* **Test Case 4.10 (DNS Auto-Sync, Disk Resize & OpenBot Import Hardening):** Verifies Hostinger & Cloudflare Tailscale DNS A-record upsert (`04_dns_records.sh`) with idempotent `.dns-records-synced` skips; Suite C4 OpenBot loop-disk shrink/equal-size refusal, ordered `openbot`/`openbot-dind` stop/start around `umount`/`resize2fs`, and `REBUILD`; and Suite L (`L1–L6h`) OpenBot server import staging plus command-injection, Zip-Slip, relative/absolute Tar-Slip, FIFO tar entry, directory symlink, and `curl @file`/cookie-file rejection.

## **7.5 Phase 5 Backup, GFS Timers & Free-Tier Cap Verification**

* **Test Case 5.1 (Local Snapshot Execution, Path Hardening & R2 Auth):** Initializes a local `restic` repository; validates interactive R2 credential prompting & persistence (`chmod 600`, Test Cases `5.4a`/`5.4b` with mocked `restic`), `BACKUP_DIR` `chmod 700`, GFS `vps-backup-{daily,weekly,monthly}.{service,timer}` deployment, `run-backup.sh` avoiding `/tmp` in favor of `/run/vps-backup.lock` (failing loudly on unopenable lock) and `/srv/infra/backup/.staging/pg_dumpall.sql`, and `restore-runbook.sh` (`bash -n`, `/srv/infra/backup/.restore.*`, `etc-pihole`, `65534:65534` Prometheus dir, and `POSTGRES_SUPERUSER`).
* **Test Case 5.2 (Exclusion Policy):** Confirms `/srv/openbot`, `/srv/data/redis`, and `/srv/infra/prometheus/data` are omitted from the snapshot index.  
* **Test Case 5.3 (4 GiB → 3 GiB Monthly Cap Guard):** Feeds a mock `restic stats` response exceeding `R2_MAX_GB=4` GiB. Asserts that `run-backup.sh` prunes oldest monthly snapshots down to `R2_PRUNE_TARGET_GB=3` GiB while preserving daily/weekly snapshots and logging alerts.
* **Test Case 5.4 (Prometheus Config Backup Inclusion):** Confirms `/srv/infra/.env`, `/srv/infra/prometheus/prometheus.yml`, and `/srv/infra/prometheus/docker-compose.yml` are included in the snapshot index while `/srv/infra/prometheus/data` TSDB blocks are excluded.

## **7.6 Phase 6 Agents CLI, Google Drive Mount & Reconfiguration Verification**

* **Test Case 6.1 (Pure Automated Skip):** Verifies that `--non-interactive` (default `ENABLE_AGENTS_CLI=ask`), `--skip-agents-cli` (even when `ENABLE_AGENTS_CLI=yes` and `INSTALL_CLI_AGY=yes`), and `ENABLE_AGENTS_CLI=no` all skip `01_agents_cli.sh` cleanly without invoking any CLI installer or hanging stdin.
* **Test Case 6.2 (Interactive Per-Tool Select/Skip, PTY Recovery & Idempotency):** Using mocked `CLI_*_INSTALL_CMD` commands and `--force-interactive`, verifies opting into Phase 6 prompts individually for `Agy`, `Codex`, `ClaudeCode`, `herdr`, and `tokless`, installs only the selected tools, skips declined tools, recovers `tokless` when the binary installs before post-install setup fails (`su -P` PTY support, Test `6.3`), and logs `[OK]` on idempotent re-run when a tool binary is already present.
* **Test Case 6.3 (Google Drive FUSE Mount & OpenBot Bind, Suite M):** Validates `02_gdrive_mount.sh` rclone configuration (`chmod 600`, custom vs shared OAuth keys, raw/wrapped/base64 token paste, Option 2 SSH-tunnel `rclone config reconnect` without secret leaks), systemd unit (`--umask 007`, `--vfs-cache-mode full`), protected path checks, and `/workspace/gdrive:rslave` bind integration strictly on `openbot` (not `openbot_dind`).
* **Test Case 6.4 (Interactive Reconfiguration & Safe Archive Cleanup, Suites E & K):** Verifies `[OK]` → `[y/N]` reconfigure prompts across phases, per-prefix archiving under `/srv/infra/.reconfig-archives/` (`VPS_RECONFIG_KEEP_ARCHIVES=2` in K4), inline backup pruning (`VPS_KEEP_INLINE_BACKUPS=4` in Suite E), and zero data loss on persistent volumes.

## **7.7 Main-Server Polish, `config` CLI/TUI, Escaping & Hygiene Verification (Suite N)**

* **Test Case N1 (Hostname Exact Matching & Non-Interactive Guard):** Verifies `/etc/hosts` matching rejects substring/hyphen collisions (`vps` vs `vps-prod`) and regex-dot wildcards (`vps.prod.local` vs `vpsXprodXlocal`), and confirms empty `VPS_HOSTNAME` with `ENABLE_HOSTNAME=yes` in `--non-interactive` hits the guard cleanly.
* **Test Case N2 (`.env` Quote Escaping & Compose `$` Literal Quoting):** Round-trips JSON values containing spaces, double quotes, and backslashes (`GDRIVE_RCLONE_TOKEN`) through `set_env_var`, `load_env_var`, and `run-backup.sh`'s embedded `_parse_env_value`/`load_env_file_safe`, and verifies `render_env_file` / `set_compose_env_var` / `load_compose_env_var` preserve literal `$` passwords (and values containing both `'` and `$`) across initial create, append, and reconfigure paths.
* **Test Case N3 (Atomic `0600` Secret Writes & `install-keys.sh` Hardening):** Validates `chmod 600` on `traefik/.env`, `remote_write_password`, and `rclone.conf`; verifies `install-keys.sh` rejects invalid GitHub usernames and non-SSH key payloads without altering `authorized_keys`, creates `0600` backups on replace, and merges cleanly without adding duplicates.
* **Test Case N4 (Traefik IPv6 Allowlists):** Asserts `fd7a:115c:a1e0::/48` and `::1/128` in `tailscale-only`, `tailscale-only-tcp`, and `apex-vpn`, plus `traefik_hardening_check` detection when IPv6 CIDR is missing.
* **Test Case N5 (Check, Counter & Backup Hygiene):** Verifies `postgres_check` performs zero archive/temp mutations during `--dry-run`; confirms `pihole_apply`/`prometheus_apply` failure does not directly increment `COUNT_ERR` (while `mark_apply_hard_error` preserves exit `1` on unretried failure and `0` on retry); verifies `fail2ban` and `traefik-hardening` archive under `/srv/infra/.reconfig-archives/` with zero stray `.bak` files in `jail.d/` or `/srv/traefik/`.
* **Test Case N6 (Phase 5 R2 Existing-Backup Cleanup Menu — Real `restic`):** Tests against the real `restic` binary on a local repo with 3 snapshots (across different `--host` values to verify `--group-by ''`): option `1` (keep), option `2` abort on non-`DELETE` input, option `3` `y` -> `restic forget --group-by '' --keep-last 1 --prune` (3 -> 1), option `2` `DELETE` -> `restic forget --prune <ids...>` (1 -> 0), `--non-interactive` safe no-op, plus `RESTIC_REPOSITORY` recomputation on retry.
* **Test Case N7 (`config` CLI Self-Install, Update, `bootstrap.sh` & Doc/Template Sync):** Verifies `--install-cli` deploys `/usr/local/lib/vps-onboard` (excluding `.git/` and `tests/`) and `/usr/local/bin/{config,vps-onboard}`, refuses overwriting unrelated `config` binaries, supports offline `file://` tarball `config --update` and `bootstrap.sh` with zero `/tmp` residue, verifies `install.sh --list` Windmill description (`2 workers, optional LSP`), and verifies `ensure_env_file` fallback template uses canonical keys with `chmod 600`.
* **Test Case N8 (Audit Clean-Sweep Regression Suite):** Verifies `prune_old_archives` prunes `.env.*.bak` dotfiles and preserves per-prefix archives, `self_install_cli` enforces `0:0` ownership and rejects symlink overwrites, `--dry-run --install-cli` / `--update` make zero mutations, `tui_select_menu` plain-TTY fallback re-prompts on invalid input, `daemon_json_apply` executes `systemctl restart docker`, `06_disk_layout.sh` `REBUILD` restarts containers, `01_agents_cli.sh` Codex does not create root-owned `~/.npm`, `02_gdrive_mount.sh` `_GDRIVE_AUTH_RETRY` re-prompts on remote folder failure, and `02_openbot.sh` `openbot_check` detects `OPENBOT_EXPOSE_TRAEFIK` drift while `_openbot_gdrive_bind_enabled` ignores bare `ENABLE_GDRIVE_MOUNT=yes`.
* **Test Case N9 (Traefik 403 Forbidden Prevention — Tailscale `NoSNAT`, `userland-proxy: false` & IPv4-Only Port Bindings):** Verifies `tailscale set --snat-subnet-routes=false` in Phase 1 (`08_network_firewall.sh`) and `traefik-hardening` (`NoSNAT: false` -> `traefik_hardening_check` fails -> `traefik_hardening_apply` applies `--snat-subnet-routes=false` -> passes), `TAILSCALE_DISABLE_SNAT=false` opt-out, `"userland-proxy": false` enforcement in `daemon.json`, and migration of legacy `"80:80"`/`"443:443"` Traefik Compose bindings to `"0.0.0.0:80:80"`/`"0.0.0.0:443:443"`.

