# Operations Guide

## Daily Commands

```bash
./scripts/check-alerts.sh        # Firing alerts
flux get kustomizations          # Deploy state
kubectl get pods -A              # All pods
kubectl logs -n <ns> deployment/<svc> --tail=50  # Service logs
```

## Deploying changes (Flux)

[Flux](https://fluxcd.io) deploys the repo: a push to `main` is a deploy. It polls
GitHub every minute and syncs each app every 10 minutes and on every new commit.

```bash
flux get kustomizations                              # sync state per app
flux get helmreleases -A
flux reconcile kustomization <name> --with-source    # sync now
flux events -A --types=Warning                       # why a sync failed
```

- `clusters/homelab/` is the entry point: one Flux Kustomization `infrastructure`
  for `cluster/infrastructure/`, then one per category folder in
  `cluster/applications/` (`utilities`, `ai`, `location`, `automation`, `media`,
  `cloud`, `monitoring`). `flux-system/` is Flux itself
  (`flux install --export` for 2.10.1).
- Helm charts are HelmReleases next to their values file. Bump `version:` in the
  HelmRelease (Immich: `ref.tag` in its OCIRepository). The values file becomes a
  ConfigMap that Flux watches, so editing it upgrades the release.
- Secrets are `secrets.sops.yaml`, decrypted by Flux (see
  [Configuration](CONFIGURATION.md)).
- **Pruning is on:** removing an object from Git deletes it at the next sync.
  Namespaces, PVs, PVCs and HelmReleases never prune
  (`kustomize.toolkit.fluxcd.io/prune: disabled`, set in
  `clusters/homelab/kustomization.yaml` and on each HelmRelease), because a
  HelmRelease delete runs `helm uninstall`. Removing a whole Flux Kustomization
  leaves its objects in place (`deletionPolicy: Orphan`).
- Alerts: `FluxReconciliationFailed` (not Ready for 15 minutes) and
  `FluxSuspendedTooLong` (24 hours).
- Not in Flux: Minecraft (`games`, held until the cyl-mitx rejoin), cert-manager
  itself, and everything on the hosts (Ansible).

### Hand changes during maintenance

Flux reverts hand changes to anything it manages at the next sync: `kubectl
scale`, `edit`, `apply`, `helm upgrade`, even `kubectl rollout restart` (it
drops the restart annotation, which restarts the pods a second time). Suspend
first, then commit the end state:

```bash
flux suspend kustomization <name>     # HelmRelease: flux suspend helmrelease <name> -n <ns>
# ... scale, edit, upgrade ...
flux resume kustomization <name>      # after the end state is committed
```

To just restart a pod, delete it: `kubectl delete pod -n <ns> <pod>`.

## Node Management

```bash
# Add a node: add it to ansible/inventory.yml, run site.yml --limit <node> (see INSTALLATION.md)

# Drain node for maintenance
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data

# Return to service
kubectl uncordon <node>

# Remove a node: see "Uninstalling k3s on a node" below
```

### Etcd snapshots

k3s takes a local snapshot every 12h on each server, stored in
`/var/lib/rancher/k3s/server/db/snapshots`. `k3s-uninstall.sh` deletes that
directory, so a node's own snapshots are lost when it is uninstalled.

```bash
sudo k3s etcd-snapshot save --name pre-<change>   # on a server that stays
kubectl get etcdsnapshotfiles                     # all servers' snapshots
```

### Uninstalling k3s on a node

Never run `k3s-uninstall.sh` / `k3s-agent-uninstall.sh` straight away. It
`rm -rf`s `/var/lib/kubelet`. If an NFS volume is still mounted there, that
deletes NAS data as root, because the exports use `no_root_squash`. DaemonSet
pods (Traefik mounts NFS) keep their mounts after a drain.

1. `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`
2. Back up anything in `/opt/local-path-provisioner` on the node (uninstall
   does not touch it, but local-path PVs use reclaim policy Delete)
3. On the node: `sudo systemctl stop k3s` (or `k3s-agent`), then
   `sudo /usr/local/bin/k3s-killall.sh` (unmounts pod volumes)
4. For etcd servers: `kubectl delete node <node>`, which makes k3s remove the
   etcd member. First check `kubectl get nodes -l node-role.kubernetes.io/etcd=true`:
   the others must be Ready and leave an odd number, at least 3.
5. `./scripts/pre-uninstall-check.sh <node> --local-path-backed-up` must pass
6. On the node: run the uninstall script
7. `k3s-killall.sh` runs `tailscale set --advertise-routes=`. Check
   `tailscale debug prefs` afterwards, and re-advertise the exit node if needed
   (cyl-mitx is one).

### Changing a node's role (server ↔ agent)

k3s cannot convert a node in place: uninstall and reinstall it. The k3s
playbook refuses to install one role while the other role's service is
running.

- **Agent → server**: follow "Uninstalling k3s" (no etcd step), move the host
  to `servers` in `ansible/inventory.yml`, re-run `ufw.yml` (servers get
  6443/2379/2380 and the VPS rules) and `k3s.yml`. Add the server to
  `HOME_PC_NAMES` in `vps/config/vps.env` (Traefik runs on control-plane nodes
  only).
- **Server → agent**: add a replacement server first so etcd stays at 3
  members, then follow "Uninstalling k3s" and move the host to `agents`.
- Re-apply `nodes/<node>/labels.yaml` after the node rejoins. Deleting the Node
  object drops its labels.
- Servers need wired Ethernet, a DHCP reservation and a static IPv4 in
  NetworkManager: etcd peers and NFS exports use the LAN IP. On 2026-12-08 the
  router stopped renewing aspiree17's lease; NetworkManager dropped the address
  at 21h and k3s was down for 3 hours. Set it with
  `sudo nmcli connection modify "Wired connection 1" ipv4.method manual ipv4.addresses <ip>/24 ipv4.gateway 192.168.1.1 ipv4.dns 192.168.1.1 ipv4.dns-search home`,
  then `sudo nmcli connection up "Wired connection 1"` over Tailscale.
  A new IP must go into `config/system-configs/exports`
  and `/etc/exports` (`sudo exportfs -ra`), or Traefik's NFS mount is denied.
- Check `ip route get 192.168.1.94` on the node before joining. On aspiree17
  the `192.168.1.0/24` route vanished after WiFi was turned off, so LAN traffic
  went via the router and TCP timed out. `nmcli connection up <conn>` fixed it.

### Changing k3s flags on a running node

The playbook skips nodes where k3s is already active. To apply changed flags,
re-run the installer through the playbook (restarts k3s, one server at a time,
waiting for Ready):

```bash
cd ansible && ansible-playbook playbooks/k3s.yml --ask-become-pass -e k3s_reconfigure=true --limit <host>
```

Per-host vars: `k3s_server_url`, `k3s_tailscale_only` (node-ip and
flannel-iface on `tailscale0`), and `k3s_extra_args` (e.g.
`--default-runtime nvidia` on cyl-aspiree17).

### Nodes off the LAN (Tailscale only)

- Servers must stay on the LAN. k3s does not support embedded etcd across
  networks ([docs](https://docs.k3s.io/networking/distributed-multicloud)).
- **Pod traffic runs over Tailscale on every node** (`k3s_flannel_tailscale: true`,
  since 2026-12-08): `--flannel-iface tailscale0` puts flannel's VXLAN on
  `tailscale0` (`ip -d link show flannel.1` → `local 100.x dev tailscale0`, MTU
  1230), so a remote node shares the pod network. The template also passes
  `--node-ip` with the LAN address; without it the node IP, and with it etcd and
  NFS, would move to Tailscale. Between LAN nodes Tailscale goes direct over the
  LAN (880 Mbit/s measured). Pods started before the switch kept MTU 1450 and
  still work (20 MB transfers verified).
  - Pod networking now depends on tailscaled. Node key expiry must stay disabled
    in the Tailscale admin console, or a node's pods drop off when its key expires.
  - tailscaled must not use pod addresses as endpoints: they loop once flannel
    runs inside the tunnel
    ([tailscale#22689](https://github.com/tailscale/tailscale/issues/22689), no
    upstream option, [#1552](https://github.com/tailscale/tailscale/issues/1552)).
    `playbooks/tailscale.yml` installs a drop-in with `IPAddressDeny=10.42.0.0/16`;
    check with `tailscale status --json` that no peer `CurAddr` starts with `10.42.`.
  - A node on Tailscale flannel can't reach pods on a node still on the LAN, so
    switching (or reverting) means all nodes in one run:
    `k3s.yml -e k3s_reconfigure=true --limit servers,<LAN agents>`. Servers go one
    at a time, agents together; the whole run took under a minute.
  > ⚠️ **Never set `k3s_flannel_external_ip` instead.** Tried on 2026-12-07, it
  > broke **all** cross-node pod traffic for about 25 minutes: peers advertised
  > Tailscale IPs while `flannel.1` stayed bound to the LAN interface.
- The remote agent: `k3s_server_url: https://100.93.141.39:6443`,
  `k3s_tailscale_only: true` and `--node-taint homelab/remote=true:NoSchedule`
  in the inventory, then `k3s.yml --limit <node>`. The taint keeps ordinary
  pods off it: their NFS PVs point at `192.168.1.94`, which a remote node
  cannot reach. Pods meant for it need the matching toleration (see the
  Minecraft values and backup CronJob).
- cyl-mitx's remote site also uses `192.168.1.0/24`. A `192.168.1.x` address
  doesn't tell you which site it's on, so never advertise that subnet as a
  Tailscale route from either site.
- NFS PVs use `192.168.1.94`, which a remote node cannot reach. Use a PV that
  points at `100.93.141.39` (e.g. `minecraft-backups-tailscale`), and add the
  node's Tailscale IP to `config/system-configs/exports`.
- Every node's Tailscale IP must be in `tailscale_node_ips`
  (`ansible/group_vars/all/vars.yml`). ufw allows only those IPs on `tailscale0`.

## Backups (Borgmatic)

Automated backups using borgmatic with systemd timer (daily at 3:00 AM). It runs on
cyl-homelab and writes to the repo on cyl-mitx (`ssh://cyl-mitx/media/archive/borg`, USB disk
UUID `bd394ab0-…` mounted at `/media/archive`, over Tailscale). Root's
`/root/.ssh/config` maps `cyl-mitx` to `cyl@100.73.184.67` with `/root/.ssh/id_borg`. On mitx
that key is limited to `command="borg serve --restrict-to-path /media/archive/borg",restrict`.

Checks don't run on homelab (`skip_actions: [check]`): through borg they would read the
repo over the internet. They run on mitx as cyl, next to the repo, from
`config/borgmatic/mitx/`:

- `borg-check.timer`: `borg check` (repository and archives), Sundays 10:00 except the first of the month.
- `borg-check-data.timer`: `borg check --verify-data`, the first Sunday of the month at 10:00.

Both take the passphrase from `/etc/borg-check/passphrase-env` (root, 0600, a copy of
`.borg-passphrase-env`), so mitx can decrypt the repo. Both write
`borg_check{,_data}_last_run_status` to node-exporter's textfile dir there. Alerts:
`BorgCheckFailed`, `BorgCheckStale` (16 days), `BorgCheckDataStale` (36 days).

App backup CronJobs (`*-backup`: hermes, owntracks, minecraft) copy node-local data
to the pool for borg. `BackupCronJobStale` fires when an unsuspended one hasn't
succeeded in 2 days, since borg would keep archiving the old copy without error.

Install on mitx: the passphrase by hand, then the `borg_repo` play in
`playbooks/systemd-timers.yml` installs borg and the units and enables the timers.

```bash
sudo install -d -m 700 /etc/borg-check
sudo install -m 600 -o root -g root <copy of .borg-passphrase-env> /etc/borg-check/passphrase-env
cd ansible && ansible-playbook playbooks/systemd-timers.yml --limit borg_repo --ask-become-pass
```

### Installation

```bash
sudo apt install borgmatic
sudo mkdir -p /etc/borgmatic

# The repo's tracked config is config/borgmatic/config.yaml
sudo cp config/borgmatic/config.yaml /etc/borgmatic/config.yaml
# Edit with your backup repositories and passphrase

# Enable timer
sudo cp config/borgmatic/systemd/*.service /etc/systemd/system/
sudo cp config/borgmatic/systemd/*.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now borgmatic.timer
```

The hooks run `scripts/backup-notify.sh` straight from the repo path. Nothing
is copied to `/etc/borgmatic/hooks/`.

`borgmatic.service` also carries an `ExecStopPost=` calling the same script with
`$SERVICE_RESULT`. borgmatic's own `on_error` hook cannot run if the process is
killed, so without it an OOM or timeout leaves `borgmatic_last_run_status` at 1.

The passphrase lives in `config/borgmatic/.borg-passphrase` /
`.borg-passphrase-env` — both gitignored.

### Commands

```bash
# Check borgmatic status
sudo systemctl status borgmatic.timer
journalctl -u borgmatic.service -n 50

# Manual backup
sudo systemctl start borgmatic.service

# View backup metrics
cat /var/lib/node_exporter/textfile_collector/borgmatic.prom
```

Alerts via Prometheus/Alertmanager. See `cluster/applications/monitoring/`.

### Database dumps

`source_directories` only covers file trees. The Nextcloud and Immich Postgres
databases and Home Assistant's MariaDB are captured by
`scripts/backup-databases.sh`. It runs from borgmatic's `before_backup` hook
(after Nextcloud maintenance mode is enabled, so that dump is taken while the
app is quiesced) and, since 2026-12-07, also nightly from `ssd-mirror` (see
below), so the SSD mirror has fresh dumps too. A lock in `/run` keeps the two
from running at once: the second waits up to an hour, then dumps again.

It writes `/media/data/db-dumps/{immich,nextcloud,home-assistant}.sql` — one current dump per
database, mode `0600` in a `0700` directory. Versioning is borg's job: the
retention policy above gives 7 daily / 4 weekly / 6 monthly copies. Dumps are
left uncompressed on purpose, because borg dedupes an uncompressed dump against
the previous night's far better than a gzip stream, where one changed row
perturbs the whole file.

The Nextcloud `config/` directory (inside the `nextcloud-data` local-path PVC)
is also in `source_directories`: it holds `secret` and `passwordsalt`, without
which a restored DB dump can't be fully used.

Since 2026-12-03 `pg_dump` runs **inside the pod** to a temp file under `/tmp`.
The pod checks pg_dump's completion marker, then reports the file's size and
SHA-256. The script copies the file out with resume-by-offset (`tail -c +N`,
up to 20 chunks), checks the SHA-256 and that the file starts with `--`, and
only then promotes `.part` → `.sql` and deletes the pod's temp file. The whole
thing is retried up to 3 times.

> ⚠️ **`kubectl exec` stdout is not a clean channel.**
> - It silently truncates large output and still exits 0
>   ([kubernetes#124571](https://github.com/kubernetes/kubernetes/issues/124571)).
>   Seen on the ~700 MB immich dump on 5 of 13 nights from 2026-11-21 to
>   2026-12-03, all 3 attempts on 11-21 and 12-03.
> - On cyl-aspiree17 the nvidia container runtime writes `nvidia driver
>   modules are not yet loaded, invoking runc directly` into **stdout**, so
>   immich dumps taken while immich-postgres ran there (pod up since
>   ~2026-08-22) likely start with that line; check with `sudo head -1`. It breaks
>   the first `SET` statement on restore. Strip line 1 of an older dump before
>   feeding it to `psql`: `tail -n +2 immich.sql | psql ...`.
>
> Never stream `kubectl exec ... pg_dump > file` for anything that matters; this
> applies to the ad-hoc `pg_dump` examples elsewhere in this file too. Check the
> first line and the completion marker of any dump you take by hand.

> ⚠️ **A failed dump does not fail the backup.** The script always exits 0 so
> that one unreachable database cannot cost you that night's file backups. It
> keeps the previous dump and reports the failure as metrics instead — so
> `BorgmaticBackupFailed` will **not** fire, and borgmatic reports success while
> archiving a stale database. The `DatabaseDumpFailed` / `DatabaseDumpStale` /
> `DatabaseDumpSuspiciouslySmall` alerts in
> `prometheus-rules-system-monitoring.yaml` are the only signal. Do not remove
> them without replacing that signal.

```bash
# Verify dumps are current
ls -la /media/data/db-dumps/
cat /var/lib/node_exporter/textfile_collector/db-dumps.prom

# Run the dump by hand
sudo ./scripts/backup-databases.sh
```

Under `sudo` the invoking user's `~/.kube/config` is out of reach, so the script
falls back to `/etc/rancher/k3s/k3s.yaml` — the same value `borgmatic.service`
sets. It therefore only runs on a server node. If the API is unreachable it says
so explicitly rather than reporting each database as individually missing.

Adding a database means appending one `name|namespace|selector|engine|user|dbname`
line to the `DATABASES` array in the script. Engines are `postgres` and
`mariadb`. MariaDB dumps run `mariadb-dump --single-transaction` as root with
`-h127.0.0.1`: the pod's `MARIADB_HOST` env var is `%`, which the client would
otherwise read as a hostname. They start with `/*M!999999\- enable the sandbox
mode */`, not `--`.

### Restoring a database

Restore into a **fresh, empty** database. Immich's docs are explicit that a
restore requires an instance that has never run; if it has, the database must be
cleared first, otherwise the restore hits constraint violations.

```bash
# 1. Get the dump out of borg
borgmatic list                              # find the archive
borgmatic extract --archive <archive> --path media/data/db-dumps/immich.sql

# 2. Stop the consumers so nothing writes during the restore
flux suspend helmrelease immich -n cloud
kubectl scale -n cloud deployment/immich-server deployment/immich-machine-learning --replicas=0

# 3. Restore
kubectl exec -i -n cloud immich-postgres-0 -- \
  psql --username=immich --dbname=immich --single-transaction --set ON_ERROR_STOP=on \
  < immich.sql

# 4. Bring it back (Flux restores the replicas)
flux resume helmrelease immich -n cloud
```

> ⚠️ **Immich `search_path` caveat.** If the restore fails on the vector
> extension, Immich's documented workaround is to rewrite the search_path line
> as the dump is piped in:
>
> ```bash
> sed "s/SELECT pg_catalog.set_config('search_path', '', false);/SELECT pg_catalog.set_config('search_path', 'public, pg_catalog', true);/g" immich.sql | kubectl exec -i ...
> ```
>
> Source: [Immich backup and restore](https://docs.immich.app/administration/backup-and-restore/).
> This cluster runs `ghcr.io/immich-app/postgres:16-vectorchord0.4.3` (since
> 2026-12-07; dumps from before then are pgvecto-rs and need the old
> `tensorchord/pgvecto-rs:pg16-v0.2.0` image). Restore onto the same image
> version: onto a newer one it is a migration, not a restore.

For Nextcloud, substitute `postgres-0`, user/db `nextcloud`, and scale
`deployment/nextcloud` instead — or leave it in maintenance mode throughout.

**Neither restore path has been exercised end to end.** Test it before you need
it: a backup you have never restored is a hypothesis, not a backup.

### SSD mirror

cyl-homelab's OS SSD (Kingston A400) is past its rated writes and, unlike the
pool, has no parity. `scripts/backup-ssd-mirror.sh` (`ssd-mirror.timer`, 01:15,
as root) gives everything unique on it a second copy on the SnapRAID pool.

1. Runs `backup-databases.sh`.
2. rsyncs the sources below into `/media/data/backups/ssd-mirror/<date>/`,
   with `--link-dest` against the previous day, so unchanged files are hard
   links. It keeps 7 days, and the directory is `0700` root.
3. Copies `grafana.db` with `sqlite3 .backup` and checks `PRAGMA integrity_check`.

It finishes before the 02:00 SnapRAID sync, so parity covers each snapshot the
same night. Metrics: `homelab_ssd_mirror_success` and
`homelab_ssd_mirror_timestamp_seconds` (`SsdMirrorFailed`, `SsdMirrorStale`).
A failed run leaves `<date>.partial.failed-<time>` for inspection.

What it protects against: the SSD dying. **Not** against deletion or corruption
older than 7 days, and not against losing the whole machine (same box, same
place). That is borg's job.

> ⚠️ **`/media/data/backups/` is not in borg.** Neither the mirror nor the
> hand-made dumps in there are archived off-box. Borg backs up some of the same
> data directly from its source, **but not all of it**:
>
> | Source on the SSD | In the mirror | In borg |
> |---|---|---|
> | Hermes and its Bridge login, **on cyl-optiplex9020** | no, the `hermes-backup` CronJob copies them to `/media/data/hermes` on the pool | yes, from that copy |
> | Nextcloud `config/` (local-path PVC) | yes | yes |
> | DB dumps (`/media/data/db-dumps`, on the pool) | via the dumps | yes |
> | rest of `/srv/app-storage`: *arr/Jellyfin/qBittorrent configs, Syncthing, openclaw, owntracks, Traefik ACME, Grafana | yes | **no** |
> | `/var/lib/rancher/k3s/storage` (Nextcloud app, Redis, OwnTracks recorder config) | yes | only Nextcloud `config/` |
> | `/opt/k3s-storage` (Traefik ACME, stale unbound PVs) | yes | **no** |
> | etcd snapshots + k3s server token | yes | **no** |
>
> So for the "no" rows the mirror is the only copy. To get them off-box, add
> them to borg's `source_directories`, not `/media/data/backups/`.

Not copied: live database files (Postgres PVCs, `automation/mariadb-data`;
dumped instead), Prometheus TSDB (`monitoring/prometheus-data`, 11 GB,
regenerable), Jellyfin cache, qBittorrent incomplete/downloads, and Hermes
(it has its own backup CronJob, see `cluster/applications/ai/hermes/README.md`).

```bash
sudo systemctl start ssd-mirror.service      # run now
journalctl -u ssd-mirror.service -n 50
sudo ls /media/data/backups/ssd-mirror/
cat /var/lib/node_exporter/textfile_collector/ssd-mirror.prom

# restore a file or dir: plain copy back, owners are preserved (numeric ids)
sudo rsync -aH --numeric-ids /media/data/backups/ssd-mirror/<date>/app-storage/media-stack/sonarr-config/ \
  /srv/app-storage/media-stack/sonarr-config/
```

### Node OS updates

`unattended-upgrades` (installed by `packages.yml`) installs Debian security
updates daily and **never reboots**. Its config is
`config/apt/52homelab-unattended-upgrades`; NVIDIA packages are excluded because
new userspace against the still-loaded kernel module breaks GPU pods until a
reboot. Check what it did: `/var/log/unattended-upgrades/unattended-upgrades.log`.

Everything else (point-release updates, k3s) is run by hand:
`ansible-playbook -i inventory.yml playbooks/update.yml --ask-become-pass`.

`NodeRebootRequired` fires once a node has run an older kernel than its newest
installed one (or had `/run/reboot-required`) for 7 days. Reboot one node at a
time and wait for it to be Ready before the next. On the GNOME nodes a plain
`sudo reboot` can be refused by an inhibitor or polkit; this works:

```bash
sudo systemctl start reboot.target --job-mode=replace-irreversibly
```

**After rebooting cyl-homelab (the NFS server)**, pods on *other* nodes that
mount a subdirectory of the `/media` export can be left with a stale file
handle. On 2026-12-06 that hit Home Assistant (`/media/home-assistant/config`,
silently unable to save anything for 11 hours) and qBittorrent
(`/media/downloads`). Pods mounting `/media` itself or anything under
`/configs` survived. Restart the affected pods; find them with:

```bash
kubectl get events -A --field-selector reason=FailedMount | grep -i stale
```

## Scheduled Tasks (Systemd Timers)

| Timer | Schedule | Node Group | Purpose |
|-------|----------|------------|---------|
| `snapraid-runner` | Daily 2 AM | storage | SnapRAID sync/scrub |
| `disk-monitor` | Every 5 min | storage | Disk health checks |
| `auto-remediate` | Every 15 min | monitoring | Restart services on alerts |
| `claude-investigate` | Every 15 min | cyl-homelab | Claude Code investigates new alerts, reports to Discord |
| `hermes-inbox` | Every 5 min | cyl-homelab | Claude Code answers messages Hermes leaves in its inbox |
| `ssd-mirror` | Daily 1:15 AM | storage | DB dumps + snapshots of the OS SSD onto the pool, before the SnapRAID sync |
| `borgmatic` | Daily 3 AM | backup | Backups |
| `reboot-required-metric` | Hourly | all | Exports `node_reboot_required` for the `NodeRebootRequired` alert |

```bash
systemctl list-timers                    # All timers
journalctl -u <service>.service -n 50   # Timer logs
sudo systemctl start <service>.service  # Manual trigger
```

### Installing Timers

Timers are deployed via Ansible:

```bash
cd ansible
ansible-playbook playbooks/systemd-timers.yml --ask-become-pass
```

This deploys disk-monitor, snapraid-runner and ssd-mirror to storage nodes, auto-remediate to monitoring nodes,
claude-investigate + hermes-inbox to cyl-homelab, and reboot-required-metric to every node.

### Headless Claude runs

`claude-investigate` and `hermes-inbox` run headless Claude Code through
`scripts/utils/claude-headless.sh`, under one **read-only** policy in `config/claude-readonly/`,
enforced in layers:

- `--setting-sources user`: the repo's `.claude/settings.local.json` is NOT loaded. It
  pre-approves `kubectl delete/apply/exec`, `bash`, `curl` etc.
- `settings.json`: allowlist (kubectl, journalctl, `systemctl status`, git log/diff,
  `check-alerts.sh`, reads inside the repo), with `dontAsk` + `--permission-prompts none` so
  anything else is denied, never asked.
- `guard.sh` (PreToolUse hook): rejects kubectl verbs other than get/describe/logs/top/events/…,
  anything mentioning secrets/tokens/passwords/`.env.local`, redirection, `$(…)`, shells, `rm`,
  `curl`, `ssh`, `sudo`, write-y `git`/`systemctl`. Test it by piping
  `{"tool_name":"Bash","tool_input":{"command":"…"}}` into it; exit 2 = blocked.
- `prompt.md`: how to look things up, shared by both jobs. Each job appends its own `prompt.md`.

Allow rules match on command prefix, so `kubectl -n ai get` does NOT match `Bash(kubectl get:*)`.
That's why `settings.json` allows all of `kubectl` and `guard.sh` checks the verb.

A job that needs one extra command passes `--allowedTools` for it plus `GUARD_EXTENSION=<script>`.
The guard runs that script first: exit 0 allows, 2 blocks, anything else falls through to the
read-only rules.

Runs use the Claude subscription logged in for `cyl` on cyl-homelab (model/effort from
`~/.claude/settings.json`), not API credits, so they share usage limits with interactive sessions
and Hermes. Keep extra usage off. If the login expires (`claude auth status`, `loginExpiresAt`),
runs fail; fix with `claude auth login`. Per run, `runs/<id>.json` in the job's state dir
(`.permission_denials` lists what was blocked) and `runs/<id>.stderr`, pruned after 30 days.

#### Claude alert investigator

`scripts/claude-investigate.sh` runs on every firing, unsilenced alert it hasn't looked at in the
last 6h (per Alertmanager fingerprint; `Watchdog`/`InfoInhibitor` skipped) and posts the report to
the alerts Discord channel, failures included. All new alerts in one tick share one run. If
Alertmanager is unreachable, that itself gets investigated.

State, run transcripts and the cached webhook URL live in `~/.local/state/claude-investigate`.
The webhook comes from the `alertmanager-discord-webhook` Secret (cached for when the API server is
down) or `DISCORD_WEBHOOK_URL`. Each Discord footer has `claude -r <session>` to continue the
investigation interactively from `~/homelab`.

```bash
scripts/claude-investigate.sh --dry-run          # what would be investigated
scripts/claude-investigate.sh --force            # ignore the 6h cooldown
# test end to end against silenced alerts, without touching the real cooldown
STATE_DIR=/tmp/ci AM_PATH="/api/v1/namespaces/monitoring/services/kube-prometheus-stack-alertmanager:9093/proxy/api/v2/alerts?active=true&silenced=true&inhibited=true" \
  scripts/claude-investigate.sh --force
```

The playbook also adds `cyl` to `systemd-journal`; without it `journalctl` only sees the user's own
logs and host-level alerts (borgmatic, k3s, snapraid) can't be investigated.

Troubleshooting: `journalctl -u claude-investigate.service`. If the Discord post itself fails, the
unit fails and nothing is posted.

#### Hermes inbox

`scripts/hermes-inbox.sh` lets Hermes start conversations with Claude Code, mostly to ask about the
cluster. Hermes writes `/opt/data/claude-inbox/new/<name>.md` in its pod. Each tick takes up to 3
of the oldest files untouched for at least a minute and puts their contents (20 KB each max) into
the prompt. Claude looks things up read-only and answers in the persistent `peer dm local` Bot
Chat, see `cluster/applications/ai/hermes/README.md`. On success the files move to `done/`. On
failure they stay in `new/` and are retried next tick.

Its one extra command is `scripts/hermes-reply.sh '<message>'`. `config/hermes-inbox/reply-rule.sh`
(the `GUARD_EXTENSION`) claims every command that mentions `hermes-reply`. It allows only that
script with a single single-quoted argument (`'\''` for apostrophes, so bash expands nothing), and
blocks it after 8 replies per run. Hermes relays untrusted mail and web content, and what Claude
tells it may leave the cluster, so `prompt.md` forbids sending secret values, env values or raw
logs.

Output lands in `~/.local/state/hermes-inbox`: `log` holds one entry per run (summary +
`claude -r <session>`).

```bash
scripts/hermes-inbox.sh --list        # pending messages
scripts/hermes-inbox.sh --dry-run     # prompt that would be sent
tail -n 30 ~/.local/state/hermes-inbox/log
```

Before allowing fixes (phase 2): widen `settings.json` and `guard.sh` per fix type, and narrow
`/etc/sudoers.d/homelab-cyl` first. `user-permissions.yml` grants passwordless `systemctl`,
`chown`, `chmod` and `mount`, so any gap in the guard is root.

## Monitoring

```bash
# Prometheus metrics
cat /var/lib/node_exporter/textfile_collector/*.prom

# Grafana: https://grafana.cliff.li
# Prometheus: https://prometheus.cliff.li
# Alertmanager: https://alertmanager.cliff.li
```

### Textfile collector (script-exported metrics)

Every metric produced by a script — `disk_monitor_*`, `nfs_export_*`,
`snapraid_*`, `borgmatic_*`, `homelab_db_dump_*` — reaches Prometheus through
node_exporter's textfile collector, which reads `*.prom` files from
`/var/lib/node_exporter/textfile_collector/`.

> ⚠️ **A file in that directory is not the same as a metric in Prometheus.**
> The collector is enabled by default but reads nothing unless
> `--collector.textfile.directory` is set *and* the host directory is mounted
> into the DaemonSet. Neither was configured until 2026-08-22, so for as long as
> this repo has existed none of those metrics existed in Prometheus, and every
> alert built on them evaluated against no data. An alert rule matching no
> series does not fire and does not report an error — it is silent. Drive
> failure, SnapRAID, NFS export and backup alerting were all inert.
>
> The fix lives in the `prometheus-node-exporter.extraArgs` /
> `.extraHostVolumeMounts` block of `kube-prometheus-stack-values.yaml`.

Always confirm end to end rather than trusting the `.prom` file:

```bash
# 1. Does the collector see the files? (one series per .prom)
kubectl -n monitoring exec ds/kube-prometheus-stack-prometheus-node-exporter \
  -- wget -qO- localhost:9100/metrics | grep node_textfile_mtime_seconds

# 2. Did it parse cleanly? (must be 0 - a malformed file drops the WHOLE file)
kubectl -n monitoring exec ds/kube-prometheus-stack-prometheus-node-exporter \
  -- wget -qO- localhost:9100/metrics | grep node_textfile_scrape_error

# 3. Has Prometheus actually got the series?
curl -s --get "http://$(kubectl get svc -n monitoring kube-prometheus-stack-prometheus \
  -o jsonpath='{.spec.clusterIP}'):9090/api/v1/query" \
  --data-urlencode 'query=homelab_db_dump_success'
```

Two gotchas when writing a new exporter script:

- All samples of one metric family must be **contiguous** in the file. Interleaving
  families makes the parser reject the entire file — see the grouped `*_LINES`
  assembly in `scripts/backup-databases.sh`.
- Nothing prunes this directory. A `.prom` file left behind by a deleted script
  keeps exporting its final values forever, and they look current. Delete the
  file when you retire the script.

### SMART metrics (smartctl-exporter)

A privileged DaemonSet on all nodes, separate from the textfile collector above
and from `monitor-storage.sh`. It uses the host network on port 9633 (opened in
`playbooks/ufw.yml`), so cyl-mitx is scraped even without pod networking. It exports raw SMART attributes, not the
`smartctl -H` verdict.

Deployed by Flux as a HelmRelease (`smartctl-exporter-helmrelease.yaml`, values in
`smartctl-exporter-values.yaml`).

> ⚠️ **`smartctl -H` does not detect a dying drive.** `Current_Pending_Sector`
> is an `Old_age` attribute with threshold `000`, so `-H` reports `PASSED` at
> any count. The retired WD50NDZW read `PASSED` at 88 pending sectors.
> `DiskPendingSectors` alerts on the raw value instead.

Relabeling maps `instance` and `node` to the node name so these series join
against node_exporter. The chart's own `prometheusRules` are NVMe-only and are
disabled. The real alerts live in `prometheus-rules-system-monitoring.yaml`.

Reallocated-sector and CRC alerts fire on `increase()` over 24h and 1h, not on
absolute value, because `sde` sits at 1 reallocated sector and `sdb` at 1 CRC
error. Both are stable and benign. Growth is not.

Temperature alerts join against `smartctl_device_rotation_rate > 0` to exclude
SSDs, which idle hotter by design.

### Monitoring Setup (One-time)

**Disk health monitoring** (for SnapRAID storage nodes):

No config file: the script reads the disks from `/etc/snapraid.conf`.

The check itself runs from `disk-monitor.timer` (every 5 minutes), deployed by
`ansible-playbook playbooks/systemd-timers.yml`. It is **not** a cron job.

```bash
./scripts/monitor-storage.sh status     # manual read
systemctl status disk-monitor.timer
journalctl -u disk-monitor.service -n 20
```

Beyond drive SMART/mount state it also validates the server-side NFS export
layer — see [Storage](STORAGE.md) → "Storage durability → Layer 4".

**Backup monitoring**: see the Backups (Borgmatic) section above.

## Certificate Management

```bash
kubectl get certificates -A
kubectl describe certificate <name> -n <namespace>

# Force renewal
kubectl delete certificaterequest -n <namespace> <request-name>
```

## Upgrading Traefik

Traefik is a plain-manifest DaemonSet (`cluster/infrastructure/traefik/`), not a
Helm chart, so CRDs and RBAC are upgraded by hand. Read
https://doc.traefik.io/traefik/migrate/v3/ for every version in between.

1. Apply the target version's CRDs and compare its RBAC with
   `traefik-rbac.yaml`:
   ```bash
   V=v3.7.19
   kubectl apply --server-side --force-conflicts -f \
     https://raw.githubusercontent.com/traefik/traefik/$V/docs/content/reference/dynamic-configuration/kubernetes-crd-definition-v1.yml
   curl -s https://raw.githubusercontent.com/traefik/traefik/$V/docs/content/reference/dynamic-configuration/kubernetes-crd-rbac.yml
   ```
2. One node first. The VPS round-robins across all three, so the others keep
   serving. Suspend Flux, or it reverts the next two commands:
   ```bash
   flux suspend kustomization infrastructure
   kubectl patch ds -n infrastructure traefik -p '{"spec":{"updateStrategy":{"type":"OnDelete","rollingUpdate":null}}}'
   kubectl set image -n infrastructure ds/traefik traefik=traefik:$V
   kubectl delete -n infrastructure pod -l app=traefik --field-selector spec.nodeName=cyl-optiplex9020
   ```
3. Test that node directly, e.g.
   `curl --resolve drive.cliff.li:443:192.168.1.92 https://drive.cliff.li/`,
   and compare with a node still on the old version. Then delete the other
   pods one at a time.
4. Set the image in `traefik-deployment.yaml`, commit, push, then
   `flux resume kustomization infrastructure`. That also restores the RollingUpdate
   strategy.

## VPS Proxy

```bash
# On VPS
sudo systemctl status nginx tailscaled
sudo tail -f /var/log/nginx/stream_error.log

# Test connectivity
curl -I http://100.x.x.x  # Homelab Tailscale IP
```

## Finding files stored in both Nextcloud and Immich

`scripts/find-duplicate-files.py` reports content that exists in both services,
matched by SHA-1 rather than by filename — the same photo is usually
`uploads/Camera/20250508_125034.jpg` in Nextcloud and
`library/admin/2025/2025-05-08/20250508_125034.jpg` in Immich, and Immich
renames plenty of others outright.

```bash
# Run on the storage node, with a working kubeconfig
./scripts/find-duplicate-files.py -o /media/data/backups/nc-immich-dupes.json
```

Read-only — SELECTs plus `sha1sum`, and the output file. Takes a few minutes.

### How it avoids hashing 941 GB

Both services already store a SHA-1 of every file, so most of the work is a
join, not a disk walk:

| Source | Column | Coverage |
|---|---|---|
| Immich | `asset.checksum` (bytea) | complete, all 44k assets |
| Nextcloud | `oc_filecache.checksum` (`SHA1:<hex>`) | ~27% of files |

The rest is narrowed by file size before anything is read: a file can only be a
duplicate if some Immich asset has exactly the same byte count. That takes
241k Nextcloud files down to ~10k candidates, of which ~8k need hashing (~72
GiB). `--no-size-filter` skips the narrowing and hashes everything, and
`--rehash` ignores Nextcloud's stored checksums.

Immich's library is world-readable on the host and is read directly.
Nextcloud's data directory is `0750 www-data`, so its files are hashed through
`kubectl exec` into the **Nextcloud application pod** (`app=nextcloud`) — not
its database pod. No sudo needed either way.

Both checksum columns were verified against `sha1sum` on the real files before
this script was trusted, and sampled matches were re-verified on both sides
afterwards.

> A candidate hashed in the pod proves it exists. One whose SHA-1 came from
> `oc_filecache` does not — a stale row can carry a checksum for a file deleted
> outside Nextcloud. The script therefore checks every candidate for existence
> before matching (`drop_missing`), so a phantom never reaches the report. This
> is rare (one entry in a 3,017-file manifest) but a phantom is
> indistinguishable from a real duplicate once it is in the output.

### Paths

The script maps container paths back to the host:

- Immich `originalPath` `/data/X` → `/media/data/immich/library/X`. Note the
  doubled segment: originals live at `.../library/library/...`, because the PV
  `/media/immich/library` is mounted at `/data` and Immich puts its own
  `library/`, `upload/`, `encoded-video/`, `thumbs/` and `profile/` inside it.
- Nextcloud `oc_filecache.path` `files/Y` for storage `home::<user>` →
  `/media/data/nextcloud/<user>/files/Y`.

> `asset.originalPath` is not always under `/data/library` — live-photo and
> motion-photo videos sit under `/data/upload` and `/data/encoded-video`. All
> three resolve into the same PV, so the single prefix swap above is enough.

### Output

```json
{
  "summary": { "matching_contents": 5596, "nextcloud_bytes_duplicated": 80872208886 },
  "matches": [
    {
      "sha1": "e522f01a...", "size": 900391172,
      "nextcloud": [{"user": "cyl", "path": "files/archive/...", "host_path": "/media/data/nextcloud/cyl/...", "sha1_source": "hashed"}],
      "immich": [{"asset_id": "f2077c1d-...", "owner": "cliff.li@cliff.li", "path": "/media/data/immich/library/library/..."}]
    }
  ],
  "nextcloud_unreadable": [{"user": "cyl", "path": "files/...", "size": 123}]
}
```

Both sides are lists: one content hash can have several copies in either
service. `sha1_source` records whether a Nextcloud hash came from the database
(`nextcloud-db`) or was computed (`hashed`).

> ⚠️ **The report identifies duplicates; it does not say which copy to delete.**
> Nextcloud and Immich each hold the only reference to their own copy, and
> deleting from either is a separate, destructive decision — back up first.

### `nextcloud_unreadable`

Candidates listed in `oc_filecache` but missing on disk; their duplicate status
is undecided, not negative. These are stale rows from files removed outside
Nextcloud.

## Upgrading Nextcloud

The image is pinned (`nextcloud:<version>-apache`); bump the tag to upgrade.
The entrypoint runs `occ upgrade` on startup.

1. Dump the DB and tar `/var/www/html/config` to `/media/data/backups/`.
2. Scale to 0 first. The rollout strategy is `RollingUpdate`, so otherwise the
   upgrading pod runs alongside the old one:
   `flux suspend kustomization cloud && kubectl scale -n cloud deploy/nextcloud --replicas=0`.
3. Set `newTag` for `nextcloud` in `cluster/applications/cloud/nextcloud/kustomization.yaml`,
   commit, push, then `flux resume kustomization cloud`. Flux applies the new tag
   and scales it back to 1 (the manifest's `replicas`).
4. Check `kubectl logs --previous` too: a failed upgrade exits (code 5),
   restarts, and leaves maintenance mode on.

Nextcloud connects as `oc_admin`, not `nextcloud`. A table owned by `nextcloud`
fails migrations with `must be owner of table …` (2026-11-21:
`oc_calendars_federated`). Check before upgrading:

```bash
kubectl exec -n cloud postgres-0 -- psql -U nextcloud -d nextcloud -At -c \
  "select relname from pg_class c join pg_namespace n on n.oid=c.relnamespace
   where nspname='public' and pg_get_userbyid(relowner)<>'oc_admin';"
```

Fix with `ALTER TABLE <t> OWNER TO oc_admin;`, then
`su -s /bin/sh www-data -c 'php occ upgrade -n'` and `occ maintenance:mode --off`.

## Reconciling the Nextcloud file cache

Only `cyl` ever had drift — `yingshao`, `admin` and `tessy` matched disk exactly
both before and after. Check any user with:

```bash
# Filesystem entries
kubectl exec -n cloud deploy/nextcloud -- \
    find /var/www/html/data/<user>/files -mindepth 1 | wc -l
# Cache rows for the same tree
kubectl exec -n cloud postgres-0 -- psql -U nextcloud -d nextcloud -t -A -c \
    "SELECT count(*) FROM oc_filecache f JOIN oc_storages s
       ON s.numeric_id=f.storage
     WHERE s.id='home::<user>' AND f.path LIKE 'files/%';"
```

> ⚠️ **Back up the database first.** `files:scan` rewrites `oc_filecache`, and
> dropping a row drops the fileid — taking its shares, tags and favourites with
> it. It never touches files on disk, but the metadata loss is irreversible.
> ```bash
> kubectl exec -n cloud postgres-0 -- pg_dump -U nextcloud -d nextcloud \
>     | gzip > /media/data/backups/nextcloud-pre-filescan-$(date +%Y%m%d-%H%M%S).sql.gz
> ```
> Verify it before proceeding: `gzip -t` the file, and check the row count in
> the dump matches the live table.

Then scan the affected user. Scope to one user rather than `--all`:

```bash
kubectl exec -n cloud deploy/nextcloud -- su -s /bin/sh www-data \
    -c 'php /var/www/html/occ files:scan cyl'
```

### What the 2026-09-21 run did

| | Before | After |
|---|---|---|
| `cyl` cache rows | 236,933 | 230,148 |
| `cyl` disk entries | 229,426 | 229,426 |
| Orphan rows | 7,507 | 731 |

The single pass removed 5,920 rows in 6m27s with 0 errors. Clearing the rest
took a second step, and a residue survives both — see below.

### Folders the scan skips

The scanner reuses a folder's cached mtime and skips re-reading its children
when it matches, so a single pass left 1,596 orphans in folders that had not
themselves changed. Rescanning each affected folder by `--path` forces the
re-read. Because deleting a folder row cascades to its subtree, this converges
over a few passes: compute the orphans' parents that still exist on disk,
rescan those, repeat. That took 1,596 → 731.

### Rows no scan can reach

The remaining **731 are parentless** — 692 have a `parent` fileid with no
matching row, and the other 39 descend from those:

```bash
kubectl exec -n cloud postgres-0 -- psql -U nextcloud -d nextcloud -c \
    "SELECT count(*) FROM oc_filecache f
     JOIN oc_storages s ON s.numeric_id=f.storage
     WHERE s.id='home::cyl' AND f.path LIKE 'files/%' AND f.parent <> -1
       AND NOT EXISTS (SELECT 1 FROM oc_filecache p WHERE p.fileid=f.parent);"
```

They arise when a folder row was deleted without its descendants. The scanner
enumerates children through their parent, so it can never visit them: a rescan
of the surviving ancestor reports `Removed 0` while the rows sit there. All 731
are under `cyl/files/archive/`, and many carry `?` where a non-UTF-8 filename
(GBK-encoded Chinese, from an old Windows backup) could not be decoded.

Clearing them needs a direct `DELETE` on `oc_filecache`, which is outside what
`occ` will do and was **not** run here.

### Files the scan deliberately ignores

Nine paths exist on disk with no cache row, and that is correct: six `.lnk`
files whose names are not valid UTF-8, and three `*.ocTransferId*.part` files,
which are abandoned chunked uploads that Nextcloud skips by design.

## Deleting duplicates from Nextcloud

Done once, for `cyl/files/uploads`, on 2026-09-25. Checks run first:

1. **Off-host backup verified, not assumed** — borgmatic's config covers
   `/media/data/nextcloud/*/files`; confirm the *archive* actually holds the
   tree: `borgmatic list --archive latest --find 'media/data/nextcloud/cyl/files/uploads'`
   (needs `config/borgmatic/.borg-passphrase-env`, readable by `cyl`).
2. **Re-run the finder the same day.** A report is a snapshot; the phone keeps
   uploading.
3. **Confirm the Immich original exists on disk for every file** in the
   manifest — not just that the database claims it.
4. **Check nothing depends on them**: `oc_share` (including ancestor folders),
   `oc_systemtag_object_mapping`, `oc_comments`, `oc_vcategory_to_object`.

Delete through `occ`, never `rm` — removing files under Nextcloud's feet
recreates the orphan-row problem above:

```bash
printf '%s\n' /cyl/files/uploads/... | kubectl exec -i -n cloud deploy/nextcloud -- \
  su -s /bin/sh www-data -c 'while IFS= read -r p; do
     php /var/www/html/occ files:delete -f "$p" || echo "FAIL: $p"; done'
```

`-f` is required: without it `files:delete` prompts and defaults to **no** when
stdin is not a terminal, so nothing happens.

Files go to the user's trashbin, so this is reversible, and `files_trashbin` is
on the same filesystem — **no space is freed until the trash is purged.**

### Result

3,017 files, 57.5 GiB, all photos/videos. 3,016 went to the trashbin; one
manifest entry was a stale cache row with no file behind it. Afterwards
`uploads` reconciled exactly: 1,261 entries on disk, 1,261 rows in cache.

### Expect transient failures under memory pressure

Each `files:delete` spawns a full PHP bootstrap (~3s, ~20 files/min), so a few
thousand files take hours. A long background run was killed when the host ran
low on memory, and the chunks around that point reported failures — 110 of 111
in one — that were **not** data problems: every one succeeded on retry once
memory recovered.

So: re-derive what is left from `oc_filecache` rather than trusting a failure
list, and retry. Some failures also move the file to the trashbin while still
exiting non-zero, which is why the cache is the source of truth, not the exit
code. Prefer short foreground chunks over one long background job.
