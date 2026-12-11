#!/usr/bin/env bash
# Automated, timing-aligned benchmark runner for G1..G4.
# Usage:
#   sudo ./scripts/run_bench.sh [iperf3_host|auto] [port] [duration] [parallel] [run_tag] [order:fwd|rev]
# Example:
#   sudo ./scripts/run_bench.sh auto 5201 30 8 r1 fwd
#   sudo ./scripts/run_bench.sh speedtest.tyo11.jp.leaseweb.net 5202 30 8 r2 rev

set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "[ERROR] This script must be run as root (sudo)." >&2
    exit 1
fi

HOST="${1:-auto}"
PORT="${2:-5201}"
DURATION="${3:-30}"
PARALLEL="${4:-8}"
RUN_TAG="${5:-bench}"
ORDER="${6:-fwd}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
RESULTS_DIR="${REPO_DIR}/results"
mkdir -p "${RESULTS_DIR}"

if [[ "${ORDER}" == "rev" ]]; then
    TARGET_GROUPS=(g4 g3 g2 g1)
else
    TARGET_GROUPS=(g1 g2 g3 g4)
fi

BPF_PID=""
cleanup() {
    if [[ -n "${BPF_PID}" ]] && kill -0 "${BPF_PID}" 2>/dev/null; then
        kill -INT "${BPF_PID}" 2>/dev/null || true
        wait "${BPF_PID}" 2>/dev/null || true
    fi
    "${SCRIPT_DIR}/apply_group.sh" reset >/dev/null 2>&1 || true
}
trap cleanup EXIT INT TERM

LOGS=()
for grp in "${TARGET_GROUPS[@]}"; do
    upper="${grp^^}"
    out_log="${RESULTS_DIR}/${upper}-rx_${RUN_TAG}.log"
    LOGS+=("${out_log}")

    echo "================================================================="
    echo "  Running ${upper} -> ${out_log}"
    echo "================================================================="
    "${SCRIPT_DIR}/apply_group.sh" "${grp}"

    cur_host="${HOST}"
    cur_port="${PORT}"
    success=0

    for attempt in 1 2 3; do
        if [[ "${cur_host}" == "auto" ]] || [[ "${attempt}" -gt 1 ]]; then
            echo "[+] Probing available iperf3 server (attempt ${attempt}/3)..."
            if ! picked="$("${SCRIPT_DIR}/traffic_gen.sh" pick-server "${cur_host}" "${cur_port}")"; then
                echo "[ERROR] No available public iperf3 server found." >&2
                exit 1
            fi
            cur_host="${picked%% *}"
            cur_port="${picked##* }"
            echo "[+] Selected: ${cur_host}:${cur_port}"
        fi

        rm -f "${out_log}"
        bpftrace "${SCRIPT_DIR}/rx_irq_flow_latency.bt" -o "${out_log}" &
        BPF_PID=$!

        # Wait until probes are attached and tracing has started
        ready=0
        for _ in $(seq 1 50); do
            if [[ -f "${out_log}" ]] && grep -q "Tracing RX path" "${out_log}" 2>/dev/null; then
                ready=1
                break
            fi
            sleep 0.2
        done
        if [[ "${ready}" -eq 0 ]]; then
            echo "[!] bpftrace startup wait timed out; continuing after brief pause."
            sleep 1
        fi

        if "${SCRIPT_DIR}/traffic_gen.sh" run-iperf "${cur_host}" "${DURATION}" "${PARALLEL}" "${cur_port}"; then
            success=1
        else
            echo "[!] iperf3 failed (likely busy/timeout on ${cur_host}:${cur_port}); retrying with another server..."
            cur_host="auto"
        fi

        kill -INT "${BPF_PID}" 2>/dev/null || true
        wait "${BPF_PID}" 2>/dev/null || true
        BPF_PID=""

        if [[ "${success}" -eq 1 ]]; then
            break
        fi
        rm -f "${out_log}"
        sleep 1
    done

    if [[ "${success}" -eq 0 ]]; then
        echo "[ERROR] Failed to complete ${upper} after 3 attempts." >&2
        exit 1
    fi

    sleep 2
done

echo "================================================================="
echo "  Summary (${RUN_TAG}, order=${ORDER})"
echo "================================================================="
python3 "${SCRIPT_DIR}/hist_percentiles.py" --table "${LOGS[@]}"
