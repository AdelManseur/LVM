#!/usr/bin/env bash
#
# monitor_lv.sh - watches a PV, VG and LV; when the filesystem on the LV
# reaches THRESHOLD% usage (default 90, i.e. only 10% free), it extends
# the LV (and the filesystem, via lvextend -r) by STEP_MB.
#
# Usage (as root):
#   VG=vg0 LV=lv0 MOUNT=/mnt/lvtest ./monitor_lv.sh
#
# Optional env vars:
#   THRESHOLD=90    usage % that triggers an extension
#   STEP_MB=256     how much to grow the LV each time
#   INTERVAL=5      seconds between checks
#
# If the VG has less free space than STEP_MB, the LV takes whatever is left.
# If the VG is completely full, the script warns you to add a new PV.

set -u

VG="${VG:-vg1}"
LV="${LV:-lv1}"
MOUNT="${MOUNT:-/mnt/lvtest}"
THRESHOLD="${THRESHOLD:-90}"
STEP_MB="${STEP_MB:-256}"
INTERVAL="${INTERVAL:-5}"

LV_PATH="/dev/${VG}/${LV}"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

if [[ $EUID -ne 0 ]]; then
    echo "Run as root (LVM commands need it)." >&2
    exit 1
fi

if ! lvs "${VG}/${LV}" >/dev/null 2>&1; then
    echo "Logical volume ${VG}/${LV} not found." >&2
    exit 1
fi

if ! mountpoint -q "$MOUNT"; then
    echo "$MOUNT is not a mount point." >&2
    exit 1
fi

# Integer value (MiB) of a vgs/lvs/pvs field, no decimals.
mb() { awk '{printf "%d", $1}'; }

vg_free_mb() { vgs --noheadings --units m --nosuffix -o vg_free "$VG" | mb; }

usage_pct() { df --output=pcent "$MOUNT" | tail -n1 | tr -dc '0-9'; }

show_status() {
    local pv_info vg_info lv_info
    pv_info=$(pvs --noheadings --units m --nosuffix -o pv_name,pv_size,pv_free \
              --select "vg_name=${VG}" 2>/dev/null | awk '{printf "%s size=%dM free=%dM; ", $1,$2,$3}')
    vg_info=$(vgs --noheadings --units m --nosuffix -o vg_size,vg_free "$VG" \
              | awk '{printf "size=%dM free=%dM", $1,$2}')
    lv_info=$(lvs --noheadings --units m --nosuffix -o lv_size "${VG}/${LV}" \
              | awk '{printf "size=%dM", $1}')
    log "PV: ${pv_info}"
    log "VG(${VG}): ${vg_info} | LV(${LV}): ${lv_info} | FS usage: $(usage_pct)%"
}

extend_lv() {
    local free
    free=$(vg_free_mb)

    if (( free <= 0 )); then
        log "WARNING: VG '${VG}' has no free extents. Add a disk, e.g.:"
        log "         pvcreate /dev/sdX && vgextend ${VG} /dev/sdX"
        return 1
    fi

    if (( free >= STEP_MB )); then
        log "Extending ${LV_PATH} by ${STEP_MB}M (and resizing filesystem)..."
        lvextend -r -L "+${STEP_MB}M" "$LV_PATH"
    else
        log "Only ${free}M free in VG; using all remaining space..."
        lvextend -r -l +100%FREE "$LV_PATH"
    fi
}

trap 'log "Monitor stopped."; exit 0' INT TERM

log "Monitoring ${LV_PATH} mounted on ${MOUNT} (threshold ${THRESHOLD}%, step ${STEP_MB}M, every ${INTERVAL}s)"
show_status

while true; do
    pct=$(usage_pct)

    if [[ -n "$pct" ]] && (( pct >= THRESHOLD )); then
        log "Usage is ${pct}% (>= ${THRESHOLD}%) - extension needed."
        if extend_lv; then
            log "Extension done."
        fi
        show_status
    else
        log "OK: ${pct}% used"
    fi

    sleep "$INTERVAL"
done
