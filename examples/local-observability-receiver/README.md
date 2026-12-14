# Local PC Observability Receiver (Prometheus `remote_write` + Grafana)

Run this stack on your **local PC** (Linux, macOS, or Windows/WSL2) to receive metrics pushed over Tailscale from the VPS Prometheus collector (`phases/phase3/04_prometheus_observability.sh`) and store them with long-term retention (`90d` / `20 GB` default) + Grafana dashboards.

## Quick Start

1. **Find your local PC's Tailscale IPv4 address:**
   ```bash
   tailscale ip -4
   ```
   (Example: `100.99.88.77`)

2. **Create `.env` from `.env.example`:**
   ```bash
   cd examples/local-observability-receiver
   cp .env.example .env
   ```
   Edit `.env` and set:
   - `LOCAL_TAILSCALE_IP=<your-local-pc-tailscale-ip>`
   - `GRAFANA_ADMIN_PASSWORD=<strong-local-password>`

3. **Start the local receiver stack:**
   ```bash
   docker compose up -d
   ```

4. **Point your VPS Prometheus to this receiver:**
   In `/srv/infra/.env` on your VPS (or when prompted interactively during `sudo config --phase 3 --only prometheus`, or `./install.sh --phase 3 --only prometheus`):
   ```dotenv
   PROMETHEUS_REMOTE_WRITE_ENABLED=yes
   PROMETHEUS_REMOTE_WRITE_URL=http://<LOCAL_TAILSCALE_IP>:9090/api/v1/write
   ```

5. **Open Grafana:**
   Browse to `http://127.0.0.1:3000` and open **Dashboards → VPS-Onboard → VPS-Onboard Overview (Remote Write)**.
