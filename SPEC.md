# **Technical Specification & Orchestrator Plan: `VPS-Onboard` Phases 1, 2, 3, 4, 5, and 6 (Debian 13\)**

Modular orchestration framework, host hardening, memory governance, and production deployment blueprints for self-hosted AI, workflow automation, and infrastructure services on Debian 13 (Trixie).

# **1\. Repository File Tree & Extension Plan**

Extend `/home/luc45/vps/` modularly without altering or refactoring existing Phase 1 or Phase 2 core logic:

```text
/home/luc45/vps/
├── .env.example                            # Version-controlled master config & prompt-override schema
├── BACKLOG.md                              # Tracked fixes & upcoming improvements
├── SECURITY_REPORT.md                      # Static security review findings & controls
├── install-keys.sh                         # Standalone GitHub SSH authorized_keys installer helper
├── install.sh                              # Extended entrypoint: loads .env, supports --phase 1|2|3|4|5|6, --skip-agents-cli
├── lib/
│   ├── common.sh                           # Safe .env parser, prompts, tz resolver, swap math, multi-file secret fallback
│   ├── cleanup.sh                          # Interactive reconfiguration archiving & safe cleanup helpers
│   └── compose.sh                          # Shared helpers: render/validate Compose, render_env_file(), health wait
├── phases/
│   ├── phase1/                             # Base VPS Setup & Host Hardening
│   │   ├── 01_apt_upgrade.sh               # System apt-get update && apt-get upgrade with safe conffile defaults
│   │   ├── 02_unattended_upgrades.sh       # Debian 13 trixie-security unattended-upgrades + apt-listchanges
│   │   ├── 03_hostname.sh                  # Optional RFC 1123 hostname (hostnamectl + /etc/hosts 127.0.1.1 sync)
│   │   ├── 04_timezone_ntp.sh              # VPS_TIMEZONE (default America/Sao_Paulo, OS fallback) + timesyncd
│   │   ├── 05_swap.sh                      # Dynamic RAM-based swap (SWAP_MODE=full|half|quarter|skip|ask; recommended: full=8G)
│   │   ├── 06_disk_layout.sh               # 45G Linux reserve + auto remainder OpenBot ext4 loop image & /srv tree
│   │   ├── 07_ssh.sh                       # Unified: admin user (sudo/docker) -> SSH keys into that user -> key-only hardening -> guarded root lock
│   │   ├── 08_network_firewall.sh          # Tailscale, Tailscale DNS & UFW allow-list
│   │   └── 09_fail2ban.sh                  # systemd-backend sshd jail ignoring loopback & Tailscale CGNAT
│   ├── phase2/
│   │   ├── 01_docker.sh                    # Docker CE + Compose, daemon.json local log driver, shared networks
│   │   ├── 02_traefik.sh                   # Traefik v3 detection ("Do Not Touch" preserved) + Tailscale/Hostinger/Cloudflare TLS scaffold
│   │   ├── 03_traefik_hardening.sh         # Additive middlewares.yml (tailscale-only@file, sec-headers@file) + ACME TLS sync
│   │   └── 04_dns_records.sh               # Automatic Tailscale DNS A-record upsert via Hostinger or Cloudflare API
│   ├── phase3/                             # Core Data, DNS & Observability (Portainer omitted)
│   │   ├── 01_postgres_pgvector.sh         # /srv/data/postgres + Windmill/App/pg_monitor roles + model-versioned pgvector & hybrid FTS schema
│   │   ├── 02_redis.sh                     # /srv/data/redis + password auth + maxmemory guardrail
│   │   ├── 03_pihole.sh                    # /srv/infra/pihole + strict ${TAILSCALE_IP}:53 binding guard
│   │   └── 04_prometheus_observability.sh  # /srv/infra/prometheus + exporters + Tailscale remote_write (60s scrape, 3d/2GB local)
│   ├── phase4/                             # Application & AI Stack
│   │   ├── 01_windmill.sh                  # /srv/windmill (1 worker, dual-route UI vs optional webhook, live DB role reconcile)
│   │   ├── 02_jev_embeddings.sh            # /srv/data/jev (.env-swappable OpenAI-compatible /v1/embeddings on internal-net)
│   │   └── 03_openbot.sh                   # /srv/openbot (single container, 4 GB RAM + 2 GB swap, import & optional GDrive bind)
│   ├── phase5/                             # Automated Encrypted Cloudflare R2 Backups
│   │   ├── 01_restic_setup.sh              # Install restic, interactive R2 auth, init repo, deploy GFS backup/restore scripts
│   │   └── 02_backup_timer.sh              # systemd GFS daily/weekly/monthly timers + 4 GB->3 GB monthly cap guard
│   └── phase6/                             # Optional Interactive Agents CLI & Developer Tools (auto-skipped when unattended)
│       ├── run.sh                          # Phase 6 runner (honors --skip-agents-cli & --non-interactive)
│       ├── 01_agents_cli.sh                # Per-tool interactive install/skip: Agy, Codex, ClaudeCode, herdr, tokless
│       └── 02_gdrive_mount.sh              # Optional rclone Google Drive FUSE3 mount (.agents) + OpenBot /workspace/gdrive bind
├── examples/
│   └── local-observability-receiver/       # Local PC Prometheus remote_write receiver + Grafana stack
└── tests/
    └── test_in_docker.sh                   # Extended Debian 13 container test suite covering Phases 1–6
```

### Host Runtime Layout (`/srv`)

* `/srv/infra/.env` (`root:root`, `chmod 600`): Canonical single source of truth on the host. Phase modules generate service-scoped `.env` files (`chmod 600`) without overwriting manual customizations.
* `/srv/infra/.reconfig-archives/` (`chmod 700`): Timestamped backups of modified config files created during interactive reconfiguration (retaining `VPS_RECONFIG_KEEP_ARCHIVES=3` per component).
* `/srv/infra/pihole/`: Contains Pi-hole Compose blueprint, `etc-pihole/`, and `etc-dnsmasq.d/`.
* `/srv/infra/prometheus/`: Contains Prometheus + exporters Compose blueprint, `prometheus.yml`, service `.env` (`chmod 600`), optional `remote_write_password` (`chmod 600`), and `data/` TSDB blocks (3d / 2 GB local retention, excluded from Phase 5 offsite backups).
* `/srv/infra/backup/`: Houses `run-backup.sh`, `restore-runbook.sh`, `excludes.txt`, and runtime log `/var/log/vps-backup.log`.
* `/srv/data/postgres/`: Contains Compose definition, service `.env` (`chmod 600`), `initdb/` (roles, databases, `pgvector` extension, and model-versioned hybrid search schema), `conf/postgresql.conf`, and `pgdata/`.
* `/srv/data/redis/`: Contains Redis Compose definition, service `.env` (`chmod 600`), and persistent `data/` volume.
* `/srv/data/jev/`: Contains `.env`-driven embedding engine Compose blueprint (`docker-compose.yml`, included in Phase 5 offsite backups), service `.env` (`chmod 600`), and persistent `models/` cache directory (re-downloadable weights, excluded from offsite backups).
* `/srv/traefik/`: Houses Compose blueprint, `conf/traefik.yml`, `dynamic/middlewares.yml`, and `acme/acme.json` (`chmod 600`).
* `/srv/windmill/`: Contains Windmill stack Compose and `worker_logs/`.
* `/srv/openbot/`: Contains OpenBot Compose blueprint, service `.env` (`chmod 600`), and isolated ext4 loopback mount point `/srv/openbot/workspace` (default `OPENBOT_DISK_GB=auto` = remaining disk after `45 GB` Linux `/` reserve and `8 GB` `/swapfile`, ~`42–47 GB` on a 100 GB VPS; excluded from Phase 5 offsite backups).
* `/srv/gdrive/` *(optional, Phase 6)*: rclone FUSE3 mountpoint for Google Drive `.agents` subfolder, optionally bind-mounted into OpenBot at `/workspace/gdrive:rslave`.

## 2. Master `.env.example` Schema & 8 GB RAM Budget Math

### 2.1 8 GB RAM + Swap Budget Verification Table

Host Physical RAM: **8,192 MiB (8 GB)** | Host Swap: **8,192 MiB (`SWAP_MODE=full`, 8 GB)** (`vm.swappiness=10`) | Total Host Virtual Memory: **16,384 MiB (16 GB)**.

| Service / Component | Idle RAM | Hard Limit (`mem_limit`) | Swap Cushion (`SWAP_ADD`) | Total Ceiling (`memswap_limit`) | CPU Cap | Network Scope |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Host OS + Tailscale + Dockerd** | ~450 MiB | Uncapped | N/A | Host Managed | Uncapped | Host / `tailscale0` |
| **Traefik v3 Edge Proxy** | ~65 MiB | 256 MiB | 256 MiB | 512 MiB | Uncapped | `traefik-net` (`:80`, `:443`) |
| **PostgreSQL 16 + pgvector** | ~220 MiB | 768 MiB | 512 MiB | 1,280 MiB | Uncapped | `internal-net` (No public ports) |
| **Redis 7 (`maxmemory 256mb`)** | ~25 MiB | 382 MiB | 128 MiB | 510 MiB | Uncapped | `internal-net` (No public ports) |
| **Pi-hole DNS Server** | ~95 MiB | 384 MiB | 128 MiB | 512 MiB | Uncapped | `traefik-net` + `${TAILSCALE_IP}:53` |
| **Prometheus (3d / 2 GB TSDB, 60s scrape)** | ~90 MiB | 384 MiB | 256 MiB | 640 MiB | Uncapped | `internal-net` (+ optional `${TAILSCALE_IP}:9090`) |
| **Node Exporter** | ~15 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **cAdvisor (`--housekeeping_interval=60s`)** | ~45 MiB | 128 MiB | 64 MiB | 192 MiB | Uncapped | `internal-net` only |
| **PostgreSQL Exporter (`pg_monitor` role)** | ~20 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **Redis Exporter** | ~15 MiB | 64 MiB | 64 MiB | 128 MiB | Uncapped | `internal-net` only |
| **Windmill Server** | ~130 MiB | 512 MiB | 512 MiB | 1,024 MiB | Uncapped | `traefik-net` + `internal-net` |
| **Windmill Worker (`NUM=1`)** | ~160 MiB | 1,024 MiB | 1,024 MiB | 2,048 MiB | Uncapped | `internal-net` only |
| **Windmill LSP (Optional)** | ~90 MiB | 384 MiB | 256 MiB | 640 MiB | Uncapped | `internal-net` only |
| **JEV Embedding Engine** | ~380 MiB | 1,024 MiB | 512 MiB | 1,536 MiB | Uncapped | `internal-net` only |
| **OpenBot** | ~250 MiB | 4,096 MiB | 2,048 MiB | 6,144 MiB | Uncapped | `internal-net` (+ optional edge) |
| **TOTALS** | **~2,050 MiB** | **9,534 MiB (Overcommit)** | **5,888 MiB** | **15,422 MiB** | **Uncapped** | **Zero Public DB/DNS/Metrics Ports** |

#### Budget Analysis
* **Steady-State Footprint (~2.0 GB / 8.0 GB):** Leaves ~6.0 GB of unallocated physical RAM available for the Linux virtual memory manager, page caching, PostgreSQL shared/effective cache hits, and burst allocations without swapping.
* **Split-Retention Observability:** Grafana is **not** deployed on the VPS. Prometheus runs lean with `3d` / `2GB` WAL-compressed local TSDB retention and a `60s` scrape interval, pushing samples via `remote_write` over the private Tailscale mesh (`100.64.0.0/10` / MagicDNS) to a local PC receiver (Prometheus `--web.enable-remote-write-receiver` or VictoriaMetrics) where Grafana provides long-term (`30d–180d+`) retention.
* **Spike Safety & Zero Virtual-Memory Overcommit:** With `SWAP_MODE=full` (8 GB `/swapfile` created in Phase 1), total host virtual memory is **16,384 MiB (16.0 GiB)** — exceeding the theoretical simultaneous peak of all containers (`15,422 MiB` / `15.06 GiB`) plus Host OS (`~450 MiB` → `~15.50 GiB` total). The single OpenBot container is capped at `4,096 MiB` (4 GB) physical RAM with an explicit `2,048 MiB` (2 GB) swap cushion (`memswap_limit: 6,144 MiB`), isolating transient compute spikes from the kernel Out-Of-Memory (OOM) killer while `vm.swappiness=10` keeps normal steady-state workloads in RAM.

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

LINUX_RESERVE_GB=45                     # Minimum free/usable GB reserved on / for Linux, Docker, Postgres, JEV, Prometheus
OPENBOT_DISK_GB=auto                    # auto (remainder after 45G Linux + 8G swap, ~42-47G on 100G VPS) or explicit integer GB

SSH_PORT=22
GITHUB_USER=                            # GitHub username for SSH authorized_keys import
ENABLE_ADMIN_USER=ask                   # yes | no | ask (create non-root login user BEFORE importing SSH keys)
ADMIN_USER=deploy                       # Non-root sudo/docker login user that receives the SSH keys
ENABLE_SSH_HARDENING=ask                # yes | no | ask (PasswordAuthentication no, PubkeyAuthentication yes)
LOCK_ROOT_SSH=ask                       # yes | no | ask (PermitRootLogin no; only allowed if ADMIN_USER key verified)

TAILSCALE_AUTHKEY=                      # Optional tskey-auth-... for unattended tailscale up
TAILSCALE_ACCEPT_DNS=ask                # yes | no | ask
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
TRAEFIK_IMAGE=traefik:v3.6
TRAEFIK_MEM_LIMIT=256m
TRAEFIK_SWAP_ADD=256m
TRAEFIK_DOMAIN_MODE=ask                 # tailscale (default/recommended, zero API tokens) | custom | ask
TRAEFIK_DASHBOARD_DOMAIN=traefik.example.com

TRAEFIK_ACME_EMAIL=admin@example.com
TRAEFIK_ACME_MODE=ask                   # tailscale (default, zero API tokens) | dns01 | http01 | ask
TRAEFIK_DNS_PROVIDER=ask                # tailscale (default) | hostinger | cloudflare | none | ask
TRAEFIK_CERT_RESOLVER=letsencrypt       # letsencrypt | tailscale (auto-synced from TRAEFIK_ACME_MODE)
HOSTINGER_API_TOKEN=                    # Required if TRAEFIK_DNS_PROVIDER=hostinger (hPanel -> Profile -> API)
CF_DNS_API_TOKEN=                       # Required if TRAEFIK_DNS_PROVIDER=cloudflare (Zone:DNS:Edit)
ENABLE_DNS_AUTO_RECORDS=ask             # yes | no | ask (auto-upsert Tailscale A records for traefik/pihole/windmill)

# Phase 3: PostgreSQL (pgvector), Redis, Pi-hole
ENABLE_POSTGRES=ask                     # yes | no | ask
POSTGRES_IMAGE=pgvector/pgvector:pg16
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
REDIS_IMAGE=redis:7-alpine
REDIS_MEM_LIMIT=382m
REDIS_SWAP_ADD=128m
REDIS_MAXMEMORY=256mb
REDIS_MAXMEMORY_POLICY=allkeys-lru
REDIS_PASSWORD=CHANGE_ME_STRONG_REDIS_PASS

ENABLE_PIHOLE=ask                       # yes | no | ask
PIHOLE_IMAGE=pihole/pihole:latest
PIHOLE_MEM_LIMIT=384m
PIHOLE_SWAP_ADD=128m
PIHOLE_DOMAIN=pihole.example.com
PIHOLE_WEBPASSWORD=CHANGE_ME_STRONG_PIHOLE_PASS
PIHOLE_UPSTREAM_DNS_1=1.1.1.1
PIHOLE_UPSTREAM_DNS_2=9.9.9.9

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
POSTGRES_EXPORTER_USER=pg_exporter
POSTGRES_EXPORTER_PASSWORD=CHANGE_ME_STRONG_PG_EXPORTER_PASS

REDIS_EXPORTER_IMAGE=oliver006/redis_exporter:v1.67.0-alpine
REDIS_EXPORTER_MEM_LIMIT=64m
REDIS_EXPORTER_SWAP_ADD=64m

# Phase 4: Windmill, JEV Local Embeddings, OpenBot
ENABLE_WINDMILL=ask                     # yes | no | ask
WINDMILL_IMAGE=ghcr.io/windmill-labs/windmill:main
WINDMILL_DOMAIN=windmill.example.com
WINDMILL_WORKERS=1
WINDMILL_SERVER_MEM_LIMIT=512m
WINDMILL_SERVER_SWAP_ADD=512m
WINDMILL_WORKER_MEM_LIMIT=1024m
WINDMILL_WORKER_SWAP_ADD=1024m
WINDMILL_ENABLE_LSP=true
WINDMILL_LSP_MEM_LIMIT=384m
WINDMILL_LSP_SWAP_ADD=256m
WINDMILL_PUBLIC_WEBHOOKS=false          # true = expose /api/w/*/jobs/run/* publicly without tailscale-only

ENABLE_JEV=ask                          # yes | no | ask
JEV_IMAGE=ghcr.io/huggingface/text-embeddings-inference:cpu-1.9
JEV_MODEL_ID=jinaai/jina-embeddings-v2-base-code
JEV_EMBEDDING_DIM=768                   # Swappable vector dim (e.g. 768 or MRL-sliced 512/256; tagged per row in pgvector)
JEV_PORT=8080                           # Internal OpenAI-compatible /v1/embeddings HTTP port
JEV_THREADS=2                           # CPU thread cap (OMP_NUM_THREADS) tuned for shared 8 GB VPS
JEV_MEM_LIMIT=1024m
JEV_SWAP_ADD=512m

ENABLE_OPENBOT=ask                      # yes | no | ask
OPENBOT_IMAGE=ghcr.io/nightly-labs/openbot:latest
OPENBOT_SECCOMP_URL=https://raw.githubusercontent.com/nightly-labs/openbot/main/docker/seccomp.json
OPENBOT_SHM_SIZE=1g
OPENBOT_STOP_GRACE_PERIOD=60s
OPENBOT_GIT_NAME=openbot
OPENBOT_GIT_EMAIL=openbot@users.noreply.github.com
OPENBOT_MEM_LIMIT=4g
OPENBOT_SWAP_ADD=2g
OPENBOT_CPUS=                           # Empty = uncapped CPU
OPENBOT_EXPOSE_TRAEFIK=false
OPENBOT_DOMAIN=openbot.example.com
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

# **3\. Cross-Cutting Helpers (`lib/common.sh`, `lib/cleanup.sh` & `lib/compose.sh`)**

## **3.1 Safe `.env` Loader & Multi-File Secret Resolution (`load_env_file`, `resolve_existing_or_generate_secret`)**

To prevent injection attacks and syntax failures, environment files must never be blindly sourced via `source` or `eval`.

* Parse line-by-line using Bash regex matching `^[A-Za-z_][A-Za-z0-9_]*=`.  
* Strip leading/trailing whitespace, inline `#` comments, and enclosing single or double quotes.  
* Export key-value pairs into the shell environment only if the variable is not already defined in the caller shell.  
* Auto-provisioning logic: On initial execution, if `/srv/infra/.env` does not exist, copy `.env.example` to `/srv/infra/.env` (`chmod 600`), dynamically replacing every `CHANGE_ME_*` string with high-entropy cryptographic strings generated via `openssl rand -hex 24`. On subsequent executions, scan for keys present in `.env.example` that are missing from `/srv/infra/.env` and append them idempotently without overwriting configured secrets.
* Multi-file secret fallback (`resolve_existing_or_generate_secret <var> <env1> [env2 ...]`): Resolves shared secrets in strict priority order — caller/master env → producer service `.env` (e.g., `/srv/data/postgres/.env`, `/srv/data/redis/.env`) → consumer service `.env` → fresh 48-hex secret — and each service syncs its resolved passwords into its scoped `.env` via `set_env_var` to prevent cross-service credential drift.

## **3.2 Unified Prompt / Override Helper (`prompt_yn_or_env`, `prompt_value_or_env`, `prompt_secret_or_env`)**

* Inspect the target variable by name using Bash indirect expansion `${!VAR_NAME}`.  
* Values `yes|true|1` return `0` (affirmative) automatically without user interaction.  
* Values `no|false|0` return `1` (negative) automatically without user interaction.  
* When set to `ask` or left empty:  
  * In non-interactive environments (e.g., CI, pipelines, or `--non-interactive`), return default (`N` / fallback value).  
  * In interactive TTY sessions, trigger an interactive `read -r` (or `read -rs` for `prompt_secret_or_env`) prompt showing defaults.
* Shared Tailscale CGNAT helpers (`is_valid_tailscale_cgnat_ip` / `resolve_tailscale_ip`): Validate IPs strictly against RFC 6598 `100.64.0.0/10` (with octet bounds `<= 255`) for Pi-hole (`:53`) and optional Prometheus (`:9090`) bindings.

## **3.3 Timezone Resolver (`resolve_vps_timezone`)**

* Read `VPS_TIMEZONE` from `/srv/infra/.env`.  
* If empty, detect system state using `timedatectl show -p Timezone --value 2>/dev/null` or verify `/etc/timezone`.  
* If detection fails entirely, fall back safely to `UTC`.  
* Export the resulting identifier and persist it back to `/srv/infra/.env`.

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
* Before modifying config files, `archive_config_file` saves timestamped copies under `/srv/infra/.reconfig-archives/<component>/` (`chmod 700`, keeping `VPS_RECONFIG_KEEP_ARCHIVES=3`) or inline `.bak.*` (keeping `VPS_KEEP_INLINE_BACKUPS=1`), keeping live drop-in directories (`/etc/apt/apt.conf.d`, `/etc/systemd/system`, `/srv/traefik/dynamic`) clean.
* After validation succeeds, `prune_old_archives`, `safe_remove_file`, and `cleanup_post_reconfigure_summary` prune obsolete config/secret artifacts while strictly protecting persistent data (`pgdata`, Redis AOF, Pi-hole, Prometheus TSDB, OpenBot workspace, `acme.json`, `/srv/infra/.env`).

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

* Evaluates `ENABLE_HOSTNAME` (`yes | no | ask`). Displays current hostname and prompts interactively for `VPS_HOSTNAME` if empty (with `run_with_retry` validation against RFC 1123).  
* Applies hostname via `hostnamectl set-hostname "${VPS_HOSTNAME}"` (falling back to `/etc/hostname` + `hostname` inside non-systemd containers) before Tailscale connects.  
* Idempotently updates or appends the `127.0.1.1 ${VPS_HOSTNAME}` mapping in `/etc/hosts` (so `sudo` never warns about unresolvable hostnames) and persists `VPS_HOSTNAME` to `/srv/infra/.env` (`chmod 600`).

### **4\. `04_timezone_ntp.sh`**

* Invokes `resolve_vps_timezone`. Executes `timedatectl set-timezone "${VPS_TIMEZONE}"`.  
* Fallback handling: If `timedatectl` is blocked (e.g., containerized execution), creates symlink `ln -snf /usr/share/zoneinfo/${VPS_TIMEZONE} /etc/localtime` and updates `/etc/timezone`.  
* Ensures NTP synchronization via `systemctl enable --now systemd-timesyncd`.

### **5\. `05_swap.sh` & 6\. `06_disk_layout.sh` (Swap & Disk Allocation)**

* **Swap (`05_swap.sh`, `SWAP_MODE`):** Supports `full` (`1× RAM` = `8,192 MiB` / `8 GB` on an 8 GB VPS, **recommended default**), `half` (`4 GB`), `quarter` (`2 GB`), `skip`, or `ask`. Configures `/swapfile` (`chmod 600`, persistent `/etc/fstab`) and `vm.swappiness=10`.
* **100 GB Disk Budget (`06_disk_layout.sh`, `LINUX_RESERVE_GB` & `OPENBOT_DISK_GB`):**
  * **Linux `/` Reserve (`LINUX_RESERVE_GB=45`):** Reserves `45 GB` on `/` for Debian 13, Docker images/layers, PostgreSQL + `pgvector`, Redis, JEV model cache, Prometheus TSDB (`2 GB`), and `/tmp` backup staging.
  * **Host Swap (`/swapfile`):** `8 GB` allocated in `05_swap.sh` prior to disk layout.
  * **OpenBot Isolated Loop Image (`OPENBOT_DISK_GB=auto`):** When set to `auto` (default), dynamically allocates the remaining space on `/` after `LINUX_RESERVE_GB` (and the already-allocated `8 GB` `/swapfile`) — yielding `~47 GB` on a 100 GB volume (`~40–42 GB` on a ~93–95 GiB formatted VPS) — into `/var/lib/openbot-images/openbot.img` (`ext4`, mounted at `/srv/openbot/workspace`). Setting an explicit integer (e.g., `OPENBOT_DISK_GB=40`) overrides auto-calculation. If remaining free space is below `LINUX_RESERVE_GB`, aborts safely rather than starving `/`.

### **7\. `07_ssh.sh` (Admin User \-\> SSH Keys \-\> Hardening \-\> Root Lock)**

The SSH block runs in the secure order **create login user \-\> add keys to that user \-\> disable passwords \-\> lock root**, so keys never need to land in `/root/.ssh/authorized_keys`:

* **7A. Admin user (`ENABLE_ADMIN_USER`, `ADMIN_USER`, default `deploy`):** Creates the non-root user in the `sudo` and `docker` groups, writes `/etc/sudoers.d/90-vps-onboard-${ADMIN_USER}` (`0440`, `visudo -cf` validated), and sets up `/home/${ADMIN_USER}/.ssh` (`0700`) with `authorized_keys` (`0600`, `chown -R`). Keys already present in `/root/.ssh/authorized_keys` (e.g., cloud-init) are carried over. In interactive mode the username is prompted (default `deploy`). Declining falls back to `${SUDO_USER:-root}` as the key target.  
* **7B. SSH key import:** Imports GitHub public keys (`GITHUB_USER`, or interactive prompt) **directly into the selected target user's `authorized_keys`** (no second "which local user" question once the admin user is selected). Existing keys can optionally be overwritten (with timestamped backup).  
* **7C. Key-only hardening (`ENABLE_SSH_HARDENING`):** Writes `00-bootstrap-hardening.conf` (`PasswordAuthentication no`, `PubkeyAuthentication yes`), only if at least one valid key exists (anti-lockout guard), validated with `sshd -t` before reload.  
* **7D. Guarded root lock (`LOCK_ROOT_SSH`):** Only if a non-root user has at least one valid key (`ssh-rsa`, `ssh-ed25519`, `ecdsa-`...). Writes `/etc/ssh/sshd_config.d/99-vps-onboard-root.conf` (`PermitRootLogin no`), runs `sshd -t`, and only on exit code `0` reloads sshd (reverting immediately on failure). Without a verified non-root key it refuses (`LOCK_ROOT_SSH=yes`) or skips.  
* Standalone: `--only admin-user` runs 7A \+ 7D only.

### **8\. `08_network_firewall.sh`**

* Installs/connects Tailscale (using the hostname already configured in `03_hostname.sh`), optionally enables Tailscale DNS, and configures UFW allow-list rules (using `SSH_PORT` finalized in `07_ssh.sh`).

### **9\. `09_fail2ban.sh`**

* Evaluates `ENABLE_FAIL2BAN`. Installs `fail2ban`.  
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

* Verifies syntax via `fail2ban-client -t` before restarting and enabling service via `systemctl enable --now fail2ban`.

## **Phase 2 Refinements (`phases/phase2/03_traefik_hardening.sh` & `04_dns_records.sh`)**

* Non-destructive policy: Scans `/srv/traefik/conf/traefik.yml`. If marked external or pre-configured, existing entrypoints and TLS resolvers remain untouched. Generates backup `/srv/traefik/conf/traefik.yml.bak` prior to modifying managed blocks.  
* Deploys dynamic middleware `/srv/traefik/dynamic/middlewares.yml`:  
  * `tailscale-only@file`: Uses `ipAllowList` with `sourceRange: ["100.64.0.0/10", "127.0.0.1/32"]`. Blocks non-Tailscale traffic at reverse-proxy boundary.  
  * `sec-headers@file`: Enforces `HSTS`, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, and `referrerPolicy: "strict-origin-when-cross-origin"`.  
* Domain & ACME Challenge Support (`TRAEFIK_DOMAIN_MODE`, `TRAEFIK_ACME_MODE`, `TRAEFIK_DNS_PROVIDER`, `TRAEFIK_CERT_RESOLVER`):  
  * `tailscale` *(default / recommended, zero API tokens)*: Uses the node's Tailscale MagicDNS FQDN (`*.ts.net`) with Traefik's built-in `tailscale` cert resolver (`TRAEFIK_CERT_RESOLVER=tailscale`).  
  * `dns01`: Supports **Hostinger** (`HOSTINGER_API_TOKEN`) and **Cloudflare** (`CF_DNS_API_TOKEN`) DNS-01 providers, enabling Let's Encrypt wildcards and valid certificates on VPN-only endpoints without public port 80 exposure.  
  * `http01`: Standard automated Let's Encrypt challenge on ports 80/443.  
* Automatic Tailscale DNS A Records (`04_dns_records.sh`, `--only dns-records` / `ENABLE_DNS_AUTO_RECORDS`): Idempotently upserts Tailscale CGNAT `A` records (`traefik`, `pihole`, `windmill`) via the Hostinger or Cloudflare API and tracks state via `.dns-records-synced`.  
* Internal Metrics Entrypoint: New Traefik scaffolds expose `metrics.prometheus` on internal entrypoint `:8082` and attach to `internal-net` (zero public port `8082` exposure) for scraping by Prometheus.
* Tailscale-Gated Dashboard Routing: When `TRAEFIK_DASHBOARD_DOMAIN` is non-empty, newly scaffolded `/srv/traefik/docker-compose.yml` registers `traefik-dashboard` (`Host(\`${TRAEFIK_DASHBOARD_DOMAIN}\`)` -> `api@internal` on `websecure`) protected by `tailscale-only@file,sec-headers@file`.

## **Phase 3: Core Data & Infra Services (`phases/phase3/`)**

*(Portainer omitted).*

### **1\. `01_postgres_pgvector.sh` (`/srv/data/postgres`)**

* **100% `.env`-Driven & Network-Isolated:** Image (`POSTGRES_IMAGE`), memory/swap limits (`POSTGRES_MEM_LIMIT`, `POSTGRES_SWAP_ADD` via `calc_memswap_limit`, `cpus` unset), PostgreSQL tuning parameters, and default embedding metadata (`JEV_MODEL_ID`, `JEV_EMBEDDING_DIM`) come exclusively from `/srv/infra/.env` -> `/srv/data/postgres/.env` (`chmod 600`). Bound strictly to `internal-net` with **zero `ports:`** bindings and **zero Traefik labels**.  
* **Automated Storage:** Persists `/srv/data/postgres/pgdata`.  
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
  * Uses `CREATE ROLE` / `ALTER ROLE ... LOGIN PASSWORD` (SQL-escaped) and re-applies live against a running `postgres` container (mirrored by consumer reconciliation in `01_windmill.sh`, `03_openbot.sh`, and `04_prometheus_observability.sh`) so credentials stay synchronized.  
  * Executes `CREATE EXTENSION IF NOT EXISTS vector;` across both application databases (`pgcrypto`, `uuid-ossp`, `pg_trgm` also enabled on `${WINDMILL_DB_NAME}`).  
* **Model-Versioned `pgvector` & Hybrid Search Schema Readiness (`initdb/02-jev-hybrid-schema.sh` + live idempotent apply):**  
  * **Zero Silent Vector-Space Mixing:** Creates foundation table `jev_memory_chunks` in `${APP_DB_NAME}` (owned by `${APP_DB_USER}`) using an untyped `embedding vector` column paired with mandatory `model_id TEXT NOT NULL`, `embedding_dim INTEGER NOT NULL`, and `CHECK (embedding IS NULL OR vector_dims(embedding) = embedding_dim)`.  
  * **Swappable Partial HNSW Index:** Builds a partial functional HNSW cosine index scoped to the active `.env` model and dimension (`USING hnsw ((embedding::vector(${JEV_EMBEDDING_DIM})) vector_cosine_ops) WHERE model_id = '${JEV_MODEL_ID}' AND embedding_dim = ${JEV_EMBEDDING_DIM}`). When `JEV_MODEL_ID` or `JEV_EMBEDDING_DIM` is changed in `/srv/infra/.env` and `--only postgres` is re-run, a new partial HNSW index is created idempotently for the new `(model_id, embedding_dim)` pair while existing rows remain intact for background incremental re-indexing via Windmill (`WHERE model_id <> $active_model OR embedding_dim <> $active_dim`).  
  * **Hybrid Vector + Lexical (`tsvector`/GIN) + Metadata Filtering Pattern:** Pairs dense cosine similarity with a stored generated `content_tsv tsvector GENERATED ALWAYS AS (to_tsvector('simple', coalesce(content, ''))) STORED` column (`GIN` indexed) and structured metadata filters (`source`, `project_slug`, `agent_id`, `created_at`, `metadata JSONB` with `jsonb_path_ops` `GIN` index) combined via Reciprocal Rank Fusion (RRF):
    ```sql
    -- Reference Hybrid RRF Query (Dense pgvector + Lexical FTS + Metadata Filter)
    WITH dense AS (
      SELECT id, row_number() OVER (
        ORDER BY (embedding::vector(:jev_dim)) <=> (:query_vec)::vector(:jev_dim)
      ) AS r_dense
      FROM jev_memory_chunks
      WHERE model_id = :jev_model_id
        AND embedding_dim = :jev_dim
        AND (:project_slug IS NULL OR project_slug = :project_slug)
      ORDER BY (embedding::vector(:jev_dim)) <=> (:query_vec)::vector(:jev_dim)
      LIMIT 40
    ),
    lexical AS (
      SELECT id, row_number() OVER (
        ORDER BY ts_rank_cd(content_tsv, websearch_to_tsquery('simple', :query_text)) DESC
      ) AS r_lex
      FROM jev_memory_chunks
      WHERE content_tsv @@ websearch_to_tsquery('simple', :query_text)
        AND (:project_slug IS NULL OR project_slug = :project_slug)
      ORDER BY ts_rank_cd(content_tsv, websearch_to_tsquery('simple', :query_text)) DESC
      LIMIT 40
    )
    SELECT c.*,
           coalesce(1.0 / (60 + d.r_dense), 0.0) + coalesce(1.0 / (60 + l.r_lex), 0.0) AS rrf_score
    FROM dense d
    FULL OUTER JOIN lexical l USING (id)
    JOIN jev_memory_chunks c USING (id)
    ORDER BY rrf_score DESC
    LIMIT 10;
    ```
  * **Future Footprint Optimizations (MRL & Quantization):** On the 8 GB RAM / 100 GB disk VPS, index memory and disk footprint can be reduced without schema redesign by: (1) **Matryoshka Representation Learning (MRL)** truncation — setting `JEV_EMBEDDING_DIM` to a smaller prefix slice (e.g., `512` or `256`) supported by MRL-trained models, and/or (2) **`pgvector` Quantization** — indexing with scalar `halfvec` (`float16`, 50% RAM reduction) or `int8`/binary quantization (`bit` + Hamming re-rank) when corpus scale warrants it.

### **2\. `02_redis.sh` (`/srv/data/redis`)**

* Image: `redis:7-alpine`.  
* Network Isolation: Bound exclusively to `internal-net`. Zero published host ports.  
* Memory Guards: Limits set to `mem_limit: 382m`, `memswap_limit: 510m`. Command sets runtime limits: `--maxmemory 256mb --maxmemory-policy allkeys-lru --requirepass "${REDIS_PASSWORD}"`.  
* Storage: Persistent AOF volume mapped to `/srv/data/redis/data`.

### **3\. `03_pihole.sh` (`/srv/infra/pihole`)**

* IP Guard: Executes `tailscale ip -4` dynamically. Verifies the retrieved IP matches RFC 6598 CGNAT pattern `^100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.`. If unverified or missing, halts with diagnostic error; never binds DNS to `0.0.0.0`.  
* Port Binding: Binds strictly to `${TAILSCALE_IP}:53:53/tcp` and `${TAILSCALE_IP}:53:53/udp`.  
* Edge Ingress: UI published via Traefik labels protected by `tailscale-only@file` and `sec-headers@file`.  
* Upstream DNS: Configures upstream resolvers to Cloudflare (`1.1.1.1`) and Quad9 (`9.9.9.9`).

### **4\. `04_prometheus_observability.sh` (`/srv/infra/prometheus`)**

* **Split-Retention Architecture:** Deploys lean Prometheus + 4 exporters (`node_exporter`, `cadvisor`, `postgres_exporter`, `redis_exporter`) on the VPS with short local TSDB retention (`PROMETHEUS_RETENTION_TIME=3d`, `PROMETHEUS_RETENTION_SIZE=2GB`, `--storage.tsdb.wal-compression`) and `60s` scrape interval (`15s` timeout). Grafana is **not** deployed on the VPS; long-term retention (`30d–180d+`) and dashboards run on the user's local PC via `remote_write` over Tailscale.
* **Missing `.env` Receiver Variable Prompt Fallback:**
  * Evaluates `PROMETHEUS_REMOTE_WRITE_ENABLED`.
  * If enabled and `PROMETHEUS_REMOTE_WRITE_URL` is undeclared or empty in `/srv/infra/.env`:
    * In interactive mode (`is_interactive`), prompts the user for the local PC receiver URL (and optional Basic Auth username/password) and persists them to `/srv/infra/.env` (`chmod 600`).
    * In `--non-interactive`, `--dry-run`, or if left blank, safely skips `remote_write` without failing or hanging stdin.
* **Strict Security & Resource Constraints:**
  * Exporters (`node_exporter`, `cadvisor` with `--housekeeping_interval=60s`, `postgres_exporter` using read-only `pg_monitor` role, `redis_exporter`) attach **only** to `internal-net` with zero `ports:` bindings.
  * Prometheus attaches to `internal-net` and optionally binds `${TAILSCALE_IP}:9090:9090` only when `PROMETHEUS_BIND_TAILSCALE_PORT=true` AND `TAILSCALE_IP` passes RFC 6598 `100.64.0.0/10` validation (aborts rather than binding `0.0.0.0:9090`).
  * Every container defines explicit `mem_limit`, `memswap_limit` (`mem_limit + swap_add`), and `TZ=${VPS_TIMEZONE}`, with **no `cpus` cap**.

## **Phase 4: Application & AI Stack (`phases/phase4/`)**

### **1\. `01_windmill.sh` (`/srv/windmill`)**

* Architecture: Deploys Windmill Server, 1 Windmill Worker (`NUM_WORKERS=1`), and optional language server `windmill_lsp`.  
* Internal Database Routing & Live Reconcile: Connects directly via internal Docker network (`postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable`) and reconciles `WINDMILL_DB_USER`, `windmill_user`, `windmill_admin` (`BYPASSRLS`), database ownership, and extensions on the running `postgres` container before `compose up`.  
* Ingress Control: Traefik routes administrative UI to `${WINDMILL_DOMAIN}` governed by `tailscale-only@file`. If `WINDMILL_PUBLIC_WEBHOOKS=true`, generates isolated route for `/api/w/*/jobs/run/*` bypassing IP restriction for webhook consumers while leaving UI secured.

### **2\. `02_jev_embeddings.sh` (`/srv/data/jev`)**

* **Durable Architectural Pattern, Swappable Runtime/Model:** Treats local CPU embedding inference feeding `PostgreSQL` + `pgvector` over `internal-net` (for Windmill background indexing, semantic deduplication/clustering, and OpenBot long-term memory) as a stable service contract while keeping the container image (default `ghcr.io/huggingface/text-embeddings-inference:cpu-1.9`, with automatic migration from legacy `:cpu-1.5`/`:cpu-1.6`), model ID, vector dimension, port, thread cap, and memory limits **100% `.env`-driven** (zero hardcoded model names, dimensions, or resource limits in Bash scripts or `docker-compose.yml`).  
* **OpenAI-Compatible Internal Contract & Health:** Binds `HOSTNAME: 0.0.0.0`, exposes `POST http://jev_embeddings:${JEV_PORT}/v1/embeddings` on `internal-net` (default `JEV_PORT=8080`), configures a `/health` container healthcheck, and detects crash-loops in `jev_check()`. Consumers (`openbot` and Windmill jobs) read `JEV_MODEL_ID`, `JEV_EMBEDDING_DIM`, and `JEV_PORT` from `.env` so model upgrades require only `.env` updates and incremental re-indexing.  
* **Strict Security & 8 GB RAM Discipline:**  
  * Zero `ports:` bindings and zero Traefik labels (`internal-net` only).  
  * Explicit `mem_limit` (`JEV_MEM_LIMIT`, default `1024m`) and `memswap_limit` (`calc_memswap_limit "$JEV_MEM_LIMIT" "$JEV_SWAP_ADD"`, default `1536m`), with **`cpus` unset** (no service defines a `cpus` cap unless `OPENBOT_CPUS` is explicitly set).  
  * CPU thread contention controlled via `OMP_NUM_THREADS=${JEV_THREADS}` (default `2`).  
  * Persistent weights cache mounted at `/srv/data/jev/models:/data` for clean, idempotent model swaps (excluded from Phase 5 R2 backups while `/srv/data/jev/docker-compose.yml` is included).

### **3\. `03_openbot.sh` (`/srv/openbot`)**

* Downloads the official `nightly-labs/openbot` seccomp profile (`OPENBOT_SECCOMP_URL`) into `/srv/openbot/seccomp.json` and enforces `security_opt` (`seccomp=/srv/openbot/seccomp.json`, `no-new-privileges:true`), `shm_size: 1g`, and `stop_grace_period: 60s`.  
* Mounts `/srv/openbot/workspace/data:/data` (owned by `UID:GID 1000:1000` for the non-root container) and `/srv/openbot/workspace:/workspace`, so all OpenBot data and workspaces sit inside the dedicated Phase 1 `openbot.img` loop disk under a single hard disk ceiling. When Phase 6 Google Drive mount is active and `GDRIVE_BIND_OPENBOT=true`, also binds `${GDRIVE_MOUNT_PATH}:/workspace/gdrive:rslave`.  
* Server Import (`ENABLE_OPENBOT_IMPORT`, `OPENBOT_IMPORT_SOURCE`): Optionally stages and imports an existing OpenBot server archive/folder (local path, HTTP(S) URL, or `curl` command) into the container after startup.  
* Resource Governance:  
  * **`openbot`:** Single container capped at `mem_limit: 4g` (4 GB max RAM) and `memswap_limit: 6g` (`4g` RAM \+ `2g` max swap cushion). Uncapped CPU by default (`OPENBOT_CPUS` empty).  
* Inter-service Integration & Live DB Reconcile: Connects over `internal-net` to PostgreSQL (`${APP_DB_NAME}`), Redis (`/1`), and the `.env`-configured JEV endpoint (`http://jev_embeddings:${JEV_PORT}/v1/embeddings` with `EMBEDDINGS_MODEL=${JEV_MODEL_ID}` and `EMBEDDINGS_DIM=${JEV_EMBEDDING_DIM}`). Reconciles `APP_DB_USER`, password, `APP_DB_NAME` ownership, and `vector` extension on the running `postgres` container before `compose up`.  
* Post-start Authentication: Offers to run `docker exec -it openbot openbot login` interactively (or prints the command in non-interactive runs).

## **Phase 6: Optional Interactive Agents CLI & Google Drive Mount (`phases/phase6/`)**

Executed as the **final step** of `install.sh` (after Phase 5 backups) so host hardening, Docker, data services, and backups are already in place before optional interactive developer tooling is offered:

### **1\. `01_agents_cli.sh`**

* **Pure Automated Install Auto-Skip:**
  * Running `install.sh --non-interactive` automatically skips Phase 6 without prompting or hanging (defaults `ENABLE_AGENTS_CLI=ask` and `INSTALL_CLI_*=ask` to `No`).
  * Passing `--skip-agents-cli` unconditionally skips Phase 6 even if `ENABLE_AGENTS_CLI=yes` in `/srv/infra/.env` (ensuring pure automated/headless installs never block on interactive installers).
  * Setting `ENABLE_AGENTS_CLI=no` in `/srv/infra/.env` disables Phase 6 persistently.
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
  * User-scoped CLIs (`agy`, `claude`, `herdr`, `tokless`) install under the provisioned non-root `ADMIN_USER` (e.g., `deploy` if it exists, otherwise `root`) with `$HOME/.local/bin` idempotently ensured on `PATH` in `~/.bashrc` and `~/.profile`.
  * Runs with TTY attached when interactive so any tool-specific interactive onboarding prompts work seamlessly.
  * Selectable standalone via `--phase 6` or `--only agents-cli` (aliases: `cli`, `agents`).

### **2\. `02_gdrive_mount.sh`**

* Evaluates `ENABLE_GDRIVE_MOUNT` (`yes | no | ask`). Installs `rclone` and `fuse3`, configures remote `${GDRIVE_REMOTE_NAME}` (default `gdrive`) scoped to subfolder `${GDRIVE_REMOTE_FOLDER}` (default `.agents`) using optional `GDRIVE_CLIENT_ID`/`GDRIVE_CLIENT_SECRET`/`GDRIVE_RCLONE_TOKEN` or interactive OAuth.
* Deploys a persistent systemd service mounting `${GDRIVE_REMOTE_NAME}:${GDRIVE_REMOTE_FOLDER}` to `${GDRIVE_MOUNT_PATH}` (default `/srv/gdrive`) with VFS caching (`GDRIVE_VFS_CACHE_MAX_SIZE=2G`, `GDRIVE_VFS_CACHE_MAX_AGE=24h`).
* When `GDRIVE_BIND_OPENBOT=true`, binds `${GDRIVE_MOUNT_PATH}:/workspace/gdrive:rslave` into OpenBot and restarts the container. Selectable standalone via `--phase 6 --only gdrive` (aliases: `rclone`, `drive`).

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
      JEV_MODEL_ID: ${JEV_MODEL_ID}
      JEV_EMBEDDING_DIM: ${JEV_EMBEDDING_DIM}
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
      WEBPASSWORD: ${PIHOLE_WEBPASSWORD}
      PIHOLE_DNS_: "${PIHOLE_UPSTREAM_DNS_1};${PIHOLE_UPSTREAM_DNS_2}"
      DNSMASQ_LISTENING: all
    volumes:
      - ./etc-pihole:/etc/pihole
      - ./etc-dnsmasq.d:/etc/dnsmasq.d
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${PIHOLE_MEM_LIMIT}
    memswap_limit: ${PIHOLE_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.pihole.rule=Host(`${PIHOLE_DOMAIN}`)"
      - "traefik.http.routers.pihole.entrypoints=websecure"
      - "traefik.http.routers.pihole.tls.certresolver=letsencrypt"
      - "traefik.http.routers.pihole.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.pihole.loadbalancer.server.port=80"

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.4 Windmill (`/srv/windmill/docker-compose.yml`)**

```
services:
  windmill_server:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_server
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      DATABASE_URL: postgres://${WINDMILL_DB_USER}:${WINDMILL_DB_PASSWORD}@postgres:5432/${WINDMILL_DB_NAME}?sslmode=disable
      WM_BASE_URL: https://${WINDMILL_DOMAIN}
      MODE: server
    networks:
      - traefik-net
      - internal-net
    mem_limit: ${WINDMILL_SERVER_MEM_LIMIT}
    memswap_limit: ${WINDMILL_SERVER_MEMSWAP_LIMIT}
    labels:
      - "traefik.enable=true"
      - "traefik.docker.network=${TRAEFIK_NET_NAME}"
      - "traefik.http.routers.windmill-admin.rule=Host(`${WINDMILL_DOMAIN}`)"
      - "traefik.http.routers.windmill-admin.entrypoints=websecure"
      - "traefik.http.routers.windmill-admin.tls.certresolver=letsencrypt"
      - "traefik.http.routers.windmill-admin.middlewares=tailscale-only@file,sec-headers@file"
      - "traefik.http.services.windmill.loadbalancer.server.port=8000"

  windmill_worker:
    image: ${WINDMILL_IMAGE}
    container_name: windmill_worker
    restart: unless-stopped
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

  windmill_lsp:
    image: ghcr.io/windmill-labs/windmill-lsp:latest
    container_name: windmill_lsp
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
    networks:
      - internal-net
    mem_limit: ${WINDMILL_LSP_MEM_LIMIT}
    memswap_limit: ${WINDMILL_LSP_MEMSWAP_LIMIT}

networks:
  traefik-net:
    external: true
    name: ${TRAEFIK_NET_NAME}
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.5 JEV Local Embeddings (`/srv/data/jev/docker-compose.yml`)**

```yaml
services:
  jev_embeddings:
    image: ${JEV_IMAGE}
    container_name: jev_embeddings
    restart: unless-stopped
    environment:
      TZ: ${VPS_TIMEZONE}
      HOSTNAME: 0.0.0.0
      MODEL_ID: ${JEV_MODEL_ID}
      EMBEDDING_DIM: ${JEV_EMBEDDING_DIM}
      PORT: "${JEV_PORT}"
      OMP_NUM_THREADS: ${JEV_THREADS}
    volumes:
      - ./models:/data
    networks:
      - internal-net
    mem_limit: ${JEV_MEM_LIMIT}
    memswap_limit: ${JEV_MEMSWAP_LIMIT}
    healthcheck:
      test: ["CMD-SHELL", "curl -fsS http://127.0.0.1:${JEV_PORT}/health >/dev/null || wget -qO- http://127.0.0.1:${JEV_PORT}/health >/dev/null"]
      interval: 30s
      timeout: 5s
      retries: 5
      start_period: 60s

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.6 OpenBot (`/srv/openbot/docker-compose.yml`)**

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
      EMBEDDINGS_URL: http://jev_embeddings:${JEV_PORT}/v1/embeddings
      EMBEDDINGS_MODEL: ${JEV_MODEL_ID}
      EMBEDDINGS_DIM: ${JEV_EMBEDDING_DIM}
      GIT_AUTHOR_NAME: ${OPENBOT_GIT_NAME}
      GIT_AUTHOR_EMAIL: ${OPENBOT_GIT_EMAIL}
    volumes:
      - /srv/openbot/workspace/data:/data
      - /srv/openbot/workspace:/workspace
      # Optional (added when Phase 6 GDrive mount is active and GDRIVE_BIND_OPENBOT=true):
      # - /srv/gdrive:/workspace/gdrive:rslave
    networks:
      - internal-net
    mem_limit: ${OPENBOT_MEM_LIMIT}
    memswap_limit: ${OPENBOT_MEMSWAP_LIMIT}

networks:
  internal-net:
    external: true
    name: ${INTERNAL_NET_NAME}
```

## **5.7 Prometheus \+ Exporters (`/srv/infra/prometheus/docker-compose.yml` & `prometheus.yml`)**

```yaml
services:
  prometheus:
    image: ${PROMETHEUS_IMAGE}
    container_name: prometheus
    restart: unless-stopped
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
    networks:
      - internal-net
    mem_limit: ${PROMETHEUS_MEM_LIMIT}
    memswap_limit: ${PROMETHEUS_MEMSWAP_LIMIT}
    # Optional (only when PROMETHEUS_BIND_TAILSCALE_PORT=true):
    # ports:
    #   - "${TAILSCALE_IP}:9090:9090"

  node_exporter:
    image: ${NODE_EXPORTER_IMAGE}
    container_name: node_exporter
    restart: unless-stopped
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
    environment:
      TZ: ${VPS_TIMEZONE}
    command:
      - "--housekeeping_interval=60s"
      - "--docker_only=true"
      - "--disable_metrics=percpu,sched,tcp,udp,disk,diskIO,hugetlb,referenced_memory,cpu_topology,resctrl"
    volumes:
      - /:/rootfs:ro
      - /var/run:/var/run:ro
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

1. During setup (`01_restic_setup.sh`), checks `/srv/infra/.env` for `R2_ACCOUNT_ID`, `R2_BUCKET`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, and `RESTIC_PASSWORD`; in interactive mode prompts for any missing values (masking secrets via `prompt_secret_or_env`) and persists them to `/srv/infra/.env` (`chmod 600`). At runtime, `run-backup.sh` imports `/srv/infra/.env` via `load_env_file` and verifies R2 credentials.  
2. Exports AWS S3 API variables for Cloudflare R2 compatibility:  
   * `AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID}"`  
   * `AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY}"`  
   * `RESTIC_REPOSITORY="s3:https://${R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${R2_BUCKET}"`  
   * `RESTIC_PASSWORD="${RESTIC_PASSWORD}"`  
3. Initializes temporary staging mount `/tmp/vps-backup-staging` (`chmod 700`, trapped for automatic cleanup on script exit).  
4. Dumps entire database cluster via streaming command:

```
docker exec postgres pg_dumpall -U "${POSTGRES_SUPERUSER}" --clean --if-exists > /tmp/vps-backup-staging/pg_dumpall.sql
```

5. Executes encrypted, deduplicated restic backup tagged by GFS tier (`daily`, `weekly`, `monthly`) targeting state files:  
   * Included: `/tmp/vps-backup-staging/pg_dumpall.sql`, `/srv/infra/.env`, `/srv/traefik/.env`, `/srv/traefik/acme/acme.json`, `/srv/traefik/conf`, `/srv/traefik/dynamic`, `/srv/infra/pihole/etc-pihole`, `/srv/infra/pihole/etc-dnsmasq.d`, `/srv/infra/prometheus/prometheus.yml`, `/srv/infra/prometheus/docker-compose.yml`, `/srv/data/jev/docker-compose.yml`, `/etc/docker/daemon.json`, `/etc/fstab`, and `/etc/fail2ban/jail.d`.  
   * Explicitly Excluded: `/srv/openbot` (ephemeral workspace code), `/srv/data/jev/models` (re-downloadable weights), `/srv/data/redis` (ephemeral caching), `/srv/infra/prometheus/data` (short-retention TSDB blocks), and `/var/lib/docker`.  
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

# 1. Export Cloudflare R2 & Restic environment
export RESTIC_REPOSITORY="s3:https://<R2_ACCOUNT_ID>.r2.cloudflarestorage.com/<R2_BUCKET>"
export AWS_ACCESS_KEY_ID="<R2_ACCESS_KEY_ID>"
export AWS_SECRET_ACCESS_KEY="<R2_SECRET_ACCESS_KEY>"
export RESTIC_PASSWORD="<RESTIC_PASSWORD>"

# 2. Restore latest snapshot to temporary staging area
mkdir -p /tmp/restore
restic restore latest --target /tmp/restore

# 3. Restore secrets, configuration files, and certificates with strict permissions
install -m 600 /tmp/restore/srv/infra/.env /srv/infra/.env
install -m 600 /tmp/restore/srv/traefik/acme/acme.json /srv/traefik/acme/acme.json
cp -a /tmp/restore/srv/traefik/conf/. /srv/traefik/conf/
cp -a /tmp/restore/srv/traefik/dynamic/. /srv/traefik/dynamic/
cp -a /tmp/restore/srv/infra/pihole/etc-dnsmasq.d/. /srv/infra/pihole/etc-dnsmasq.d/
mkdir -p /srv/infra/prometheus/data /srv/data/jev/models
cp -a /tmp/restore/srv/infra/prometheus/prometheus.yml /srv/infra/prometheus/prometheus.yml
cp -a /tmp/restore/srv/infra/prometheus/docker-compose.yml /srv/infra/prometheus/docker-compose.yml
cp -a /tmp/restore/srv/data/jev/docker-compose.yml /srv/data/jev/docker-compose.yml

# 4. Bring up core data layer & ingest database dump
docker compose -f /srv/data/postgres/docker-compose.yml up -d
echo "Waiting for postgres to become healthy..."
docker compose -f /srv/data/postgres/docker-compose.yml exec -T postgres sh -c 'until pg_isready -U postgres; do sleep 2; done'
cat /tmp/restore/tmp/vps-backup-staging/pg_dumpall.sql | docker exec -i postgres psql -U postgres

# 5. Bring up remaining infrastructure and application stacks
docker compose -f /srv/traefik/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/pihole/docker-compose.yml up -d --force-recreate
docker compose -f /srv/infra/prometheus/docker-compose.yml up -d
docker compose -f /srv/data/redis/docker-compose.yml up -d
docker compose -f /srv/windmill/docker-compose.yml up -d
docker compose -f /srv/data/jev/docker-compose.yml up -d
docker compose -f /srv/openbot/docker-compose.yml up -d

# 6. Cleanup
rm -rf /tmp/restore
echo "Disaster recovery restore completed successfully."
```

# **7\. Debian 13 Docker Test Plan (`tests/test_in_docker.sh` Extensions)**

The automated containerized verification script executes inside a standard `debian:13` container to validate the end-to-end framework prior to host deployment.

## **7.1 Configuration & Override Verification**

* **Test Case 1.1 (Parser Security):** Feeds malformed configurations, trailing inline comments, and syntax variants to `load_env_file`. Asserts that no variable content executes as shell code and variable names strictly match `^[A-Za-z_][A-Za-z0-9_]*$`.  
* **Test Case 1.2 (Prompt Overrides & Swap/Disk Defaults):** Validates that in `--non-interactive` mode, unset prompt variables fall back to safe defaults, while explicit declarations (`ENABLE_ADMIN_USER=yes`, `SWAP_MODE=full`) bypass prompts without hanging standard input; verifies `05_swap.sh` supports `full` (`8192 MiB`), `half` (`4096 MiB`), and `quarter` (`2048 MiB`), and `06_disk_layout.sh` computes `OPENBOT_DISK_GB=auto` cleanly after reserving `LINUX_RESERVE_GB=45`.
* **Test Case 1.3 (Interactive Retry-on-Failure):** Validates that `run_with_retry` prompts to retry on failure in interactive mode (including recovering from a misspelled GitHub username during SSH key import on the second attempt), while `--non-interactive` exits gracefully after a single failed attempt without prompting or hanging.

## **7.2 Timezone & OS Fallback Verification**

* **Test Case 2.1 (Explicit Timezone):** Validates that `VPS_TIMEZONE=America/Sao_Paulo` configures the host time correctly.  
* **Test Case 2.2 (Fallback Logic):** Unsets `VPS_TIMEZONE`, executes `resolve_vps_timezone`, and verifies that `/etc/timezone` or system defaults are read accurately without defaulting to UTC unless completely undefined.

## **7.3 Phase 1 Host Hardening Verification**

* **Test Case 3.1 (Admin User Provisioning):** Asserts creation of `ADMIN_USER` *before* any SSH key import (Suite C1), confirms presence in `/etc/sudoers.d/`, validates group memberships (`sudo`, `docker`), and that GitHub keys land in `/home/${ADMIN_USER}/.ssh/authorized_keys` (not `/root`).  
* **Test Case 3.2 (SSH Root Lockdown Guard):** Simulates empty authorized keys; asserts the Phase 1 SSH block (`07_ssh.sh`, also reachable via `--only admin-user`) refuses to set `PermitRootLogin no`. Simulates valid key configuration; verifies `sshd -t` passes and root login is disabled.  
* **Test Case 3.2b (System APT Update & Upgrade):** Validates `01_apt_upgrade.sh` runs `apt-get update` and `apt-get upgrade`, writes `$APT_UPGRADE_STAMP`, and skips idempotently (`[OK]`) on re-run when no packages are upgradable.  
* **Test Case 3.3 (Debian 13 Unattended Upgrades):** Validates package installation and asserts `/etc/apt/apt.conf.d/52vps-onboard-security` matches Trixie distribution codename formats.  
* **Test Case 3.4 (Fail2ban Configuration):** Validates that `/etc/fail2ban/jail.d/sshd.local` uses `backend = systemd` and `fail2ban-client -t` passes cleanly, confirming `100.64.0.0/10` is whitelisted.
* **Test Case 3.5 (Hostname & `/etc/hosts` Sync):** Validates RFC 1123 hostname validation with interactive retry on invalid input, updates `/etc/hostname` and `127.0.1.1` in `/etc/hosts` without duplicates, persists `VPS_HOSTNAME` to `.env` (`chmod 600`), and skips idempotently (`[OK]`) on re-run.

## **7.4 Compose Topology & Resource Limit Verification**

* **Test Case 4.1 (Compose Syntax & Schema):** Executes `docker compose config` across all modules (`/srv/data/postgres`, `/srv/data/redis`, `/srv/infra/pihole`, `/srv/windmill`, `/srv/data/jev`, `/srv/openbot`). Asserts zero YAML schema errors.  
* **Test Case 4.2 (Zero Public DB/JEV Exposure & No CPU Caps):** Parses compiled configuration for `postgres`, `redis`, and `jev_embeddings`. Asserts `ports:` definitions and Traefik labels do not exist, and confirms `cpus:` is unset on `postgres` and `jev_embeddings`.  
* **Test Case 4.3 (Strict Pi-hole Binding):** Tests binding resolution with mock `TAILSCALE_IP=100.80.90.100`. Asserts port maps strictly to `100.80.90.100:53:53`. Runs secondary test with unset `TAILSCALE_IP` and verifies deployment aborts rather than binding `0.0.0.0:53`.  
* **Test Case 4.4 (Memory & Swap Ceiling Math):** Evaluates all compiled containers. Confirms exact formula equivalence: `memswap_limit == mem_limit + SWAP_ADD` across every service definition.  
* **Test Case 4.5 (OpenBot Resource Caps):** Asserts that `openbot` enforces `mem_limit: 4g` (`4096 MiB`), `memswap_limit: 6g` (`6144 MiB`), and has no CPU limit assigned by default.  
* **Test Case 4.6 (Traefik Middleware Isolation):** Confirms that all internal UIs (`traefik-dashboard` when `TRAEFIK_DASHBOARD_DOMAIN` is configured, `pihole`, `windmill-admin`) register the `tailscale-only@file` middleware label.
* **Test Case 4.7 (Prometheus + Exporters Topology & Constraints):** Verifies `/srv/infra/prometheus/{docker-compose.yml,prometheus.yml,.env}` schema, `60s` scrape interval, `3d`/`2GB`/`--storage.tsdb.wal-compression` retention flags, `--housekeeping_interval=60s` on `cadvisor`, read-only `pg_monitor` role in `postgres/initdb/01-init-databases.sh`, zero `ports:` on exporters, no `cpus:` limits on Prometheus/exporters, and `memswap_limit == mem_limit + SWAP_ADD` across all 5 containers.
* **Test Case 4.8 (Strict Tailscale 9090 Binding Guard):** With `PROMETHEUS_BIND_TAILSCALE_PORT=true`, verifies deployment aborts non-zero if `TAILSCALE_IP` is unset/invalid and binds strictly to `${TAILSCALE_IP}:9090:9090` when valid.
* **Test Case 4.9 (`remote_write` Missing `.env` Prompt Fallback):** Validates that `--non-interactive` with `PROMETHEUS_REMOTE_WRITE_ENABLED=yes` and empty `PROMETHEUS_REMOTE_WRITE_URL` safely skips `remote_write`; `--force-interactive` prompts for the local PC URL, persists it to `/srv/infra/.env` (`chmod 600`), and writes `remote_write:` to `prometheus.yml`; pre-configured Basic Auth writes a `chmod 600` `remote_write_password` file.
* **Test Case 4.10 (JEV `.env` Swappability, Legacy Migration & Model-Versioned `pgvector` Hybrid Schema):** Overrides `JEV_IMAGE`, `JEV_MODEL_ID`, `JEV_EMBEDDING_DIM` (e.g., `512`), `JEV_PORT`, `JEV_THREADS`, `JEV_MEM_LIMIT`, and `JEV_SWAP_ADD` via `.env`; verifies automatic migration from legacy `:cpu-1.5` to `:cpu-1.9`, zero hardcoded model/dimension/port/limit literals in `02_jev_embeddings.sh` or `/srv/data/jev/docker-compose.yml`, OpenBot/Postgres receiving overridden `JEV_*` settings, and `jev_memory_chunks` with `model_id` + `embedding_dim` check constraints, partial HNSW cosine index, and `tsvector` `GIN` hybrid search index.
* **Test Case 4.11 (DNS Auto-Sync & OpenBot Import):** Verifies Hostinger & Cloudflare Tailscale DNS A-record upsert (`04_dns_records.sh`) with idempotent `.dns-records-synced` skips, and OpenBot server import staging (`03_openbot.sh`, path/URL/curl).

## **7.5 Phase 5 Backup, GFS Timers & Free-Tier Cap Verification**

* **Test Case 5.1 (Mock Snapshot Execution & Interactive R2 Auth):** Mounts mock S3 storage endpoint; validates interactive R2 credential prompting & persistence (`chmod 600`), GFS `vps-backup-{daily,weekly,monthly}.{service,timer}` deployment, and `run-backup.sh` generating and encrypting `pg_dumpall.sql`.  
* **Test Case 5.2 (Exclusion Policy):** Confirms `/srv/openbot`, `/srv/data/jev/models`, `/srv/data/redis`, and `/srv/infra/prometheus/data` are omitted from the snapshot index.  
* **Test Case 5.3 (4 GiB → 3 GiB Monthly Cap Guard):** Feeds a mock `restic stats` response exceeding `R2_MAX_GB=4` GiB. Asserts that `run-backup.sh` prunes oldest monthly snapshots down to `R2_PRUNE_TARGET_GB=3` GiB while preserving daily/weekly snapshots and logging alerts.
* **Test Case 5.4 (Prometheus & JEV Config Backup Inclusion):** Confirms `/srv/infra/.env`, `/srv/data/jev/docker-compose.yml`, `/srv/infra/prometheus/prometheus.yml`, and `/srv/infra/prometheus/docker-compose.yml` are included in the snapshot index while `/srv/data/jev/models` weights and `/srv/infra/prometheus/data` TSDB blocks are excluded.

## **7.6 Phase 6 Agents CLI, Google Drive Mount & Reconfiguration Verification**

* **Test Case 6.1 (Pure Automated Skip):** Verifies that `--non-interactive` (default `ENABLE_AGENTS_CLI=ask`), `--skip-agents-cli` (even when `ENABLE_AGENTS_CLI=yes` and `INSTALL_CLI_*=yes`), and `ENABLE_AGENTS_CLI=no` all skip Phase 6 cleanly without invoking any CLI installer or hanging stdin.
* **Test Case 6.2 (Interactive Per-Tool Select/Skip & Idempotency):** Using mocked `CLI_*_INSTALL_CMD` commands and `--force-interactive`, verifies opting into Phase 6 prompts individually for `Agy`, `Codex`, `ClaudeCode`, `herdr`, and `tokless`, installs only the selected tools, skips declined tools, and logs `[OK]` on idempotent re-run when a tool binary is already present.
* **Test Case 6.3 (Google Drive FUSE Mount & OpenBot Bind):** Validates `02_gdrive_mount.sh` rclone configuration, systemd mount unit generation, and `/workspace/gdrive:rslave` bind integration in OpenBot.
* **Test Case 6.4 (Interactive Reconfiguration & Safe Archive Cleanup):** Verifies `[OK]` → `[y/N]` reconfigure prompts across phases, archiving under `/srv/infra/.reconfig-archives/` (`VPS_RECONFIG_KEEP_ARCHIVES=3`), inline backup pruning, and zero data loss on persistent volumes.

