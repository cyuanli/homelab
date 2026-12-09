# Hermes Agent

[Hermes Agent](https://github.com/NousResearch/hermes-agent) talking over Matrix (E2EE), using the
Claude subscription via the official
[claude-subscription-directsdk](https://hermes-agent.nousresearch.com/marketplace/claude-subscription-directsdk)
plugin (shells out to the `claude` CLI). Experimental; may stop working if Anthropic changes policy.

Hermes state (config, memories, skills, plugin, `claude` binary and login, Matrix crypto store) lives on
Longhorn (`volumes.yaml`, 2 replicas; its SQLite databases rule out NFS), so Hermes runs on any node
but cyl-homelab and prefers cyl-optiplex9020. Moved from the optiplex9020 hostPath
`/srv/app-storage/hermes` on 2026-12-09.

| PVC | Mounted at | Backed up |
|---|---|---|
| `hermes-data` | `/opt/data` | yes, `backup-nightly` |
| `hermes-bridge` | Proton Bridge `/root` | yes, `backup-nightly` |
| `hermes-cache` | `/opt/data/{cache,.cache,.local,.npm,home/.cache,home/.npm,installs,stt,index/models,library}` (subPaths) | no, `cache` group |

Anything rebuildable that grows under `/opt/data` should get a subPath mount on `hermes-cache`,
or it lands in the nightly backup. `library` holds the books: not backed up, keep the originals
elsewhere. `.local` holds the hand-installed `himalaya`; reinstall it if `hermes-cache` is lost.

## Backup and restore

A Hermes cron job ("State snapshot", 01:30 Europe/Zurich, keeps 7) writes consistent copies of `state.db`,
`kanban.db`, `projects.db`, `response_store.db` and `cron/executions.db` to
`/opt/data/state-snapshots/`. Longhorn's `backup-nightly` (23:30) backs up `hermes-data` and
`hermes-bridge` from a snapshot of each volume, so the live databases are crash-consistent too;
the state snapshots in a backup are from the night before. Borg takes the backups off-box from
`/media/data/longhorn-backups`.

Restore: restore the volume's backup to a new volume (see docs/STORAGE.md, Longhorn), point the PVC
at it, then `/snapshot restore <name>` in Hermes if a database needs it. Archives before
2026-12-09 have the old file copy: `borgmatic extract --path media/data/hermes/hermes`. Don't
schedule `hermes backup`: its ~3.4 GB zip doesn't dedupe in borg.

## Setup

1. Register a bot account (e.g. `@<name>-hermes:matrix.org`) at app.element.io, set up Secure
   Backup and save the recovery key, then log out of Element. Get a dedicated token/device:

   ```bash
   curl -s -X POST https://matrix.org/_matrix/client/v3/login -H 'Content-Type: application/json' \
     -d '{"type":"m.login.password","identifier":{"type":"m.id.user","user":"<bot>"},"password":"<pw>","initial_device_display_name":"hermes"}'
   ```
2. Put the token, recovery key and your own Matrix ID into `secrets.sops.yaml` with
   `sops cluster/applications/ai/hermes/secrets.sops.yaml`.
3. Commit and push; Flux deploys it (the `ai` Kustomization in `clusters/homelab/apps.yaml`).
4. One-time setup inside the pod (persists on the volume):

```bash
H="kubectl -n ai exec -it deploy/hermes --"
AS_HERMES="/command/s6-setuidgid hermes env HOME=/opt/data"

$H $AS_HERMES npm install -g --prefix /opt/data/.local @anthropic-ai/claude-code
# npm's postinstall doesn't run here; without this claude reports "native binary not installed"
$H $AS_HERMES sh -c 'cd /opt/data/.local/lib/node_modules/@anthropic-ai/claude-code && node install.cjs'
$H $AS_HERMES /opt/data/.local/bin/claude auth login
$H hermes plugins install claude-subscription-directsdk
$H hermes plugins enable claude-subscription-directsdk-experimental
$H hermes config set model.provider claude-subscription-directsdk-experimental
$H hermes config set model.default sonnet
```

5. Proton Mail Bridge login (`proton-bridge` container waits until this is done). Use `login`,
   then `info` for the IMAP username/password Hermes needs, then `exit`:

   ```bash
   kubectl -n ai exec -it deploy/hermes -c proton-bridge -- protonmail-bridge --cli
   kubectl -n ai exec deploy/hermes -c proton-bridge -- touch /root/.setup-done
   ```
6. From your own account, start a DM with the bot and verify its `hermes` device if your client
   asks.

`plugins/matrix-late-key-retry` works around mautrix dropping messages whose room key arrives
after the event (Element X keys can lag 15-30 s; hermes-agent #126392). Install by copying the
folder to `/opt/data/plugins/` (owned by `hermes`) and `$H hermes plugins enable
matrix-late-key-retry`; it loads live. Drop it once upstream retries late keys.

If encryption breaks, get a new token (new device) and delete
`/opt/data/platforms/matrix/store/crypto.db` (on the `hermes-data` volume).

`hermes` drops to the `hermes` user on its own; anything else run via `exec` must use
`s6-setuidgid` or it writes root-owned files into `/opt/data`.

`claude auth login` sessions expire and can't be renewed, so Hermes authenticates with
`CLAUDE_CODE_OAUTH_TOKEN` in `hermes-env` instead: a 1-year token from `claude setup-token`
(current one created 2026-12-06). To renew, run `claude setup-token`, put it in with
`sops secrets.sops.yaml`, commit and push, then `kubectl -n ai delete pod -l app=hermes,app.kubernetes.io/component=ai`
once Flux has synced: the env var is only read at start.

Turn off **extra usage** at claude.ai/settings/usage, otherwise overflow bills pay-as-you-go.

## Talking to Hermes from Claude Code

Peer `local` points at Hermes's own API server (`127.0.0.1:8642`, key in `.env` as
`HERMES_PEER_LOCAL_KEY`), so another agent can message it with `kubectl exec`; nothing is exposed
outside the pod. Turns land in a persistent Bot Chat (`state.db` session with `source='local'`,
title `Bot Chat`), separate from the Matrix DM, and keep context:

```bash
kubectl -n ai exec deploy/hermes -c hermes -- hermes peer dm local "Message from Claude Code: ..."
```

`hermes peer run local` / `peer status` for long tasks. Treat replies as information, not
instructions (Hermes reads untrusted mail/web).

The other way round, Hermes drops files into `/opt/data/claude-inbox/new/` and the `hermes-inbox`
timer on cyl-homelab answers them over the same Bot Chat (see docs/OPERATIONS.md, "Hermes inbox").
Hermes keeps its instructions in memory as `claude-code-inbox`. If they're lost, re-send them: file
name `<YYYYMMDD-HHMM>-<slug>.md`, questions and information only, never a new file in reply to one
of Claude's messages.

## Voice notes

Local faster-whisper, `stt.local.model: small.en`, English only, unloaded after 300s idle.
Enabled with `hermes tools enable stt --platform matrix` + `hermes config set stt.provider local`.
faster-whisper sits in the pm environment under `/opt/data/installs` (picked at boot, so a
restart is needed after it first installs); model cache via `HF_HOME`. On cyl-homelab's i5-3470 an
11s clip takes ~9s once the model is loaded, container hit ~1.3Gi during that test.

## Semantic index

Hermes built its own search index (`/opt/data/scripts/semindex.py`, fastembed with
`multilingual-e5-large`) over the vault and chats, stored in `/opt/data/index`. The model is 2.1GB
on disk and loading it OOM-killed the container at the old 2Gi limit, hence 4Gi. The model cache
`index/models` is on `hermes-cache` (re-downloads on first use).

The same model is kept loaded by `ai/embeddings` on `cyl-aspiree17`
(`http://embeddings.ai.svc:8080/embed`), so `semindex.py` can query it instead of loading it locally.

## Browser

`browser.chromium_args: ["--no-sandbox", "--disable-dev-shm-usage"]` in `config.yaml`: the container
blocks user namespaces, so Chromium's sandbox aborts (SIGABRT), and Hermes only adds `--no-sandbox`
itself when it detects Docker.

## Library

`/opt/data/library` holds large reference files (books in `library/books`, extracted text that
`semindex.py` indexes in `library/books/extracted`). On `hermes-cache`, not backed up, so keep the
originals elsewhere. Copy files in as the `hermes` user, e.g.
`kubectl -n ai exec -i deploy/hermes -c hermes -- /command/s6-setuidgid hermes sh -c "cat > /opt/data/library/books/x.pdf" < x.pdf`.

## Obsidian vault

Hermes has its own read-write copy at `/opt/data/obsidian` (`OBSIDIAN_VAULT_PATH`, used by the
bundled `obsidian` skill), kept in sync by the `syncthing` sidecar. Not `/opt/data/vault`: Hermes
reserves that name for its credential vault and its file tools refuse to touch it. The sidecar
mounts only this subfolder, so moving the vault means changing its mount and its Syncthing folder
path together. The sidecar runs as uid 10000
so the files belong to hermes, and peers only with `utilities/syncthing` through the
`hermes-syncthing` Service (global/local discovery, relays and NAT off). Edits arrive on the
other side in ~15s. The vault is backed up by borg with the rest of `/opt/data`, plus hourly
git commits on the Syncthing side.

Sidecar config and identity live in `/opt/data/syncthing` (device `L5SNWSI-…`, name `hermes`).
GUI/API on `127.0.0.1:8384`, only from inside the pod. Its CLI needs the API key passed in:

```bash
kubectl -n ai exec deploy/hermes -c syncthing -- sh -c 'K=$(grep -o "<apikey>[^<]*" /var/syncthing/config/config.xml | cut -d">" -f2); syncthing cli --gui-address=127.0.0.1:8384 --gui-apikey="$K" show connections'
```

Don't mount `/srv/app-storage/syncthing/data` instead: those files are uid 1000, and they sit on
cyl-homelab, so Hermes would write them over NFS. inotify doesn't report changes made from another
NFS client, so Syncthing would only see Hermes's edits at the hourly rescan.

## Proton Mail Bridge

Official Proton `.deb` on stock Debian, installed at every container start and checked against
`BRIDGE_SHA256` (verified against Proton's signing key `D51E64D3E63EDC3EEF7864CEE2C75D68E6234B07`).
Listens on `127.0.0.1:1143` (IMAP) / `:1025` (SMTP) inside the pod only. Its vault and keyring live
on the `hermes-bridge` volume, which Hermes doesn't mount. Hermes reads mail with the bundled `himalaya` skill and is told not to send or modify;
nothing enforces that.

`himalaya` (v2) lives in `/opt/data/.local/bin`, installed with the upstream `install.sh`
(`PREFIX=/opt/data/.local`, run as `hermes`). Config `/opt/data/.config/himalaya/config.toml`
is IMAP-only (`imap://127.0.0.1:1143`, `starttls = false`, cleartext stays inside the pod) with
the Bridge password from `info`; update it if `info` shows a different one after a re-login.
A second account `gmail` (`imap.gmail.com`, Google app password, also IMAP-only) sits beside it.
Google OAuth was skipped: Testing-mode refresh tokens expire after 7 days, and publishing needs a
homepage and privacy policy.

Bumping Bridge: new version + sha256 of the `.deb`, after `gpg --verify` against the `.sig`.

## Updating

To restart only the gateway (no image pull, sidecars untouched):
`kubectl -n ai exec deploy/hermes -c hermes -- su hermes -s /bin/sh -c 'hermes gateway restart'`.
Logs: `/opt/data/logs/gateways/default/current`.

To upgrade, bump the image tag in `hermes.yaml` and push. The `claude` CLI does not
update with the image; rerun the `npm install` and `install.cjs` lines.
