#!/bin/bash
# monitor.sh - watches an LVM volume and grows it when it is >= 90% full.
# Run as root:
#   sudo VG=myvgname LV=mylvname MOUNT=/mnt/lvtest ./monitor.sh
# When the VG is full it adds the spare partition NEWPART (default: partition 8).

VG=${VG:-myvgname}          # volume group name
LV=${LV:-mylvname}          # logical volume name
MOUNT=${MOUNT:-/mnt/lvtest} # where the LV is mounted
NEWPART=${NEWPART:-/dev/nvme0n1p8} # spare partition (must already exist) to add when the VG is full
LIMIT=90                    # grow when usage % reaches this (changeable)
STEP=256                    # grow by this many MB (changeable)
PIDFILE=/tmp/lv_monitor.pid

# Safety checks
[ "$(id -u)" -eq 0 ] || { echo "Run as root (use sudo)."; exit 1; }
mountpoint -q "$MOUNT" || { echo "$MOUNT is not a mount point - exiting."; exit 1; }

# Publish our PID so lvm can see we are alive; remove it when we exit.
echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"' EXIT

while true; do
    # Filesystem usage in % (digits only)
    usage=$(df --output=pcent "$MOUNT" | tail -1 | tr -dc '0-9')

    # One-line summary (sizes in MB)
    pv=$(pvs --noheadings --units m --nosuffix -o pv_name,pv_size,pv_free -S "vg_name=$VG" | xargs)
    vg=$(vgs --noheadings --units m --nosuffix -o vg_size,vg_free "$VG" | xargs)
    lv=$(lvs --noheadings --units m --nosuffix -o lv_size "$VG/$LV" | xargs)
    echo "$(date +%T) use=${usage}% | PV(name size free)=$pv | VG(size free)=$vg | LV=$lv"

    if [ "$usage" -ge "$LIMIT" ]; then
        free=$(vgs --noheadings --units m --nosuffix -o vg_free "$VG" | awk '{print int($1)}')
        if [ "$free" -ge "$STEP" ]; then
            echo ">> Growing LV by ${STEP}M"
            lvextend -r -L +${STEP}M "$VG/$LV"
        elif [ "$free" -gt 0 ]; then
            echo ">> Growing LV by the remaining ${free}M"
            lvextend -r -l +100%FREE "$VG/$LV"
        elif [ ! -b "$NEWPART" ]; then
            echo ">> WARNING: VG is full and $NEWPART does not exist. Create it first."
        elif [ -n "$(pvs --noheadings -o vg_name "$NEWPART" 2>/dev/null | xargs)" ]; then
            echo ">> WARNING: VG is full and $NEWPART is already in use. Add another disk."
        else
            echo ">> VG is full - adding $NEWPART to $VG"
            # </dev/null: if the partition has old data, pvcreate refuses instead of asking
            pvcreate "$NEWPART" </dev/null &&
            vgextend "$VG" "$NEWPART" &&
            lvextend -r -l +100%FREE "$VG/$LV"
        fi
    fi
    sleep 5
done
