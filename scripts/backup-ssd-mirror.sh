#!/usr/bin/env bash
# Nightly snapshots of the OS SSD's unique data onto the SnapRAID pool.
# Survives the SSD dying. Same box, so not a replacement for borg.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=utils/common.sh
source "$SCRIPT_DIR/utils/common.sh"

# shellcheck source=utils/metrics.sh
source "$SCRIPT_DIR/utils/metrics.sh"

DEST_ROOT="${DEST_ROOT:-/media/data/backups/ssd-mirror}"
KEEP="${KEEP:-7}"

if [[ -z "${KUBECONFIG:-}" && -r /etc/rancher/k3s/k3s.yaml ]]; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

# source|name inside the snapshot
SOURCES=(
    "/srv/app-storage/|app-storage"
    "/var/lib/rancher/k3s/storage/|k3s-local-path"
    "/opt/k3s-storage/|k3s-local-storage"
    "/var/lib/rancher/k3s/server/db/snapshots/|etcd-snapshots"
    "/var/lib/rancher/k3s/server/token|k3s-server-token"
)

# Hermes lives on another node. Root's key there is locked to `rrsync -ro /srv/app-storage`,
# so paths are relative to that. See docs/OPERATIONS.md.
REMOTE_HOST="${REMOTE_HOST:-192.168.1.92}"
REMOTE_KEY="${REMOTE_KEY:-/root/.ssh/ssd-mirror}"
REMOTE_SOURCES=(
    "hermes/|hermes"
    "hermes-bridge/|hermes-bridge"
)

# live DBs are dumped instead. hermes/ here is the pre-move copy
EXCLUDES=(
    /monitoring/prometheus-data
    /monitoring/grafana-data/grafana.db
    /monitoring/grafana-data/grafana.db-journal
    /media-stack/jellyfin-cache
    /media-stack/qbittorrent-incomplete
    /media-stack/media-downloads
    /automation/mariadb-data
    "/*_postgres-data-*"
    /hermes
    /hermes-bridge
)

# match the hermes-backup CronJob's excludes
REMOTE_EXCLUDES=(
    /hermes/installs
    /hermes/stt
    /hermes/cache
    /hermes/.cache
    /hermes/.local
    /hermes/.npm
    /hermes/home/.cache
    /hermes/home/.npm
    /hermes/syncthing/index-v2
    /hermes/index/models
    /hermes/library
    "/hermes/core.*"
)

GRAFANA_DB=/srv/app-storage/monitoring/grafana-data/grafana.db

newest_snapshot() {
    find "$DEST_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??' | sort | tail -1
}

write_metrics() {
    local success="$1" newest ts=0
    newest="$(newest_snapshot)"
    [[ -n "$newest" ]] && ts="$(stat -c %Y "$newest")"

    local content=""
    content+=$(export_gauge "homelab_ssd_mirror_success" "$success" "" "Whether the last SSD mirror run succeeded (1=success, 0=failed)")
    content+=$'\n'
    content+=$(export_gauge "homelab_ssd_mirror_timestamp_seconds" "$ts" "" "Completion time of the newest complete SSD mirror snapshot (0=none)")
    content+=$'\n'
    write_metric_file "ssd-mirror.prom" "$content"
}

main() {
    if [[ $EUID -ne 0 ]]; then
        log_error "Must run as root to read every source"
        exit 1
    fi

    install -d -m 700 "$DEST_ROOT"
    find "$DEST_ROOT" -mindepth 1 -maxdepth 1 -name '*.partial' -exec rm -rf {} +

    "$SCRIPT_DIR/backup-databases.sh"

    local today prev work failed=0
    today="$(date +%F)"
    prev="$(newest_snapshot)"
    work="$DEST_ROOT/$today.partial"
    mkdir -m 700 "$work"

    local exclude_args=() remote_exclude_args=()
    local pattern
    for pattern in "${EXCLUDES[@]}"; do
        exclude_args+=(--exclude="$pattern")
    done
    # rsync anchors excludes at the transfer root, which is hermes/ itself
    for pattern in "${REMOTE_EXCLUDES[@]}"; do
        remote_exclude_args+=(--exclude="${pattern#/hermes}")
    done

    local entry src name rc link_args
    for entry in "${SOURCES[@]}"; do
        IFS='|' read -r src name <<< "$entry"
        if [[ ! -e "$src" ]]; then
            log_warning "Source $src missing, skipped"
            continue
        fi

        link_args=()
        [[ -n "$prev" && -e "$prev/$name" ]] && link_args=(--link-dest="$prev/$name")
        if [[ -d "$src" ]]; then
            rsync -aH --numeric-ids "${exclude_args[@]}" "${link_args[@]}" "$src" "$work/$name/"
        else
            rsync -aH --numeric-ids "$src" "$work/$name"
        fi
        rc=$?
        # 24 = files vanished mid-copy
        if [[ $rc -ne 0 && $rc -ne 24 ]]; then
            log_error "rsync of $src failed with exit $rc"
            failed=1
        fi
    done

    local ssh_cmd="ssh -i $REMOTE_KEY -o BatchMode=yes -o StrictHostKeyChecking=accept-new"
    local excl
    for entry in "${REMOTE_SOURCES[@]}"; do
        IFS='|' read -r src name <<< "$entry"
        link_args=()
        [[ -n "$prev" && -e "$prev/$name" ]] && link_args=(--link-dest="$prev/$name")
        excl=()
        [[ "$name" == hermes ]] && excl=("${remote_exclude_args[@]}")
        rsync -aH --numeric-ids -e "$ssh_cmd" "${excl[@]}" "${link_args[@]}" \
            "$REMOTE_HOST:$src" "$work/$name/"
        rc=$?
        if [[ $rc -ne 0 && $rc -ne 24 ]]; then
            log_error "rsync of $REMOTE_HOST:$src failed with exit $rc"
            failed=1
        fi
    done

    if [[ -f "$GRAFANA_DB" ]]; then
        if sqlite3 -readonly "$GRAFANA_DB" ".backup '$work/grafana.db'" \
            && [[ "$(sqlite3 "$work/grafana.db" 'PRAGMA integrity_check;')" == "ok" ]]; then
            log_success "Grafana database copied, integrity ok"
        else
            log_error "Grafana database backup failed or is corrupt"
            failed=1
        fi
    fi

    if [[ $failed -ne 0 ]]; then
        log_error "Keeping $work for inspection, newest good snapshot stays $(basename "${prev:-none}")"
        mv "$work" "$work.failed-$(date +%H%M%S)"
        write_metrics 0
        exit 1
    fi

    rm -rf "${DEST_ROOT:?}/$today"
    mv "$work" "$DEST_ROOT/$today"
    touch "$DEST_ROOT/$today"
    log_success "Snapshot $DEST_ROOT/$today complete"

    find "$DEST_ROOT" -mindepth 1 -maxdepth 1 -type d -name '20??-??-??' | sort | head -n -"$KEEP" \
        | while read -r old; do
            log_info "Pruning $old"
            rm -rf "$old"
        done
    find "$DEST_ROOT" -mindepth 1 -maxdepth 1 -name '*.failed-*' -mtime +"$KEEP" -exec rm -rf {} +

    write_metrics 1
}

main "$@"
