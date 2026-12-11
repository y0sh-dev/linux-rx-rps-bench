#!/usr/bin/env bash
# Advanced Traffic Generator for IRQ/RPS/Flow-Limit Benchmark
# Supports: Public iperf3 auto-discovery, port scanning, and reliable CDN burst streaming.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVERS_CACHE="${SCRIPT_DIR}/.servers_cache.txt"

# Curated High-Bandwidth Public iperf3 Servers (Japan, East Asia, and US West Coast)
# Format: "host:start_port-end_port" or "host:port"
DEFAULT_TARGETS=(
    # Japan (Tokyo)
    "speedtest.tyo11.jp.leaseweb.net:5201-5208"
    "89.187.160.1:5201"
    "jp-tyo.speedtest.clouvider.net:5201-5205"
    "speedtest.tokyo.linode.com:5201"
    # Singapore & Hong Kong (Asia low-latency peers)
    "speedtest.singapore.linode.com:5201"
    "speedtest.uztelecom.uz:5200-5209"
    "speedtest.sg1.sg.leaseweb.net:5201-5208"
    "speedtest.hkg1.hk.leaseweb.net:5201-5208"
    "iperf.biznetnetworks.com:5201-5203"
    # US West Coast (High-capacity, very low congestion from JP)
    "speedtest.fremont.linode.com:5201"
    "speedtest.sea01.us.leaseweb.net:5201-5208"
    "speedtest.sjc01.us.leaseweb.net:5201-5208"
)

fetch_online_servers() {
    echo "[+] Fetching latest live public iperf3 server database..."
    local api_url="https://export.iperf3serverlist.net/listed_iperf3_servers.json"
    local tmp_json
    tmp_json="$(mktemp)"
    if curl -sSL --connect-timeout 5 "${api_url}" -o "${tmp_json}"; then
        python3 -c '
import json, sys
try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
    # Filter servers in JP, SG, HK, US with iperf3
    targets = []
    for s in data:
        cc = s.get("country", "")
        host = s.get("ip_or_hostname", "")
        port = s.get("port", 5201)
        if cc in ["JP", "SG", "HK", "KR", "TW"] and host:
            targets.append(f"{host}:{port}")
    # Write top 25
    with open(sys.argv[2], "w") as out:
        for t in targets[:25]:
            out.write(t + "\n")
    print(f"[✓] Successfully retrieved {len(targets)} Asian/Pacific servers.")
except Exception as e:
    print(f"[-] Parse error: {e}")
' "${tmp_json}" "${SERVERS_CACHE}"
        rm -f "${tmp_json}"
    else
        echo "[-] Failed to download online list; using built-in high capacity list."
        rm -f "${tmp_json}"
    fi
}

test_single() {
    local host="$1"
    local port="$2"
    # Quick probe: 1-second test with 3s timeout
    if timeout 3 iperf3 -c "${host}" -p "${port}" -t 1 -P 1 >/dev/null 2>&1; then
        return 0
    else
        return 1
    fi
}

pick_server() {
    local pref_host="${1:-}"
    local pref_port="${2:-5201}"

    if [[ -n "${pref_host}" && "${pref_host}" != "auto" ]]; then
        if test_single "${pref_host}" "${pref_port}"; then
            echo "${pref_host} ${pref_port}"
            return 0
        fi
    fi

    local list=()
    if [[ -f "${SERVERS_CACHE}" ]]; then
        mapfile -t list < "${SERVERS_CACHE}"
    fi
    list+=("${DEFAULT_TARGETS[@]}")

    local entry host port_range start_port end_port p
    for entry in "${list[@]}"; do
        [[ -z "${entry}" ]] && continue
        host="${entry%%:*}"
        port_range="${entry##*:}"
        if [[ "${port_range}" == *-* ]]; then
            start_port="${port_range%%-*}"
            end_port="${port_range##*-}"
        else
            start_port="${port_range}"
            end_port="${port_range}"
        fi
        for ((p=start_port; p<=end_port; p++)); do
            if test_single "${host}" "${p}"; then
                echo "${host} ${p}"
                return 0
            fi
        done
    done
    return 1
}

scan_servers() {
    echo "================================================================="
    echo "  Scanning Public iperf3 Endpoints (with Multi-Port Probing)"
    echo "================================================================="
    
    local list=()
    if [[ -f "${SERVERS_CACHE}" ]]; then
        mapfile -t list < "${SERVERS_CACHE}"
    fi
    list+=("${DEFAULT_TARGETS[@]}")

    local found=0
    for entry in "${list[@]}"; do
        [[ -z "${entry}" ]] && continue
        local host="${entry%%:*}"
        local port_range="${entry##*:}"
        
        local start_port end_port
        if [[ "${port_range}" == *-* ]]; then
            start_port="${port_range%%-*}"
            end_port="${port_range##*-}"
        else
            start_port="${port_range}"
            end_port="${port_range}"
        fi

        echo -n "Checking ${host} (ports ${start_port}..${end_port}) ... "
        local open_port=""
        for ((p=start_port; p<=end_port; p++)); do
            if test_single "${host}" "${p}"; then
                open_port="${p}"
                break
            fi
        done

        if [[ -n "${open_port}" ]]; then
            echo -e "\033[1;32m[AVAILABLE on port ${open_port}]\033[0m"
            found=$((found + 1))
            echo "  --> Suggested command: ./scripts/traffic_gen.sh run-iperf ${host} 15 4 ${open_port}"
        else
            echo "[BUSY / DOWN]"
        fi
    done
    echo "================================================================="
    echo "Scan complete. Found ${found} active server(s)."
    if [[ ${found} -eq 0 ]]; then
        echo -e "\033[1;33m[TIP] All public servers currently busy? Run guaranteed CDN mode:\033[0m"
        echo "      ./scripts/traffic_gen.sh stream-load 15 8"
    fi
}

run_iperf() {
    local target="${1:-}"
    local duration="${2:-15}"
    local parallel="${3:-4}"
    local port="${4:-5201}"

    if [[ -z "${target}" ]]; then
        echo "Usage: $0 run-iperf <host> [duration] [parallel] [port]"
        exit 1
    fi

    echo "================================================================="
    echo "  Running iperf3 Download (Reverse Mode: -R)"
    echo "  Target: ${target}:${port} | Duration: ${duration}s | Streams: ${parallel}"
    echo "================================================================="
    iperf3 -c "${target}" -p "${port}" -R -t "${duration}" -P "${parallel}"
}

stream_load() {
    local duration="${1:-15}"
    local parallel="${2:-8}"
    local url="${STREAM_URL:-https://speed.cloudflare.com/__down?bytes=50000000}"

    echo "================================================================="
    echo "  Sustained TCP RX Burst Streaming"
    echo "  Endpoint : ${url}"
    echo "  Streams  : ${parallel} independent workers"
    echo "  Duration : ${duration} seconds"
    echo "================================================================="
    echo "Generating sustained RX traffic..."

    local stats_file
    stats_file="$(mktemp)"
    local pids=()
    local start_ns end_time
    start_ns=$(date +%s%N)
    end_time=$((SECONDS + duration))

    cleanup_stream() {
        local p
        for p in "${pids[@]}"; do
            kill "${p}" 2>/dev/null || true
        done
        wait 2>/dev/null || true
    }
    trap cleanup_stream INT TERM

    for ((i=0; i<parallel; i++)); do
        (
            while [[ $SECONDS -lt $end_time ]]; do
                local rem=$((end_time - SECONDS))
                [[ $rem -lt 1 ]] && break
                local res code
                res=$(curl -s --connect-timeout 3 --max-time "${rem}" \
                    -o /dev/null -w "%{http_code} %{size_download}" \
                    "${url}" 2>/dev/null || echo "000 0")
                echo "${res}" >> "${stats_file}"
                code="${res%% *}"
                if [[ "${code}" != "200" ]]; then
                    sleep 1
                fi
            done
        ) &
        pids+=($!)
    done

    wait "${pids[@]}" 2>/dev/null || true
    trap - INT TERM

    local end_ns
    end_ns=$(date +%s%N)
    python3 - "${stats_file}" "${start_ns}" "${end_ns}" <<'PY'
import sys
path, s_ns, e_ns = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
elapsed = max((e_ns - s_ns) / 1e9, 0.001)
ok = 0
non_ok = {}
total_bytes = 0
with open(path) as f:
    for line in f:
        parts = line.strip().split()
        if len(parts) != 2:
            continue
        code, sz = parts[0], int(parts[1])
        total_bytes += sz
        if code == "200":
            ok += 1
        else:
            non_ok[code] = non_ok.get(code, 0) + 1
mb = total_bytes / (1024 * 1024)
mbps = (total_bytes * 8) / (elapsed * 1e6)
print(f"[✓] Burst finished in {elapsed:.2f}s | {mb:.1f} MiB | {mbps:.1f} Mbps | HTTP 200: {ok}")
if non_ok:
    print(f"[!] Non-200 / aborted responses: {non_ok} (if 429/000 is high, CDN throttled this run)")
PY
    rm -f "${stats_file}"
}

ACTION="${1:-test-servers}"
shift || true

case "${ACTION}" in
    test-servers|scan)
        scan_servers
        ;;
    update-list)
        fetch_online_servers
        scan_servers
        ;;
    pick-server)
        pick_server "$@"
        ;;
    run-iperf)
        run_iperf "$@"
        ;;
    stream-load|burst)
        stream_load "$@"
        ;;
    *)
        echo "Usage: $0 {test-servers|update-list|pick-server [host] [port]|run-iperf <host> [duration] [parallel] [port]|stream-load [duration] [parallel]}"
        exit 1
        ;;
esac
