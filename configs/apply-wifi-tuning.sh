#!/bin/bash
# ==============================================================================
# /usr/local/bin/apply-wifi-tuning.sh
# Zero-delay, zero-polling, deterministic G3 Pure-RPS Wi-Fi Tuning
# ==============================================================================

set -euo pipefail

IFACE="wlan0"
SYSFS_NET="/sys/class/net/${IFACE}"

# 1. Deterministic IRQ affinity via sysfs (Direct hardware link, zero polling)
if [ -r "${SYSFS_NET}/device/irq" ]; then
    IRQ=$(cat "${SYSFS_NET}/device/irq")
    AFFINITY_LIST="/proc/irq/${IRQ}/smp_affinity_list"
    if [ -w "${AFFINITY_LIST}" ]; then
        echo "2-3" > "${AFFINITY_LIST}"
    fi
fi

# 2. Pure RPS to Core 4-5 (Mask 0x0030) with RFS disabled
RX0_DIR="${SYSFS_NET}/queues/rx-0"
if [ -d "${RX0_DIR}" ]; then
    [ -w "${RX0_DIR}/rps_cpus" ] && echo "0030" > "${RX0_DIR}/rps_cpus"
    [ -w "${RX0_DIR}/rps_flow_cnt" ] && echo 0 > "${RX0_DIR}/rps_flow_cnt"
fi

# 3. Reload unified sysctl (Anti-Corking, BBR, Pure RPS, Backlog=1000)
if [ -f "/etc/sysctl.d/99-network-performance.conf" ]; then
    /usr/bin/sysctl -p /etc/sysctl.d/99-network-performance.conf >/dev/null 2>&1
fi
