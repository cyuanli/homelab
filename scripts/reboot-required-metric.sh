#!/usr/bin/env bash
# Exports node_reboot_required for node-exporter's textfile collector.
set -euo pipefail

dir=/var/lib/node_exporter/textfile_collector
running=$(uname -r)
newest=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|^/boot/vmlinuz-||' | sort -V | tail -1)

required=0
since=0
if [ -n "$newest" ] && [ "$newest" != "$running" ]; then
    required=1
    # ctime: dpkg keeps the build date as mtime
    since=$(stat -c %Z "/boot/vmlinuz-$newest")
elif [ -e /run/reboot-required ]; then
    required=1
    since=$(stat -c %Y /run/reboot-required)
fi

mkdir -p "$dir"
tmp=$(mktemp "$dir/.reboot_required.XXXXXX")
cat > "$tmp" <<METRICS
# HELP node_reboot_required 1 if a newer kernel is installed or /run/reboot-required exists
# TYPE node_reboot_required gauge
node_reboot_required $required
# HELP node_reboot_required_since_timestamp_seconds When the reboot became required, 0 if not required
# TYPE node_reboot_required_since_timestamp_seconds gauge
node_reboot_required_since_timestamp_seconds $since
METRICS
chmod 644 "$tmp"
mv "$tmp" "$dir/reboot_required.prom"
