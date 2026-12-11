#!/usr/bin/env bash
# Experimental Group Switcher for IRQ & RPS/Flow-Limit Research
# Usage: sudo ./apply_group.sh [g1|g2|g3|g4|status|reset]

set -euo pipefail

DEFAULT_IRQ=$(awk '/mt7921e/ { gsub(/:/, "", $1); print $1; exit }' /proc/interrupts 2>/dev/null || true)
IRQ_NUM="${IRQ_NUM:-${DEFAULT_IRQ:-123}}"
NIC_IF="${NIC_IF:-wlan0}"
RPS_PATH="/sys/class/net/${NIC_IF}/queues/rx-0/rps_cpus"
FLOW_CNT_PATH="/sys/class/net/${NIC_IF}/queues/rx-0/rps_flow_cnt"
G4_BACKLOG="${G4_BACKLOG:-256}"

if [[ $EUID -ne 0 ]]; then
   echo "[ERROR] This script must be run as root (sudo)." 
   exit 1
fi

print_status() {
    echo "=================================================="
    echo "  Current Network & IRQ Affinity Status"
    echo "=================================================="
    echo -n "IRQ ${IRQ_NUM} affinity list : "
    cat "/proc/irq/${IRQ_NUM}/smp_affinity_list" 2>/dev/null || echo "N/A"
    echo -n "IRQ ${IRQ_NUM} effective cpu : "
    cat "/proc/irq/${IRQ_NUM}/effective_affinity_list" 2>/dev/null || echo "N/A"
    echo -n "IRQ ${IRQ_NUM} affinity mask : "
    cat "/proc/irq/${IRQ_NUM}/smp_affinity" 2>/dev/null || echo "N/A"
    echo -n "irqbalance service         : "
    systemctl is-active irqbalance 2>/dev/null || echo "inactive/unknown"
    
    if [[ -f "${RPS_PATH}" ]]; then
        echo -n "${NIC_IF} rps_cpus             : "
        cat "${RPS_PATH}"
    fi
    if [[ -f "${FLOW_CNT_PATH}" ]]; then
        echo -n "${NIC_IF} rps_flow_cnt         : "
        cat "${FLOW_CNT_PATH}"
    fi

    echo -n "rps_sock_flow_entries      : "
    sysctl -n net.core.rps_sock_flow_entries 2>/dev/null || echo "N/A"
    
    echo -n "netdev_max_backlog         : "
    sysctl -n net.core.netdev_max_backlog 2>/dev/null || echo "N/A"
    
    echo -n "flow_limit_cpu_bitmap      : "
    sysctl -n net.core.flow_limit_cpu_bitmap 2>/dev/null || echo "N/A"

    echo "--- Live Interrupt Counts (IRQ ${IRQ_NUM}) ---"
    grep -E "^[[:space:]]*${IRQ_NUM}:" /proc/interrupts || true
    echo "=================================================="
}

apply_g1() {
    echo "[+] Applying Group 1: Default Baseline (All cores, RPS/RFS/Flow disabled)"
    echo "0-15" > "/proc/irq/${IRQ_NUM}/smp_affinity_list"
    if [[ -f "${RPS_PATH}" ]]; then echo "0" > "${RPS_PATH}"; fi
    if [[ -f "${FLOW_CNT_PATH}" ]]; then echo "0" > "${FLOW_CNT_PATH}"; fi
    sysctl -w net.core.rps_sock_flow_entries=0 >/dev/null 2>&1 || true
    sysctl -w net.core.flow_limit_cpu_bitmap=0 >/dev/null 2>&1 || true
    sysctl -w net.core.netdev_max_backlog=1000 >/dev/null 2>&1 || true
    if ! systemctl is-active --quiet irqbalance 2>/dev/null; then
        echo "[!] Note: irqbalance is inactive; PCI-MSI IRQ ${IRQ_NUM} may stay on a single effective CPU."
    fi
    echo "[✓] Group 1 active."
}

apply_g2() {
    echo "[+] Applying Group 2: IRQ Pinned Only (IRQ ${IRQ_NUM} -> Core 2-3, RPS/RFS disabled)"
    echo "2-3" > "/proc/irq/${IRQ_NUM}/smp_affinity_list"
    if [[ -f "${RPS_PATH}" ]]; then echo "0" > "${RPS_PATH}"; fi
    if [[ -f "${FLOW_CNT_PATH}" ]]; then echo "0" > "${FLOW_CNT_PATH}"; fi
    sysctl -w net.core.rps_sock_flow_entries=0 >/dev/null 2>&1 || true
    sysctl -w net.core.flow_limit_cpu_bitmap=0 >/dev/null 2>&1 || true
    sysctl -w net.core.netdev_max_backlog=1000 >/dev/null 2>&1 || true
    echo "[✓] Group 2 active."
}

apply_g3() {
    echo "[+] Applying Group 3: IRQ + RPS (IRQ ${IRQ_NUM} -> Core 2-3, RPS -> Core 4-5, RFS disabled)"
    echo "2-3" > "/proc/irq/${IRQ_NUM}/smp_affinity_list"
    if [[ -f "${RPS_PATH}" ]]; then echo "0030" > "${RPS_PATH}"; fi
    # Disable RFS so rps_sock_flow_entries does not override rps_cpus (0030) to app CPUs
    if [[ -f "${FLOW_CNT_PATH}" ]]; then echo "0" > "${FLOW_CNT_PATH}"; fi
    sysctl -w net.core.rps_sock_flow_entries=0 >/dev/null 2>&1 || true
    sysctl -w net.core.flow_limit_cpu_bitmap=0 >/dev/null 2>&1 || true
    sysctl -w net.core.netdev_max_backlog=1000 >/dev/null 2>&1 || true
    echo "[✓] Group 3 active."
}

apply_g4() {
    echo "[+] Applying Group 4: Full Manual (IRQ Core 2-3, RPS Core 4-5, RFS disabled, Flow Limit Core 4-5, Backlog=${G4_BACKLOG})"
    echo "2-3" > "/proc/irq/${IRQ_NUM}/smp_affinity_list"
    if [[ -f "${RPS_PATH}" ]]; then echo "0030" > "${RPS_PATH}"; fi
    # Disable RFS so packets steer to RPS Core 4-5 where Flow Limit bitmap 0030 applies
    if [[ -f "${FLOW_CNT_PATH}" ]]; then echo "0" > "${FLOW_CNT_PATH}"; fi
    sysctl -w net.core.rps_sock_flow_entries=0 >/dev/null 2>&1 || true
    # 0030 in hex = bit 4 and 5 (CPU 4, 5)
    sysctl -w net.core.flow_limit_cpu_bitmap=0030 >/dev/null 2>&1 || true
    # Low backlog to trigger Flow Limit when queue > 50% (override via G4_BACKLOG=64 etc.)
    sysctl -w net.core.netdev_max_backlog="${G4_BACKLOG}" >/dev/null 2>&1 || true
    echo "[✓] Group 4 active."
}

reset_production() {
    echo "[+] Resetting to Production Tuned State (Core 2-3, RPS Core 4-5, RFS enabled, Backlog 10000)"
    echo "2-3" > "/proc/irq/${IRQ_NUM}/smp_affinity_list"
    if [[ -f "${RPS_PATH}" ]]; then echo "0030" > "${RPS_PATH}"; fi
    if [[ -f "${FLOW_CNT_PATH}" ]]; then echo "8192" > "${FLOW_CNT_PATH}"; fi
    sysctl -w net.core.rps_sock_flow_entries=32768 >/dev/null 2>&1 || true
    sysctl -w net.core.flow_limit_cpu_bitmap=0030 >/dev/null 2>&1 || true
    sysctl -w net.core.netdev_max_backlog=10000 >/dev/null 2>&1 || true
    echo "[✓] Production state restored."
}

MODE="${1:-status}"

case "${MODE}" in
    g1|G1)
        apply_g1
        print_status
        ;;
    g2|G2)
        apply_g2
        print_status
        ;;
    g3|G3)
        apply_g3
        print_status
        ;;
    g4|G4)
        apply_g4
        print_status
        ;;
    status)
        print_status
        ;;
    reset)
        reset_production
        print_status
        ;;
    *)
        echo "Usage: sudo $0 [g1|g2|g3|g4|status|reset]"
        exit 1
        ;;
esac
