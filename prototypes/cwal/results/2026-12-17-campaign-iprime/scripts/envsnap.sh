#!/bin/bash
# Environment snapshot for one campaign item. usage: envsnap.sh ITEM DIR BIN...
item=$1 dir=$2; shift 2
echo "item: $item"
echo "date: $(date -Is)"
echo "kernel: $(uname -srm)"
echo "cpu: $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2-) ($(nproc) CPUs)"
echo "governor: $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor) driver=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver) epp=$(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference 2>/dev/null)"
echo "memory: $(grep MemTotal /proc/meminfo | awk '{print $2/1048576 " GiB"}') available=$(grep MemAvailable /proc/meminfo | awk '{print $2/1048576 " GiB"}')"
echo "filesystem: $(findmnt -no SOURCE,FSTYPE,OPTIONS -T "$dir")"
dev=$(findmnt -no SOURCE -T "$dir" | sed 's/\[.*//; s#/dev/##; s/[0-9]*$//')
[ -e /sys/block/$dev/queue/write_cache ] && echo "device: /dev/$dev model=$(cat /sys/block/$dev/device/model 2>/dev/null | xargs) write_cache=$(cat /sys/block/$dev/queue/write_cache) rotational=$(cat /sys/block/$dev/queue/rotational)"
command -v hdparm >/dev/null && echo "hdparm -W: $(hdparm -W /dev/$dev 2>&1 | tail -1)" || echo "hdparm: not installed"
echo "zig: $(zig version 2>/dev/null || /home/atawirtz/tools/zig-x86_64-linux-0.17.0/zig version)"
echo "python: $(python3 --version)"
echo "eatmydata in environment: ${LD_PRELOAD:-none}"
echo "loadavg: $(cat /proc/loadavg)"
echo "k3s: $(systemctl is-active k3s 2>/dev/null)"
for b in "$@"; do echo "binary: $(sha256sum "$b")"; done
echo "top processes by CPU:"
ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -8 | sed 's/^/  /'
