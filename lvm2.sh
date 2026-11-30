#!/bin/bash
# simple_monitor.sh - extends the LV by 256M whenever the filesystem is 90% full.
# Run as root: sudo VG=vg1 LV=lv1 MOUNT=/mnt/lvtest ./simple_monitor.sh

VG=${VG:-vg1}
LV=${LV:-lv1}
MOUNT=${MOUNT:-/mnt/lvtest}

# make sure we're monitoring the LV and not the parent filesystem
mountpoint -q "$MOUNT" || { echo "$MOUNT is not a mount point"; exit 1; }

# tell simple_stress we're running (removed again when we exit)
echo $$ > /tmp/lv_monitor.pid
trap 'rm -f /tmp/lv_monitor.pid' EXIT

while true; do
    use=$(df --output=pcent "$MOUNT" | tail -1 | tr -dc '0-9')
    pv=$(pvs --noheadings --units g -o pv_name,pv_size,pv_free --select vg_name=$VG | awk '{printf "%s %s (free %s)", $1,$2,$3}')
    vg=$(vgs --noheadings --units g -o vg_size,vg_free "$VG" | awk '{printf "%s (free %s)", $1,$2}')
    lv=$(lvs --noheadings --units g -o lv_size "$VG/$LV" | xargs)

    echo "$(date +%T) | usage ${use}% | PV $pv | VG $vg | LV $lv"

    if [ "$use" -ge 90 ]; then
        free=$(vgs --noheadings --units m --nosuffix -o vg_free "$VG" | cut -d. -f1 | tr -d ' ')

        if [ "$free" -ge 256 ]; then
            echo ">>> 90% reached, extending $LV by 256M"
            lvextend -r -L +256M /dev/$VG/$LV
        elif [ "$free" -gt 0 ]; then
            echo ">>> 90% reached, only ${free}M left, using all of it"
            lvextend -r -l +100%FREE /dev/$VG/$LV
        else
            echo "!!! VG is full, add a disk: pvcreate /dev/sdX && vgextend $VG /dev/sdX"
        fi
    fi

    sleep 5
done
