#!/bin/bash
# energy.sh - runs ./lvm and ./monitor.sh together and measures them:
# CPU time, peak RAM, data written to disk, and energy (CPU package + RAM).
# Run as root, in the folder that contains ./lvm and ./monitor.sh:
#   sudo VG=vg1 LV=lv1 MOUNT=/mnt/lvtest ./energy.sh [seconds]

DURATION=${1:-60}                  # length of the test in seconds
IDLE=${IDLE:-10}                   # seconds of baseline (nothing of ours running)
VG=${VG:-myvgname}
LV=${LV:-mylvname}
MOUNT=${MOUNT:-/mnt/lvtest}
MAXMB=${MAXMB:-50}                 # max file size given to lvm
WATTS=${WATTS:-10}                 # only for the rough estimate if there is no sensor
RAPL=${RAPL:-/sys/class/powercap/intel-rapl:0}   # CPU energy counter (Intel and AMD)
export VG LV MOUNT                 # so monitor.sh sees the same settings

# Safety checks
[ "$(id -u)" -eq 0 ] || { echo "Run as root (use sudo)."; exit 1; }
[ -x ./lvm ] && [ -x ./monitor.sh ] || { echo "I need ./lvm and ./monitor.sh here."; exit 1; }
mountpoint -q "$MOUNT" || { echo "$MOUNT is not a mount point - exiting."; exit 1; }

# Is there an energy sensor? Also look for a RAM ("dram") sub-counter.
HAVE_RAPL=0
[ -r "$RAPL/energy_uj" ] && HAVE_RAPL=1
DRAM=$(grep -lx dram "$RAPL":*/name 2>/dev/null | head -1 | xargs -r dirname)

uj() { cat "$1/energy_uj"; }       # read an energy counter (microjoules)

# joules DIR START END -> joules used between two readings (the counter can wrap)
joules() {
    awk -v a="$2" -v b="$3" -v m="$(cat "$1/max_energy_range_uj")" \
        'BEGIN { d = b - a; if (d < 0) d += m; printf "%.2f", d / 1e6 }'
}

# row NAME PID -> prints one line of numbers read from /proc
TOTAL_CPU=0
row() {
    # utime, stime, cutime, cstime (this process + its children), in clock ticks
    cpu=$(sed 's/.*) //' /proc/$2/stat | awk -v t="$(getconf CLK_TCK)" '{print ($12+$13+$14+$15)/t}')
    ram=$(awk '/VmHWM/ {print $2/1024}' /proc/$2/status)          # peak RAM
    wr=$(awk '/^write_bytes/ {print $2/1048576}' /proc/$2/io)     # bytes sent to disk
    TOTAL_CPU=$(awk -v a="$TOTAL_CPU" -v b="$cpu" 'BEGIN { print a + b }')
    awk -v n="$1" -v c="$cpu" -v d="$DURATION" -v r="$ram" -v w="$wr" \
        'BEGIN { printf "%-12s %8.2f %8.2f %10.1f %12.1f\n", n, c, 100 * c / d, r, w }'
}

# 1) Baseline: how much power does the machine use when we do nothing?
if [ "$HAVE_RAPL" -eq 1 ]; then
    echo "Measuring idle power for ${IDLE}s - please do not use the computer..."
    a=$(uj "$RAPL"); sleep "$IDLE"; b=$(uj "$RAPL")
    IDLE_W=$(awk -v j="$(joules "$RAPL" "$a" "$b")" -v t="$IDLE" 'BEGIN { printf "%.2f", j / t }')
fi

# 2) Start the monitor first (lvm waits for its PID file), then lvm
LV_BEFORE=$(lvs --noheadings --units m --nosuffix -o lv_size "$VG/$LV" | xargs)
./monitor.sh >/dev/null &
MPID=$!
sleep 1
kill -0 "$MPID" 2>/dev/null || { echo "monitor.sh did not start."; exit 1; }
./lvm "$MOUNT" "$MAXMB" >/dev/null &
LPID=$!
trap 'kill $LPID $MPID 2>/dev/null' EXIT     # stop both if I press Ctrl+C

# 3) Measure for DURATION seconds
echo "Running both programs for ${DURATION}s..."
if [ "$HAVE_RAPL" -eq 1 ]; then
    P0=$(uj "$RAPL"); [ -n "$DRAM" ] && D0=$(uj "$DRAM")
fi
sleep "$DURATION"
if [ "$HAVE_RAPL" -eq 1 ]; then
    P1=$(uj "$RAPL"); [ -n "$DRAM" ] && D1=$(uj "$DRAM")
fi

# 4) Results (read while the programs are still alive, then stop them)
echo
printf "%-12s %8s %8s %10s %12s\n" program "CPU(s)" "CPU(%)" "RAM(MB)" "written(MB)"
row lvm "$LPID"
row monitor.sh "$MPID"
echo "(CPU % = share of ONE core over the test; RAM = peak)"
kill "$LPID" "$MPID" 2>/dev/null
wait 2>/dev/null
LV_AFTER=$(lvs --noheadings --units m --nosuffix -o lv_size "$VG/$LV" | xargs)
echo "LV size: $LV_BEFORE MB -> $LV_AFTER MB"
echo

if [ "$HAVE_RAPL" -eq 1 ]; then
    awk -v j="$(joules "$RAPL" "$P0" "$P1")" -v w="$IDLE_W" -v t="$DURATION" 'BEGIN {
        printf "CPU energy during test : %.2f J  (average %.2f W)\n", j, j / t
        printf "Idle baseline          : %.2f W\n", w
        printf "Extra caused by us     : %.2f J  (%.2f W)\n", j - w * t, (j - w * t) / t }'
    [ -n "$DRAM" ] && echo "RAM (DRAM) energy      : $(joules "$DRAM" "$D0" "$D1") J"
else
    echo "No energy sensor found (virtual machine?)."
    awk -v c="$TOTAL_CPU" -v w="$WATTS" 'BEGIN {
        printf "Rough estimate: %.2f CPU-seconds x %d W = %.1f J\n", c, w, c * w }'
fi
