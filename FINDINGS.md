# Experimental Findings: IRQ, RPS, RFS & Flow-Limit Tuning on `wlan0` (`mt7921e`)

## 1. Observations

Controlled `iperf3` runs (`30s`, `8` streams, ~241k–248k post-GRO RX packets per group across timing-aligned `r1` forward, `r2` reverse, and earlier `3_30-8` runs) on Linux `7.2.14-zen1-1-zen` (`mt7921e` / `wlan0`) show:

1. **Pure RPS (`G3`: IRQ on Core 2–3, RPS on Core 4–5, RFS disabled) cuts RX stack tail latency by roughly 3x** against `G1`/`G2`. Across `r1` and `r2`, `netif_receive_skb -> socket queue` and `-> sk_data_ready` p99.9 drop from `20–22 us` down to `7–8 us` (p95 from `8–9 us` down to `1–2 us`).
2. **`ksoftirqd` context switches increase with RPS**. In the timing-aligned `r1`/`r2` runs, total `ksoftirqd` switches rose from `12,416–13,580` (`G1`/`G2`) to `26,052–27,252` (`G3`) and `31,964–36,790` (`G4`), because SoftIRQ work offloaded to CPU 4–5 also wakes `ksoftirqd` on those cores.
3. **RFS (`rps_sock_flow_entries=32768`, `rps_flow_cnt=8192`) overrode `rps_cpus=0030`** in the earlier config, steering flows back to application CPUs (0–15) instead of Core 4–5.
4. **Flow Limit (`flow_limit_cpu_bitmap=0030`) did not trigger at `netdev_max_backlog=256`, `64`, or `32`** under this Wi-Fi bandwidth. Backlog drops (`@drop_cpu_backlog`) appeared only at `backlog=16` (`2` drops) and `backlog=8` (`157` drops), with no tail-latency gain.

---

## 2. Root Causes Identified in Earlier Runs & Config

1. **RFS overrode `rps_cpus`**: With `net.core.rps_sock_flow_entries=32768` and `rps_flow_cnt=8192`, Linux `get_rps_cpu()` steers packets to the CPU where the socket last ran `recv()`/`poll()`, bypassing `rps_cpus=0030`.
2. **Inactive `irqbalance` made G1 and G2 identical**: On x86_64 PCI-MSI with `irqbalance` inactive, IRQ 123 stayed on `effective_affinity_list=3` whether `smp_affinity_list` was `0-15` (`G1`) or `2-3` (`G2`).
3. **Process-context `tcp_queue_rcv` masked SoftIRQ CPU placement**: In `G1`/`G2`, `@wlan_softirq_cpu` and `@rx_queue_softirq_cpu` were `0`, while `@rx_queue_process_cpu` ran across CPUs 0–15 (`release_sock()`). Without separating SoftIRQ from process context, `@rx_queue_packets_by_cpu` appeared spread across all CPUs even with RPS off.
4. **Unfiltered `@softirq_cpu` and coarse `hist()` buckets**: `irq:softirq_entry` lacked a `wlan0`-scoped counter, and log2 `hist()` collapsed >99% of samples into `<= 8 us` / `<= 16 us`.
5. **Cloudflare CDN `HTTP 429` throttling**: `traffic_gen.sh stream-load` hit `HTTP 429` (`7,620` responses in a 30s check), causing the ~10x drop in packet counts during earlier `G2`/`G4` CDN runs.

---

## 3. Tooling & Script Updates

- [apply_group.sh](scripts/apply_group.sh): Disables RFS (`rps_flow_cnt=0`, `net.core.rps_sock_flow_entries=0`) in `g1`–`g4` and restores `8192`/`32768` in `reset`; auto-detects `mt7921e` IRQ; prints `effective_affinity_list`, `irqbalance` status, and `rps_sock_flow_entries`; supports `G4_BACKLOG`.
- [run_bench.sh](scripts/run_bench.sh): Automates `apply_group.sh` -> `bpftrace` probe-ready wait -> `iperf3` -> immediate `SIGINT` stop -> `reset`, supporting `fwd`/`rev` ordering and `auto` server fallback on busy ports.
- [rx_irq_flow_latency.bt](scripts/rx_irq_flow_latency.bt): Adds 1 us `lhist(..., 0, 64, 1)` (`@latency_lhist_us`, `@rx_ready_lhist_us`), splits `@rx_queue_softirq_cpu` vs `@rx_queue_process_cpu`, adds `@rx_entry_cpu` and `@wlan_softirq_cpu`, and fixes bpftrace v0.27.1 cast warnings.
- [hist_percentiles.py](scripts/hist_percentiles.py): Parses `lhist` underflow/overflow buckets and adds `--table` for Markdown summaries across multiple logs.
- [traffic_gen.sh](scripts/traffic_gen.sh): Adds `pick-server`, independent `stream-load` workers with timeouts, HTTP status/Mbps summary, and 1s backoff on non-200 responses.

---

## 4. Validated Measurement Data

### 4.1 Timing-Aligned Automated Runs (`r1` Forward & `r2` Reverse, `iperf3` `30s`, `8` streams)

#### Round 1 (`r1`: G1 → G2 → G3 → G4)

| Log | RX Packets | Backlog Drops | `latency` p50/p95/p99/p99.9 (us) | `ready` p50/p95/p99/p99.9 (us) | `ksoftirqd` switches |
| :--- | ---: | ---: | :--- | :--- | ---: |
| [G1-rx_r1.log](results/G1-rx_r1.log) | `246,669` | `0` | `4 / 9 / 13 / 21` | `4 / 9 / 14 / 22` | `13,580` |
| [G2-rx_r1.log](results/G2-rx_r1.log) | `247,886` | `0` | `4 / 9 / 13 / 21` | `4 / 9 / 14 / 22` | `13,048` |
| [G3-rx_r1.log](results/G3-rx_r1.log) | `247,124` | `0` | `1 / 1 / 3 / 7` | `1 / 2 / 4 / 8` | `27,252` |
| [G4-rx_r1.log](results/G4-rx_r1.log) | `247,027` | `0` | `1 / 1 / 3 / 6` | `1 / 2 / 4 / 8` | `36,790` |

#### Round 2 (`r2`: G4 → G3 → G2 → G1)

| Log | RX Packets | Backlog Drops | `latency` p50/p95/p99/p99.9 (us) | `ready` p50/p95/p99/p99.9 (us) | `ksoftirqd` switches |
| :--- | ---: | ---: | :--- | :--- | ---: |
| [G1-rx_r2.log](results/G1-rx_r2.log) | `247,059` | `0` | `4 / 9 / 13 / 20` | `4 / 9 / 14 / 21` | `12,416` |
| [G2-rx_r2.log](results/G2-rx_r2.log) | `246,984` | `0` | `4 / 8 / 13 / 20` | `4 / 9 / 14 / 21` | `13,330` |
| [G3-rx_r2.log](results/G3-rx_r2.log) | `246,866` | `0` | `1 / 1 / 3 / 7` | `1 / 2 / 4 / 8` | `26,052` |
| [G4-rx_r2.log](results/G4-rx_r2.log) | `247,001` | `0` | `1 / 1 / 4 / 7` | `1 / 2 / 5 / 8` | `31,964` |

### 4.2 Earlier Manual 4-Group Comparison (`3_30-8`, `iperf3`, `30s`, `8` streams)

| Metric | [G1](results/G1-rx_3_30-8.log) | [G2](results/G2-rx_3_30-8.log) | [G3](results/G3-rx_3_30-8.log) | [G4](results/G4-rx_3_30-8.log) |
| :--- | :---: | :---: | :---: | :---: |
| `@rx_packets` | `241,387` | `242,396` | `243,585` | `244,604` |
| `@rx_entry_cpu` | CPU 0–15 | CPU 0–15 | CPU 4, 5 only | CPU 4, 5 only |
| `@wlan_softirq_cpu` | `0` | `0` | `103,554` (CPU 4, 5) | `106,224` (CPU 4, 5) |
| `@latency_lhist_us` p50 / p95 / p99 / p99.9 | `<= 4 / 9 / 13 / 21 us` | `<= 4 / 9 / 13 / 21 us` | `<= 1 / 1 / 5 / 8 us` | `<= 1 / 2 / 5 / 8 us` |
| `@rx_ready_lhist_us` p50 / p95 / p99 / p99.9 | `<= 4 / 9 / 14 / 22 us` | `<= 4 / 9 / 14 / 22 us` | `<= 1 / 2 / 6 / 9 us` | `<= 1 / 2 / 6 / 9 us` |
| `@ksoftirqd_switches` (total) | `17,556` | `24,592` | `27,518` | `28,648` |
| `@drop_cpu_backlog` | `0` | `0` | `0` | `0` |

### 4.3 `G4` Backlog Threshold Sweep (`iperf3`, `30s`, `4` streams)

| Log | `netdev_max_backlog` | `@rx_packets` | `@drop_cpu_backlog` | `@latency_lhist_us` (p99 / p99.9) | `@rx_ready_lhist_us` (p99 / p99.9) | `@ksoftirqd_switches` |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| [G4-rx_b64.log](results/G4-rx_b64.log) | `64` | `244,392` | `0` | `<= 5 / 9 us` | `<= 6 / 10 us` | `37,902` |
| [G4-rx_b32.log](results/G4-rx_b32.log) | `32` | `213,990` | `0` | `<= 5 / 9 us` | `<= 6 / 11 us` | `19,676` |
| [G4-rx_b16.log](results/G4-rx_b16.log) | `16` | `235,598` | `2` | `<= 5 / 9 us` | `<= 6 / 11 us` | `21,762` |
| [G4-rx_b8.log](results/G4-rx_b8.log) | `8` | `229,047` | `157` | `<= 5 / 10 us` | `<= 6 / 11 us` | `21,686` |

---

## 5. Production Reference Config (`configs/`)

Based on the `r1`/`r2` results, the production reference files in [configs/apply-wifi-tuning.sh](configs/apply-wifi-tuning.sh) and [configs/99-network-performance.conf](configs/99-network-performance.conf) use the Pure G3 configuration:

- **IRQ**: pinned to `2-3`.
- **RPS**: `rps_cpus=0030` / `net.core.rps_default_mask=30` (Core 4–5, avoiding SMT siblings CPU 12–13 on the single-CCD Ryzen 7 9700X).
- **RFS disabled**: `rps_flow_cnt=0`, `net.core.rps_sock_flow_entries=0` so RFS cannot override `rps_cpus`.
- **Flow Limit disabled & safe backlog**: `net.core.flow_limit_cpu_bitmap=0`, `net.core.netdev_max_backlog=1000`.
- **Existing TX / qdisc / Wi-Fi settings kept**: `cake`, `bbr`, `tcp_autocorking=0`, `tcp_notsent_lowat=20480`, `tcp_thin_linear_timeouts=1`, and `wlan0` L2/L3 sysctl options.
