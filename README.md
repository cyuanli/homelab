# Homelab Infrastructure

_A large part of the files and basically all documentation is written by AI and reviewed by me. So are many of the commit messages (mine would never be this comprehensive)._

A complete homelab infrastructure combining K3s cluster for applications with VPS proxy for external access.

## Architecture Overview

### Infrastructure Stack
- **K3s Cluster**: Lightweight Kubernetes with HA control plane (3 nodes with embedded etcd)
- **VPS Proxy**: Nginx-based reverse proxy with load balancing across control planes
- **Tailscale**: Zero-config VPN mesh network connecting all nodes
- **Traefik**: K8s ingress controller with TLS termination
- **cert-manager**: Automatic SSL certificate management via Let's Encrypt
- **Storage**: SnapRAID + mergerfs pool on cyl-homelab, served to the cluster over NFS
- **Flux**: deploys `cluster/` from this repo; secrets are SOPS-encrypted

### Network Flow
```
Internet → VPS (Nginx) → Tailscale Tunnel → K3s Cluster (Traefik) → Applications
```

### Services
- **Media Stack** (`media`): Prowlarr, Sonarr, Radarr, qBittorrent, Jellyfin
- **Cloud Storage** (`cloud`): Nextcloud, Immich (photo management), PostgreSQL, Redis
- **Home Automation** (`automation`): Home Assistant, MariaDB, Mosquitto (MQTT), Zigbee2MQTT
- **Games** (`games`): Minecraft servers (Cobblestone, Sandstone, Apricorn) with mc-router
- **Monitoring** (`monitoring`): Prometheus, Grafana, Alertmanager, blackbox-exporter
- **Utilities** (`utilities`): Syncthing, Whoami
- **Location** (`location`): OwnTracks (recorder + frontend)
- **AI** (`ai`): Hermes agent, text embeddings

## Layout

```
homelab/
├── clusters/homelab/   # Flux entry point: what it deploys, in which order
├── cluster/            # Kubernetes manifests, deployed by Flux (a push to main is a deploy)
├── ansible/            # Host setup: packages, firewall, Tailscale, K3s, NFS, systemd timers
├── config/             # Host configs: borgmatic, systemd units, reference copies of fstab etc.
├── nodes/<host>/       # Node labels
├── scripts/            # Backups, monitoring, alert follow-up (run by systemd timers)
├── vps/                # VPS reverse proxy
└── docs/
```

## Documentation

- [Architecture](docs/ARCHITECTURE.md): system design
- [Installation](docs/INSTALLATION.md): hosts with Ansible, then the Flux bootstrap
- [Operations](docs/OPERATIONS.md): deploying, maintenance, nodes, backups
- [Configuration](docs/CONFIGURATION.md): secrets, basic auth
- [Storage](docs/STORAGE.md): SnapRAID, mergerfs, NFS
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Development](docs/DEVELOPMENT.md): adding services, scripts
