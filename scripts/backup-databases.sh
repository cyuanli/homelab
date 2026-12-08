#!/usr/bin/env bash
# borgmatic before_backup hook. borgmatic archives only file trees under
# /media/data, and Nextcloud/Immich files are unrestorable without their DBs.
# Always exits 0: one unreachable DB must not abort the whole run, failures
# surface as metrics instead (DatabaseDumpFailed / DatabaseDumpStale).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=utils/common.sh
source "$SCRIPT_DIR/utils/common.sh"

# shellcheck source=utils/metrics.sh
source "$SCRIPT_DIR/utils/metrics.sh"

# Must sit under a borgmatic source_directory or dumps never get archived.
DUMP_DIR="${DUMP_DIR:-/media/data/db-dumps}"

# Mirrors borgmatic.service, for manual sudo runs where the invoking user's
# ~/.kube/config is out of reach.
if [[ -z "${KUBECONFIG:-}" && -r /etc/rancher/k3s/k3s.yaml ]]; then
    export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
fi

# name|namespace|pod selector|engine|user|database name
DATABASES=(
    "immich|cloud|app=immich-postgres|postgres|immich|immich"
    "nextcloud|cloud|app=postgres|postgres|nextcloud|nextcloud"
    "home-assistant|automation|app=mariadb-home-assistant|mariadb|root|homeassistant"
)

# MARIADB_HOST in the pod is '%', which the client would read as a hostname
PG_DUMP='pg_dump --clean --if-exists --username="$1" --dbname="$2"'
PG_DONE='PostgreSQL database dump complete'
MARIADB_DUMP='mariadb-dump -h127.0.0.1 --single-transaction --quick --routines --events --add-drop-database --user="$1" --password="$MARIADB_ROOT_PASSWORD" --databases "$2"'
MARIADB_DONE='-- Dump completed on'


# Grouped per family, not per database: node_exporter drops the whole file if
# samples of a family are interleaved.
SUCCESS_LINES=""
SIZE_LINES=""
TIMESTAMP_LINES=""

# Terminating pods still report phase=Running, so deletionTimestamp must be
# filtered too. Keep stderr: without it a dead kubeconfig, an unreachable API
# and an absent pod all look identical. Errors go to POD_ERROR because log_*
# writes to stdout, which $(...) would splice into the returned pod name.
POD_ERROR=""
find_postgres_pod() {
    local namespace="$1" selector="$2"
    local out
    POD_ERROR=""

    if ! out="$(kubectl get pod -n "$namespace" -l "$selector" \
        -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{if eq .status.phase "Running"}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}{{end}}' 2>&1)"; then
        # Actionable message is the last one, after klog E-prefixed noise.
        POD_ERROR="$(printf '%s\n' "$out" | grep -v '^E[0-9]\{4\} ' | tail -1)"
        return 1
    fi

    printf '%s\n' "$out" | head -1
}

record() {
    local name="$1" status="$2"

    local target="$DUMP_DIR/${name}.sql"

    local size=0
    [[ -f "$target" ]] && size="$(stat -c %s "$target")"

    SUCCESS_LINES+=$(export_gauge_line "homelab_db_dump_success" "$status" "database=\"$name\"")
    SUCCESS_LINES+=$'\n'
    SIZE_LINES+=$(export_gauge_line "homelab_db_dump_size_bytes" "$size" "database=\"$name\"")
    SIZE_LINES+=$'\n'

    # mtime of the file on disk, never "now", and emitted on failure too, or
    # DatabaseDumpStale stops firing exactly when it matters. Missing file
    # reports 0, which still trips the alert.
    local mtime=0
    [[ -f "$target" ]] && mtime="$(stat -c %Y "$target")"
    TIMESTAMP_LINES+=$(export_gauge_line "homelab_db_dump_timestamp_seconds" "$mtime" "database=\"$name\"")
    TIMESTAMP_LINES+=$'\n'
}

dump_database() {
    local name="$1" namespace="$2" selector="$3" engine="$4" user="$5" dbname="$6"
    local target="$DUMP_DIR/${name}.sql"
    local partial="${target}.part"

    log_info "Dumping database '$name' ($namespace/$dbname)"

    local pod
    if ! pod="$(find_postgres_pod "$namespace" "$selector")"; then
        log_error "kubectl lookup failed for '$name': $POD_ERROR"
        record "$name" 0
        return 1
    fi
    if [[ -z "$pod" ]]; then
        log_error "No running postgres pod for '$name' (selector: $selector in $namespace)"
        record "$name" 0
        return 1
    fi

    local dump_cmd done_marker
    case "$engine" in
        postgres) dump_cmd="$PG_DUMP" done_marker="$PG_DONE" ;;
        mariadb) dump_cmd="$MARIADB_DUMP" done_marker="$MARIADB_DONE" ;;
        *) log_error "Unknown engine '$engine' for '$name'"; record "$name" 0; return 1 ;;
    esac

    local err attempt meta remote size sum
    err="$(mktemp)"

    for attempt in 1 2 3; do
        meta="$(kubectl exec -n "$namespace" "$pod" -- sh -c '
            f=$(mktemp /tmp/db-dump.XXXXXX) || exit 1
            if ! eval "$3" >"$f" 2>"$f.err"; then
                head -c 200 "$f.err" >&2; rm -f "$f" "$f.err"; exit 2
            fi
            rm -f "$f.err"
            if ! tail -n 5 "$f" | grep -qF -- "$4"; then
                echo "dump output incomplete" >&2; rm -f "$f"; exit 3
            fi
            echo "DUMPMETA $f $(stat -c %s "$f") $(sha256sum "$f" | cut -d" " -f1)"
        ' sh "$user" "$dbname" "$dump_cmd" "$done_marker" 2>"$err" | grep '^DUMPMETA ')"

        if [[ -z "$meta" ]]; then
            log_warning "In-pod pg_dump failed for '$name' attempt $attempt/3: $(grep -v '^nvidia driver' "$err" | head -c 200)"
        else
            read -r _ remote size sum <<< "$meta"
            if ! fetch_remote_file "$namespace" "$pod" "$remote" "$size" "$partial"; then
                log_warning "Copy of '$name' stalled at $(stat -c %s "$partial") of $size bytes, attempt $attempt/3"
            elif [[ "$(sha256sum "$partial" | cut -d' ' -f1)" != "$sum" ]]; then
                log_warning "Checksum mismatch for '$name', attempt $attempt/3"
            elif [[ "$(head -c 2 "$partial")" != "--" && "$(head -c 2 "$partial")" != "/*" ]]; then
                log_warning "Dump for '$name' does not start with a SQL comment, attempt $attempt/3"
            else
                kubectl exec -n "$namespace" "$pod" -- rm -f "$remote" >/dev/null 2>&1
                break
            fi
            kubectl exec -n "$namespace" "$pod" -- rm -f "$remote" >/dev/null 2>&1
        fi

        rm -f "$partial"
        if [[ $attempt -eq 3 ]]; then
            rm -f "$err"
            log_error "All 3 dump attempts failed for '$name' - keeping previous dump"
            record "$name" 0
            return 1
        fi
        sleep 5
    done

    rm -f "$err"

    chmod 600 "$partial"
    mv "$partial" "$target"

    log_success "Dumped '$name' ($(numfmt --to=iec "$size"), sha256 verified)"
    record "$name" 1
    return 0
}

# kubectl exec truncates stdout (kubernetes#124571) and the nvidia runtime prepends a notice to it
fetch_remote_file() {
    local namespace="$1" pod="$2" remote="$3" size="$4" out="$5"
    local marker="__DUMP_BEGIN_${RANDOM}${RANDOM}__"
    local chunk have off try
    chunk="$(mktemp)"
    : > "$out"

    for try in $(seq 1 20); do
        have="$(stat -c %s "$out")"
        [[ $have -ge $size ]] && break
        kubectl exec -n "$namespace" "$pod" -- sh -c 'printf "%s\n" "$1"; tail -c +"$2" "$3"' \
            sh "$marker" "$((have + 1))" "$remote" > "$chunk" 2>/dev/null
        off="$(grep -a -b -m1 -x -F "$marker" "$chunk" | cut -d: -f1)"
        [[ -n "$off" ]] || continue
        tail -c +"$((off + ${#marker} + 2))" "$chunk" >> "$out"
    done

    rm -f "$chunk"
    [[ $(stat -c %s "$out") -eq $size ]]
}

main() {
    # ssd-mirror and borgmatic both call this; the second waits, then dumps fresh
    exec 9> /run/backup-databases.lock
    if ! flock -w 3600 9; then
        log_error "Another dump run held the lock for an hour, skipping"
        exit 0
    fi

    # Probed up front so the log names the real fault instead of reporting
    # every database as individually missing.
    local api_ok=1 api_err
    if ! command_exists kubectl; then
        api_ok=0
        api_err="kubectl not found"
        log_error "kubectl not found - cannot dump databases"
    elif ! api_err="$(kubectl get --raw='/readyz' 2>&1 | grep -v '^E[0-9]\{4\} ' | tail -1)"; then
        api_ok=0
    elif [[ "$api_err" != "ok" ]]; then
        api_ok=0
    fi

    if [[ $api_ok -eq 0 ]]; then
        log_error "Cannot reach the Kubernetes API - no databases can be dumped"
        log_error "  kubectl: $api_err"
        log_error "  KUBECONFIG=${KUBECONFIG:-<unset>}, running as $(id -un)"
    fi

    # 0700: dumps hold every password hash and session token. /media/data is
    # NFS-exported with no_root_squash, so any node root can still read them.
    mkdir -p "$DUMP_DIR"
    chmod 700 "$DUMP_DIR"

    local failed=0
    for entry in "${DATABASES[@]}"; do
        IFS='|' read -r name namespace selector engine user dbname <<< "$entry"

        # Record the failure for alerting, skip the doomed kubectl calls that
        # would bury the real cause under klog output.
        if [[ $api_ok -eq 0 ]]; then
            log_error "Skipping '$name' - Kubernetes API unreachable"
            record "$name" 0
            failed=$((failed + 1))
            continue
        fi

        dump_database "$name" "$namespace" "$selector" "$engine" "$user" "$dbname" || failed=$((failed + 1))
    done

    local content=""
    content+=$(export_gauge_header "homelab_db_dump_success" "Whether the last database dump attempt succeeded (1=success, 0=failed)")
    content+=$'\n'
    content+="$SUCCESS_LINES"
    content+=$(export_gauge_header "homelab_db_dump_size_bytes" "Size in bytes of the database dump currently on disk")
    content+=$'\n'
    content+="$SIZE_LINES"
    content+=$(export_gauge_header "homelab_db_dump_timestamp_seconds" "Modification time of the database dump currently on disk (0=no dump)")
    content+=$'\n'
    content+="$TIMESTAMP_LINES"

    write_metric_file "db-dumps.prom" "$content"

    if [[ $failed -gt 0 ]]; then
        log_warning "$failed of ${#DATABASES[@]} database dumps failed - backup continues with the previous dump(s)"
    else
        log_success "All ${#DATABASES[@]} database dumps completed"
    fi

    # Deliberately 0, see header.
    exit 0
}

main "$@"
