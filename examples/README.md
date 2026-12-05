# VPS-Onboard Examples & Samples

This directory contains ready-to-use sample configurations and companion stacks for `VPS-Onboard`.

## Available Examples

- **[`local-observability-receiver/`](local-observability-receiver/README.md)** — Pre-configured **Prometheus (`--web.enable-remote-write-receiver`) + Grafana** Docker Compose stack for your **local PC** to receive `remote_write` metrics over Tailscale from the VPS Prometheus collector and visualize them with long-term retention (`90d` / `20 GB` default).
