# Storage: SnapRAID + mergerfs + NFS, Longhorn

```
/mnt/data1..4   →  mergerfs  →  /media/data (pool)   ─┐
/mnt/parity1    →  SnapRAID parity (1 disk failure)    ├→ NFS (cyl-homelab, 192.168.1.94) → nfs-direct PVs
/srv/app-storage (OS SSD): caches, leftovers         ─┘
```

All on `cyl-homelab`. Disks, serials and failure scenarios:
[`config/system-configs/DRIVE-MAPPING.md`](../config/system-configs/DRIVE-MAPPING.md).

```bash
sudo snapraid status          # parity state
sudo snapraid diff            # changes since last sync
df -h /media/data
./scripts/monitor-storage.sh status
```

## What manages what

| Piece | Managed by | Repo copy |
|---|---|---|
| `/etc/exports`, NFS server/client packages, export dirs | Ansible `nfs-storage.yml` | `config/system-configs/exports` |
| `snapraid-runner`, `disk-monitor` timers, smartd hook | Ansible `systemd-timers.yml` | `config/systemd/`, `config/smartmontools/` |
| `/etc/fstab` (disks, pool, `/exports/*` binds) | **by hand** | `config/system-configs/fstab` (reference) |
| `/etc/snapraid.conf`, `/etc/snapraid-runner.conf` | **by hand** | `config/system-configs/` (reference) |
| mergerfs (upstream `.deb`), snapraid, `/usr/local/bin/snapraid-runner` | **by hand** | |
| Longhorn chart and settings | Flux HelmRelease | `cluster/infrastructure/longhorn/` |
| `open-iscsi`, `iscsid`, `iscsi_tcp` (Longhorn prerequisites, all nodes) | Ansible `packages.yml` | |
| Longhorn replica nodes (`node.longhorn.io/create-default-disk=true`) | `kubectl apply` | `nodes/<host>/labels.yaml` |

The reference copies drift if you forget them: after editing a live file, copy it
back. The live `snapraid.conf` has a 2-space indent on every line, which SnapRAID
tolerates.

## SnapRAID

`snapraid-runner.timer` runs sync and a 5% scrub nightly. Exclusions in
`snapraid.conf` that matter:

- `.disk-health-test.*`: `monitor-storage.sh` writes a `mktemp` probe into each
  disk every 5 minutes; a sync racing it counts it as added or deleted.
- Home Assistant's `.storage/bluetooth.passive_update_processor` and
  `core.restore_state`: rewritten every 15 minutes, and a write mid-sync aborts
  the run (`Unexpected time change`, 3 failed nights in Oct 2026). Don't widen
  this to all of `.storage/`: HA config is not in borgmatic, so parity is its
  only copy. A leading `/` in an exclude is relative to each disk's root.

Failure reporting: the unit runs
`ExecStopPost=-/home/cyl/homelab/scripts/snapraid-notify.sh $SERVICE_RESULT`.
Keep it `ExecStopPost`: systemd skips `ExecStartPost` when `ExecStart` fails,
which hid nine failed syncs (2026-08-21 to 09-03). The script writes textfile
metrics; Alertmanager sends them to Discord. A manual `snapraid sync` writes no
metric.

**Sync errors:**

- `Too many deleted files`: check `sudo snapraid diff`, then `sudo snapraid sync -h`
  if the deletions are intended.
- `Unexpected data modification of a file without parity`: SnapRAID reuses the
  hash for files with the same name, size and mtime. Minecraft world backups
  collide like that (`raids.dat`, `world_border.dat` per dimension). Find them
  with `grep "Data change at file" /var/log/snapraid.log`, then
  `sudo snapraid sync --force-nocopy`. Sync fails closed, so parity stops
  updating until this is cleared.

**Adding a data disk:** ext4, add to `/etc/fstab`, to `snapraid.conf` as a new
`data` line (plus a `content` file) and to the mergerfs branch list; remount, then
`sudo snapraid sync`. Update the reference copies and DRIVE-MAPPING.md.

## Disk monitoring and lockdown

`disk-monitor.timer` runs `monitor-storage.sh check` every 5 minutes, as root.
It reads the disks from `/etc/snapraid.conf` and checks SMART, mounts,
writability and the kernel log (I/O errors, ext4/XFS corruption, ATA `UNC`; link
resets alone don't count). smartd also calls it through
`/etc/smartmontools/run.d/60monitor-storage` for the fail types `Health`,
`CurrentPendingSector`, `OfflineUncorrectableSector` and `SelfTest` on array
disks (`smartctl -H` said PASSED at 88 pending sectors); `ErrorCount` is often
cabling, so it only logs.

On a disk failure, `lockdown_array()`:

1. Disables `snapraid-runner.timer`, `borgmatic.timer` and `ssd-mirror.timer`.
2. Suspends every Flux Kustomization and HelmRelease, so Flux doesn't scale the
   workloads back up.
3. Scales to 0 / suspends every Deployment, StatefulSet and CronJob that mounts
   an NFS PV under `/media` or `/games` (computed from the cluster), deletes
   their running Jobs, and waits up to 180s.
4. Sets every mergerfs branch `RO` via `/media/data/.mergerfs` (cannot fail with
   EBUSY).
5. Remounts all SnapRAID disks read-only. The pool stays mounted for reads;
   unmounting would expose the empty mountpoint on the root disk.
6. Writes the undo commands to `/var/lib/disk-monitor/restore.sh`. While that
   file exists, `disk_monitor_status` stays 0.

Dry runs:
```bash
sudo DRY_RUN=1 ./scripts/monitor-storage.sh lockdown
sudo DRY_RUN=1 SMARTD_DEVICE=/dev/disk/by-id/<id> SMARTD_FAILTYPE=SelfTest ./scripts/monitor-storage.sh smartd
```

**Recovery:**

1. Identify the disk by serial (the `DiskSmartFailure` alert has `mount` and
   `serial`) and replace it, see DRIVE-MAPPING.md.
2. Remount the disks rw; `fix`/`sync` write the content file to every disk. The
   mergerfs branches can stay `RO`:
   `sudo grep 'remount,rw' /var/lib/disk-monitor/restore.sh | sudo sh -x`
3. Rebuild: data disk `sudo snapraid -d dN fix`, then `-d dN -a check`, then
   `sync`. Parity disk: `sudo snapraid sync`.
4. Review and run the rest of the undo (it resumes Flux last), then delete it:
   `sudo cat /var/lib/disk-monitor/restore.sh`, `sudo sh /var/lib/disk-monitor/restore.sh`,
   `sudo rm /var/lib/disk-monitor/restore.sh`.

## NFS

`/exports` is the NFSv4 pseudo-root (`fsid=0`). Bind mounts in fstab put the
data under it:

| Export | Bind of | fsid | Clients |
|---|---|---|---|
| `/exports/media` | `/media/data` (pool) | 1 | 6 LAN nodes |
| `/exports/configs` | `/srv/app-storage` (SSD) | 2 | 6 LAN nodes |
| `/exports/games` | `/media/data/games` | 3 | cyl-mitx (Tailscale IP) |

**PV paths are relative to the pseudo-root:** `/media/<x>` is
`/media/data/<x>` on the host, `/configs/<x>` is `/srv/app-storage/<x>`. Writing
`/exports/media/<x>` resolves to `/exports/exports/...` and fails with
`No such file or directory`. Any subdirectory of an export works without its own
export line (verified for Nextcloud, 2026-08-21).

```yaml
spec:
  storageClassName: nfs-direct
  persistentVolumeReclaimPolicy: Retain
  mountOptions: [vers=4.1, hard]
  nfs:
    server: 192.168.1.94
    path: /media/myservice     # /media/data/myservice on the host
```

**Exports are per node IP, not the LAN subnet,** because they carry
`no_root_squash`: any host allowed to mount can write as root. Node IPs are
therefore load-bearing (DHCP reservations); a new or re-addressed node goes into
every line of `config/system-configs/exports`. `no_root_squash` is still needed
on `/exports/media`: Home Assistant runs as uid 0 and the Minecraft backup job
writes as root. `/exports/configs` consumers all run non-root, so it could be
squashed after checking.

**Run `nfs-storage.yml` with `--check --diff` first.** It also sets owners and
modes on the service directories, and those are load-bearing (a 2026-08 dry run
would have chowned `mosquitto-data` to `nobody` and loosened
`syncthing/config`):

| Directory | Owner | Mode | Why |
|---|---|---|---|
| `automation/mosquitto-data` | `1883:1883` | `02755` | daemon drops to uid 1883 |
| `syncthing/config` | `1000:1000` | `0700` | device cert + private key |
| `syncthing/data` | `1000:1000` | `0755` | |
| `/exports/games` | `root:root` | `02755` | a chmod here rewrites `/media/data/games` |

Once the binds are mounted, a mode change on `/exports/*` changes the bind
target, not the mountpoint.

> ⛔ **Never put a PostgreSQL data directory on NFS.** Postgres relies on fsync
> and locking semantics NFS doesn't reliably give; the failure is silent
> corruption, and Immich's requirements forbid network shares for its DB. Both
> databases use `local-path`: `postgres-data-immich-postgres-0` on cyl-aspiree17
> and `postgres-data-postgres-0` (Nextcloud) on cyl-homelab, both set to
> `Retain` by hand (local-path defaults to `Delete`). A local-path PV is pinned
> to its node, so the app is down whenever that node is. The nightly dump
> (`scripts/backup-databases.sh`) is the only other copy.

**Stale file handles** usually follow a mergerfs remount: the `/exports/media`
bind still points at the old mount. Refresh nfsd, and if that isn't enough,
re-point the bind:
```bash
sudo exportfs -ua && sudo exportfs -ra
sudo umount -l /exports/media && sudo mount --bind /media/data /exports/media && sudo exportfs -ra
```

## mergerfs crash hardening

On 2026-08-21 mergerfs 2.40.2 segfaulted. Mounted from fstab, nothing restarted
it: `/media/data` went ENOTCONN, `/exports/media` served broken handles, and
every NFS-backed pod failed until a manual remount, `exportfs -ra` and pod
restarts. What's in place since:

- **mergerfs ≥ 2.42.0** from the upstream `.deb`
  (github.com/trapexit/mergerfs/releases), not the distro package: crash fixes,
  and it auto-unmounts a broken ENOTCONN mount on start.
- **`noforget,inodecalc=path-hash`** in the fstab line keep NFS file handles
  valid across a remount (needs ≥ 2.41). They don't show in `/proc/mounts`;
  check `pgrep -a mergerfs`. Never lazy-unmount the running pool: it hangs the
  exports until `exportfs` runs.
- **Export health check:** `monitor-storage.sh` checks that `nfs-server` is
  active, each `/exports/*` bind answers a timed `stat`, and
  `/proc/fs/nfs/exports` lists `fsid=1` and `fsid=2` (fsid 3 only appears while
  cyl-mitx mounts it). Advisory only, never a lockdown; alerts `NFSServerDown`,
  `NFSExportBindStale`, `NFSExportMissing`, `NFSExportDegraded`,
  `NFSExportCheckStale`.

Nothing restarts the pool automatically, so a crash still needs the remount
below.

### Remounting the pool (mergerfs upgrade, crash, fstab option change)

Data is untouched; `/media`-backed pods are disrupted briefly, `/configs` ones
not at all.
```bash
sudo dpkg -i mergerfs_<version>.debian-trixie_amd64.deb   # if upgrading
sudo systemctl stop nfs-server
sudo umount -l /exports/media /exports/games
sudo umount /media/data || sudo fusermount -uz /media/data
sudo mount /media/data
sudo mount --bind /media/data /exports/media
sudo mount --bind /media/data/games /exports/games
sudo exportfs -ra
sudo systemctl start nfs-server
mergerfs -V; pgrep -a mergerfs      # version, and noforget,inodecalc=path-hash present
```
Then delete the pods that mount `/media` PVs once (Home Assistant, Immich server,
Nextcloud, Jellyfin, qBittorrent, Radarr, Sonarr) so they drop old handles:
`kubectl delete pod -n <ns> <pod>`.

## Longhorn

Replicated block storage for workloads with a few GB of state, so they aren't tied
to one node. StorageClass `longhorn`: 2 replicas on different nodes, `Retain`, not
the default class (a PVC must name it).

- Replicas live in `/var/lib/longhorn` on the nodes labeled
  `node.longhorn.io/create-default-disk=true`: aspiree17, optiplex9020, xps13,
  yoga213 (SSDs). The label only creates a disk when Longhorn first sees the node,
  so label a new node before Longhorn runs there.
- cyl-homelab (worn SSD) and inspiron14 (HDD) run Longhorn pods but hold no
  replicas. cyl-mitx runs no Longhorn (remote, synchronous writes over the WAN).
- On it (2026-12-09): Hermes, the OwnTracks recorder, Prometheus, Grafana, Syncthing,
  Mosquitto, MariaDB (HA recorder), the *arr apps, qBittorrent and Jellyfin config.
  Jellyfin's cache and qBittorrent's incomplete downloads stay on `/exports/configs`.
  A PVC moved off NFS gets a new name (`<app>-store`); the old NFS PV/PVC stays
  until the data on it is deleted.
- When a node dies, Longhorn force-deletes its Deployment/StatefulSet pods
  (`nodeDownPodDeletionPolicy`), so they restart elsewhere after the ~5 min eviction.
- The chart's NetworkPolicies (`restrictInternalTraffic`, on by default) only let
  Longhorn's own pods reach its managers; Prometheus is allowed in through
  `networkPolicies.metricsScrapeSources`.
- Backups: the `backup-nightly` RecurringJob (`recurring-jobs.yaml`, group `default`,
  so every volume without its own recurring-job labels) backs up each volume at 23:30
  (server local time, CET) to `/media/data/longhorn-backups` (NFS, export `/exports/media`), keeping 3.
  Borg archives that directory off-box. Backups are taken from a snapshot of the
  whole volume, so put caches on a separate volume or `emptyDir`. Restoring needs a
  running Longhorn. Tested 2026-12-08 with the pilot: a StorageClass with
  `fromBackup: <backup .status.url>` gives a PVC holding the restored volume.
  Alerts: `LonghornBackupStale`, `LonghornVolumeNeverBackedUp`, `LonghornVolumeDegraded`.

```bash
kubectl -n longhorn-system get nodes.longhorn.io
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get backuptargets.longhorn.io,recurringjobs.longhorn.io
kubectl -n longhorn-system get backups.longhorn.io
kubectl -n longhorn-system port-forward svc/longhorn-frontend 8080:80   # UI
```
