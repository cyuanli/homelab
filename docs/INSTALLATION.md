# Installation Guide

## Prerequisites

- Debian-based Linux with sudo access. All current nodes run **Debian 13
  (trixie)**; the playbooks were originally written against Debian 12 and should
  still work there.
- Tailscale account ([tailscale.com](https://tailscale.com))
- Domain name (for SSL certificates)
- Ansible on the control machine, plus `kubectl`, the `flux` CLI (2.10.1) and `sops`
  for the K8s steps, and the age key (`~/.config/sops/age/keys.txt`, copy in the
  password manager)
- VPS with public IP (optional, for external access)

Current cluster runs K3s `v1.36.7+k3s1` with containerd `2.3.7-k3s1.36`.

## Quick Install

```bash
# 1. Clone repo
git clone <repo-url> homelab && cd homelab

# 2. Create node config
mkdir -p nodes/$(hostname)
cp config/templates/node-config.env.template nodes/$(hostname)/config.env.local
nano nodes/$(hostname)/config.env.local
```

### Required Config Values

```bash
DOMAIN="your-domain.com"
ACME_EMAIL="you@your-domain.com"

HOMELAB_USER="your-username"
HOMELAB_UID="1000"  # Run: id -u
HOMELAB_GID="1000"  # Run: id -g

DATA_ROOT="/media/data"
K8S_STORAGE_ROOT="/opt/k3s-storage"

NODE_ROLE="server"
```

### Run Setup

Host-level configuration is managed with Ansible. Run playbooks from the `ansible/` directory:

```bash
cd ansible

# System packages, firewall, directories, permissions, Tailscale
ansible-playbook playbooks/update.yml --ask-become-pass
ansible-playbook playbooks/packages.yml --ask-become-pass
ansible-playbook playbooks/ufw.yml --ask-become-pass
ansible-playbook playbooks/directories.yml --ask-become-pass
ansible-playbook playbooks/user-permissions.yml --ask-become-pass
ansible-playbook playbooks/tailscale.yml --ask-become-pass -e tailscale_authkey=tskey-auth-...

# Docker/LXCFS, K8s tools, NFS, systemd timers
ansible-playbook playbooks/docker.yml --ask-become-pass
ansible-playbook playbooks/k8s-tools.yml --ask-become-pass
ansible-playbook playbooks/nfs-storage.yml --ask-become-pass
ansible-playbook playbooks/systemd-timers.yml --ask-become-pass

# K3s cluster (requires vault password for cluster token)
ansible-playbook playbooks/k3s.yml --ask-become-pass --ask-vault-pass
```

Or run the whole sequence at once — `site.yml` imports exactly the playbooks
above, in that order:

```bash
ansible-playbook site.yml --ask-become-pass --ask-vault-pass \
  -e tailscale_authkey=tskey-auth-...
```

Use `--limit <hostname>` to target a single node.

Add the new node to `ansible/inventory.yml` first — group membership decides
what a node gets: `servers` (K3s control plane), `agents` (K3s workers),
`storage` (NFS server, Docker, SnapRAID/disk timers), `monitoring`
(auto-remediate timer), `backup` (borgmatic), `borg_repo` (holds the borg repo,
runs `borg check`).

`playbooks/mergerfs-service.yml` is **deliberately not** in `site.yml`. It
installs the mergerfs auto-restart unit without enabling it, because adopting it
requires manually commenting out the mergerfs line in `/etc/fstab` first. See
[Storage](STORAGE.md) → "Storage durability".

### Apply node labels

Scheduling rules key off node labels:

```bash
kubectl apply -f nodes/<hostname>/labels.yaml
```

### Bootstrap (first server only)

Two things Flux doesn't install come first. cert-manager itself is **not**
vendored in this repo, only its ClusterIssuers are. The running cluster has
`v1.21.3` from the upstream static manifest (there is no cert-manager Helm
release). Upgrade one minor version at a time and read each upgrade note:

```bash
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/download/v1.21.3/cert-manager.yaml
kubectl -n cert-manager rollout status deploy/cert-manager
```

k3s runs with `--disable local-storage`, so local-path-provisioner is installed
from its upstream manifest (`v0.0.38`):

```bash
kubectl apply -f https://raw.githubusercontent.com/rancher/local-path-provisioner/v0.0.38/deploy/local-path-storage.yaml
```

Then Flux, which deploys everything else from `clusters/homelab/` in dependency
order (namespaces, storage, Traefik, issuers, apps, monitoring):

```bash
# 1. Flux controllers and CRDs. The GitRepository/Kustomization at the end are
#    rejected until the CRDs are established; step 3 applies them.
kubectl apply -k clusters/homelab/flux-system
# 2. The age key, so Flux can decrypt secrets.sops.yaml
kubectl -n flux-system create secret generic sops-age \
  --from-file=age.agekey=$HOME/.config/sops/age/keys.txt
# 3. Again, now that the CRDs exist
kubectl apply -k clusters/homelab/flux-system
flux get kustomizations --watch
```

The repo is public, so the GitRepository needs no credentials. Flux upgrades are
`flux install --export > clusters/homelab/flux-system/gotk-components.yaml`
with the new CLI, then commit and push.

Minecraft (`games`) is not in Flux yet: see
`cluster/applications/games/minecraft/README.md`.

### Verify

```bash
./scripts/homelab.sh status
kubectl get pods -A
flux get all -A
```


## Adding More Nodes

```bash
# 1. On first server, generate config for new node
./scripts/manage-nodes.sh add <new-hostname> --role server  # or agent

# 2. Add the node to ansible/inventory.yml in the appropriate groups

# 3. Run Ansible playbooks against the new node
cd ansible
ansible-playbook site.yml --ask-become-pass --limit <new-hostname> -e tailscale_authkey=tskey-auth-...
```

For HA: use 3 or 5 server nodes (odd number for etcd quorum).

## VPS Proxy (Optional)

For external access via VPS:

```bash
# On VPS
cd homelab/vps
cp config/vps.env config/vps.env.local
# Edit: HOME_PC_NAMES="node1 node2 node3"
sudo bash scripts/setup.sh
```

Configure DNS: `*.your-domain.com → VPS_PUBLIC_IP`

## Troubleshooting

```bash
# Tailscale auth
sudo tailscale status
sudo tailscale up --authkey=<key>

# Pod issues
kubectl get pods -A
kubectl describe pod <name> -n <namespace>

# Storage permissions
sudo chown -R $USER:$USER /media/data
```

## Recovery

Uninstall per [OPERATIONS.md](OPERATIONS.md#uninstalling-k3s-on-a-node) first, then:

```bash
cd ansible && ansible-playbook playbooks/k3s.yml --ask-become-pass --ask-vault-pass --limit $(hostname)
```
