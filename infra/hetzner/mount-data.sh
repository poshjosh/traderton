#!/usr/bin/env bash
set -euo pipefail

# Hetzner block-storage volumes are exposed under /dev/disk/by-id/ as
# scsi-0HC_Volume_<numeric-id>. The name is not stable, so match by prefix.
device=""
for attempt in {1..60}; do
  for candidate in /dev/disk/by-id/scsi-0HC_Volume_*; do
    # Skip the raw glob if no match.
    [[ -e "$candidate" ]] || continue
    # Skip the DVD-ROM / other non-volume entries.
    [[ "$(readlink -f "$candidate")" != /dev/sr* ]] || continue
    device="$candidate"
    break
  done
  [[ -n "$device" && -b "$device" ]] && break
  device=""
  sleep 2
done
[[ -n "$device" && -b "$device" ]] || { echo 'Traderton data volume is not attached' >&2; exit 1; }

# Format the volume on first use (Hetzner does not format it; automount=false).
# mkfs only when blkid AFFIRMATIVELY says there is no filesystem (exit 2, empty
# output) and wipefs sees no signature. Any other blkid failure aborts: this
# runs at every boot and must never reformat a volume it merely failed to probe.
if fs_type=$(blkid -s TYPE -o value "$device" 2>/dev/null); then blkid_status=0; else blkid_status=$?; fi
if [[ "$blkid_status" == 2 && -z "$fs_type" ]]; then
  signatures=$(wipefs -n "$device") || { echo "Cannot inspect ${device} with wipefs; refusing to format" >&2; exit 1; }
  [[ -z "$signatures" ]] || { echo "${device} has a signature blkid cannot identify; refusing to format" >&2; exit 1; }
  echo "Formatting ${device} as ext4 (first mount)"
  mkfs.ext4 -F "$device"
elif [[ "$blkid_status" != 0 ]]; then
  echo "blkid failed on ${device} (exit ${blkid_status}); refusing to format" >&2
  exit 1
fi
[[ "$(blkid -s TYPE -o value "$device")" == ext4 ]] || { echo 'Unexpected data volume filesystem' >&2; exit 1; }
install -d -m 0700 /srv/traderton
uuid=$(blkid -s UUID -o value "$device")
if ! mountpoint -q /srv/traderton; then
  mount -o noatime "UUID=$uuid" /srv/traderton
fi
[[ "$(findmnt -n -o UUID /srv/traderton)" == "$uuid" ]] || { echo 'Wrong volume mounted at /srv/traderton' >&2; exit 1; }
if ! grep -q "^UUID=$uuid " /etc/fstab; then
  printf 'UUID=%s /srv/traderton ext4 noatime,nofail 0 2\n' "$uuid" >> /etc/fstab
fi
install -d -m 0700 /srv/traderton/postgres /srv/traderton/redis