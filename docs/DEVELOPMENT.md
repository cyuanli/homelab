# Development Guide

## Cluster Directory Structure

```
clusters/homelab/           # Flux entry point
├── flux-system/           # Flux itself + the GitRepository it syncs from
├── infrastructure.yaml    # one Flux Kustomization per infrastructure folder
├── apps.yaml              # one Flux Kustomization per app folder
└── kustomization.yaml     # pruning and never-prune rules for all of them
cluster/
├── manifests/              # Namespaces, Traefik, cert-manager issuers, storage
│   ├── namespaces/        # Core namespaces
│   ├── traefik/           # Ingress controller (DaemonSet, infrastructure ns)
│   ├── cert-manager/      # Let's Encrypt ClusterIssuers
│   └── storage/           # local-storage class, Traefik ACME PV
├── infrastructure/         # nfs-direct StorageClass, priority classes
└── applications/           # Application deployments
    ├── automation/        # Home Assistant, MariaDB, Mosquitto, Zigbee2MQTT
    ├── cloud/             # Nextcloud, Immich
    ├── games/             # Minecraft worlds, mc-router, backup CronJob
    ├── location/          # OwnTracks
    ├── media-stack/       # Jellyfin, Sonarr, Radarr, Prowlarr, qBittorrent
    ├── monitoring/        # kube-prometheus-stack values, alert rules, blackbox
    └── utilities/         # Syncthing, Whoami
```

### Deployment mechanism per app

Flux applies every folder below with Kustomize; Helm charts are HelmReleases
inside them, so `helm upgrade` by hand gets reverted (see
[Operations](OPERATIONS.md#deploying-changes-flux)).

| App | Managed by |
|-----|-----------|
| media-stack, utilities, location, automation (mosquitto/zigbee2mqtt/mariadb), nextcloud, hermes, traefik, namespaces, storage, issuers | Flux, plain manifests |
| Immich | Flux HelmRelease (chart from an OCIRepository) + manifests for PVs/PVCs/postgres/redis/ingress |
| Home Assistant | Flux HelmRelease `pajikos/home-assistant` + manifests for PVs/PVCs/ingress |
| Prometheus/Grafana/Alertmanager, blackbox-exporter, smartctl-exporter | Flux HelmReleases, values in `cluster/applications/monitoring/` |
| Minecraft worlds | Helm `itzg/minecraft` by hand, one release per world (not in Flux yet) |
| cert-manager itself | upstream static manifest by hand (see [Installation](INSTALLATION.md)) |

## Adding New Services

1. **Create application directory**:
   ```bash
   mkdir -p cluster/applications/<category>/<service-name>
   ```

2. **Create manifests** (use existing services as templates):
   - `deployment.yaml` or `<service>.yaml`
   - `service.yaml` (if needed)
   - `ingress.yaml` (for external access)
   - `kustomization.yaml`
   - `storage-pvs.yaml` / `storage-pvcs.yaml` (if using NFS storage)

3. **Ingress template**:
   ```yaml
   apiVersion: networking.k8s.io/v1
   kind: Ingress
   metadata:
     name: myservice
     namespace: mynamespace
     annotations:
       cert-manager.io/cluster-issuer: letsencrypt-production
   spec:
     ingressClassName: traefik
     rules:
     - host: myservice.cliff.li
       http:
         paths:
         - path: /
           pathType: Prefix
           backend:
             service:
               name: myservice
               port:
                 number: 8080
     tls:
     - hosts:
       - myservice.cliff.li
       secretName: myservice-tls
   ```

4. **Deploy**: add a Flux Kustomization for the folder to
   `clusters/homelab/apps.yaml` (copy an existing one; `decryption` only if it
   has a `secrets.sops.yaml`), add its namespace to
   `cluster/manifests/namespaces/namespaces.yaml`, then commit and push.

## Scripts Reference

Host-level setup (packages, firewall, K3s, NFS, systemd timers) is managed by Ansible playbooks in `ansible/`. See [Installation Guide](INSTALLATION.md) for details.

Shell scripts in `scripts/` handle day-to-day management (Flux deploys the apps):

| Script | Purpose |
|--------|---------|
| `homelab.sh` | Main CLI orchestrator |
| `manage-nodes.sh` | Cluster node management |
| `monitor-storage.sh` | SnapRAID disk health + server-side NFS export checks (run by `disk-monitor.timer`) |
| `auto-remediate.sh` | Restarts deployments on `ServiceDown` alerts (run by `auto-remediate.timer`) |
| `claude-investigate.sh` | Runs Claude Code read-only on new alerts, posts the report to Discord (run by `claude-investigate.timer`) |
| `hermes-inbox.sh` | Answers messages Hermes leaves in its inbox with read-only Claude Code (run by `hermes-inbox.timer`) |
| `hermes-reply.sh` | Sends one peer dm to Hermes and prints the reply (the inbox run's only tool) |
| `backup-notify.sh` | Borgmatic notification hook |
| `backup-databases.sh` | Dumps the Nextcloud + Immich Postgres and Home Assistant MariaDB DBs (borgmatic `before_backup` hook and `ssd-mirror`) |
| `backup-ssd-mirror.sh` | Nightly hard-linked snapshots of the OS SSD's unique data onto the pool (run by `ssd-mirror.timer`) |
| `snapraid-notify.sh` | SnapRAID metrics export |
| `50-tailscale-udp-gro` | NetworkManager dispatcher hook, tunes UDP GRO for Tailscale |
| `utils/common.sh` | Shared utility functions |
| `utils/metrics.sh` | Prometheus metrics helpers |
| `utils/claude-headless.sh` | `claude_headless`: headless Claude Code under the shared read-only policy |

## Script Conventions

Scripts use shared functions from `scripts/utils/common.sh`:

```bash
source "$(dirname "${BASH_SOURCE[0]}")/utils/common.sh"

log_info "Info message"
log_success "Done"
log_warning "Warning"
log_error "Error"
log_step "Section heading"

load_config              # Loads nodes/$(hostname)/config.env.local; exits if absent
check_not_root           # Refuse to run as root
wait_for_deployment <ns> <name>
wait_for_namespace_ready <ns>
```

## Testing Changes

```bash
# Before pushing: does it build, and what would change? (name and path as in clusters/homelab/*.yaml)
kubectl kustomize cluster/applications/<category>/<service>/ >/dev/null
flux diff kustomization <name> --path ./cluster/applications/<category>/<service>

# After pushing
flux reconcile kustomization <name> --with-source
kubectl logs -n <namespace> deployment/<service> -f
```

`kubectl diff -k` sends the still-encrypted `secrets.sops.yaml`, so it always
shows the Secret as changed; `flux diff` does not. `kubectl diff` also misses
fields Flux strips on its first apply of an object it didn't create (old
`restartedAt` annotations, defaulted `imagePullPolicy`), which restarts pods.

## NFS Storage

For services needing persistent storage on the NAS:

1. Create the directory on the storage node (`cyl-homelab`):
   - bulk / read-heavy data → `sudo mkdir -p /media/data/<service>`
   - write-heavy config or cache → `sudo mkdir -p /srv/app-storage/<service>`
2. Create a PV with `storageClassName: nfs-direct` pointing at the NFS path
   (see existing `storage-pvs.yaml` files)
3. Create a matching PVC

NFS server: `192.168.1.94`. The export root is `/exports`, but PV paths are
written **relative to the NFSv4 pseudo-root** — i.e. `/media/<service>` for the
`/exports/media` bind (`fsid=1`) and `/configs/<service>` for the
`/exports/configs` bind (`fsid=2`). Existing exports are listed in
`config/system-configs/exports`. That file is Ansible-managed — adding a new
top-level export means editing the bind mount in `/etc/fstab` on the host and
the repo's `exports` file, then re-running
`ansible-playbook playbooks/nfs-storage.yml --limit cyl-homelab`, which copies
it and runs `exportfs -ra`. Exports are scoped to the cluster node IPs (LAN, plus
the Tailscale IP for nodes off the LAN), so a new node must be added to all
three export lines before it can mount anything. Nodes off the LAN reach the
server at `100.93.141.39`, not `192.168.1.94`.

## Common Commands

```bash
kubectl get pods -A                                    # All pods
kubectl logs -n <ns> deployment/<svc> -f              # Service logs
kubectl delete pod -n <ns> <pod>                       # Restart (Flux reverts rollout restart/scale)
flux get kustomizations                                # Sync state
kubectl get certificates -A                            # SSL certs
kubectl get pvc -A                                     # Storage claims
```
