# IRQ & RPS/Flow-Limit Tuning with eBPF (bpftrace)

Research project to evaluate the impact of manual IRQ pinning, Receive Packet Steering (RPS), and Flow Limit on tail latency, context switches, and cache affinity under Linux Zen kernel `7.2.14-zen1-1-zen` with Cache-Aware Scheduling (CAS).

---

## 1. Hardware & System Topologies

- **Kernel**: `7.2.14-zen1-1-zen` (EEVDF + Cache-Aware Scheduling)
- **CPU**: AMD Zen (8 Cores / 16 Threads, Monolithic Die)
  - **L3 Cache**: Single unified 32MB shared across all cores (0-15).
  - **SMT Topology**:
    - Core 0: CPU 0, 8
    - Core 1: CPU 1, 9
    - Core 2: CPU 2, 10 (Target HardIRQ Core A)
    - Core 3: CPU 3, 11 (Target HardIRQ Core B)
    - Core 4: CPU 4, 12 (Target RPS / SoftIRQ Core A)
    - Core 5: CPU 5, 13 (Target RPS / SoftIRQ Core B)
    - Core 6: CPU 6, 14
    - Core 7: CPU 7, 15
- **Network Interface**: MediaTek MT7922 (`mt7921e`, PCI-MSI IRQ 123)
  - Interface name: `wlan0`

---

## 2. Experimental Groups (4-Group Matrix)

To isolate variables and test the specific impact of Flow Limit vs IRQ jitter:

| Group | Name | HardIRQ (IRQ 123) | RPS (`rps_cpus`) | Flow Limit (`flow_limit_cpu_bitmap`) | Description |
| :---: | :--- | :---: | :---: | :---: | :--- |
| **G1** | **Default Baseline** | `0-15` (all cores) | `0` (disabled) | `0` (disabled) | Stock Linux distribution behaviour |
| **G2** | **IRQ Pinned** | `2-3` (Core 2-3) | `0` (disabled) | `0` (disabled) | Stabilises HardIRQ, measures interrupt jitter |
| **G3** | **IRQ + RPS** | `2-3` (Core 2-3) | `0030` (Core 4-5) | `0` (disabled) | Offloads SoftIRQ processing to dedicated cores |
| **G4** | **Full Manual (Flow Limit)** | `2-3` (Core 2-3) | `0030` (Core 4-5) | `0030` (Core 4-5) | Drops packets of dominant flow when queue > 50% |

> [!NOTE]
> To trigger RPS Flow Limit under modest bandwidth (100–500 Mbps), `net.core.netdev_max_backlog` is tuned down to `256` or `512` during the test.

---

## 3. Directory Layout

- `scripts/apply_group.sh`: Root helper to configure G1 through G4 (disabling RFS during tests) and restore production state.
- `scripts/traffic_gen.sh`: Helper to run reverse-mode `iperf3` against public endpoints (or CDN burst load).
- `scripts/run_bench.sh`: Automated timing-aligned runner executing G1–G4 in forward (`fwd`) or reverse (`rev`) order.
- `scripts/rx_irq_flow_latency.bt`: Main bpftrace script for RX latency (`hist` + 1 us `lhist`), SoftIRQ, and `ksoftirqd` switches.
- `scripts/hist_percentiles.py`: Converts bpftrace `hist()` / `lhist()` output into p50/p95/p99/p99.9 values and `--table` summaries.
- `configs/`: Production G3 Pure-RPS reference scripts (`apply-wifi-tuning.sh`, `99-network-performance.conf`).
- `FINDINGS.md`: Experimental findings, root-cause notes, and validated results.
- `results/`: Directory storing raw bpftrace logs and histograms.

---

## 4. eBPF Measurement

### 4.1 What is measured

| Metric | Hook | Output |
| :--- | :--- | :--- |
| RX path entry | `tracepoint:net:netif_receive_skb`, `netif_receive_skb_entry`, `netif_receive_skb_list_entry` | `@rx_packets`, `@rx_entry_cpu[cpu]` |
| Socket queue latency | `kprobe:tcp_queue_rcv`, `kprobe:udp_queue_rcv_one_skb` | `@latency_us`, `@latency_lhist_us` (1 us), `@rx_queue_softirq_cpu`, `@rx_queue_process_cpu` |
| Socket readiness latency | `tracepoint:sock:sk_data_ready` | `@rx_ready_latency_us`, `@rx_ready_lhist_us` (1 us) |
| NET_RX SoftIRQ count | `tracepoint:irq:softirq_entry` (`vec == 3`) | `@softirq_cpu[cpu]`, `@wlan_softirq_cpu[cpu]` |
| NET_RX SoftIRQ duration | `tracepoint:irq:softirq_exit` | `@softirq_time_us`, `@softirq_time_by_cpu[cpu]` |
| ksoftirqd switches | `tracepoint:sched:sched_switch` | `@ksoftirqd_switches[cpu]` (plus in/out) |
| Backlog drops | `tracepoint:skb:kfree_skb` | `@drop_cpu_backlog` (`SKB_DROP_REASON_CPU_BACKLOG`) |

The receive start is deliberately placed after GRO (`netif_receive_skb`), so the
numbers cover the stack path, RPS backlog, and socket queueing, but not the NIC
driver/NAPI poll itself.

### 4.2 Kernel 7.2 notes

- `netif_receive_skb_entry` and `netif_receive_skb_list_entry` expose
  `skbaddr` directly. Using both tracepoints covers normal and batched-list
  receive without fragile kprobe argument decoding.
- `irq:softirq_entry` exposes the field as `args->vec` (the tracepoint's
  internal argument is named `vec_nr`). `vec == 3` is `NET_RX_SOFTIRQ`.
- `sock:sk_data_ready` carries `skaddr` but no skb pointer. The per-skb start
  time is therefore handed to the socket at `tcp_queue_rcv()` /
  `udp_queue_rcv_one_skb()` and resolved when `sk_data_ready` fires.
- Symbol presence and prototypes were checked against this kernel's
  `kallsyms` and BTF (`tcp_queue_rcv`, `udp_queue_rcv_one_skb`,
  `napi_consume_skb`).

### 4.3 Map growth and leak protection

The script uses three layers:

1. `kfree_skb`, `consume_skb`, and `napi_consume_skb` delete the skb's start
   entry on normal free paths.
2. `lruhash()` sets a hard capacity limit, so a missed free cannot grow memory
   without bound; the least-recently-used stale entries are evicted first.
3. Endpoints reject start entries older than 2 seconds (`MAX_AGE_NS`), so a
   stale entry never becomes a bogus multi-second latency sample.

The interface is configured at the top of the script:

```c
#define IFACE "wlan0"
```

### 4.4 Running a measurement

Automated (recommended — aligns tracing window strictly to `iperf3` duration and restores production state on exit):

```bash
# Optional preflight: attach every probe, then exit without tracing
sudo bpftrace --dry-run scripts/rx_irq_flow_latency.bt

# Discover an available public iperf3 server
./scripts/traffic_gen.sh update-list

# Run G1..G4 in forward order, then reverse order to cancel drift
# Use 'auto' to pick an available server automatically and retry on busy ports
sudo ./scripts/run_bench.sh auto 5201 30 8 r1 fwd
sudo ./scripts/run_bench.sh auto 5201 30 8 r2 rev
```

Or run manually in two terminals:

```bash
# Terminal 1: apply a group, then start tracing
sudo ./scripts/apply_group.sh g1
sudo bpftrace scripts/rx_irq_flow_latency.bt -o results/g1-rx.log

# Terminal 2: generate reverse-mode TCP traffic
./scripts/traffic_gen.sh run-iperf <server> 30 8 <port>
```

Press `Ctrl-C` in Terminal 1 to emit the summary. Repeat for `g2`, `g3`, and `g4`, then restore production settings:

```bash
sudo ./scripts/apply_group.sh reset
```

Extract conservative tail estimates or a Markdown comparison table from the saved logs:

```bash
python3 scripts/hist_percentiles.py results/G1-rx_r1.log
python3 scripts/hist_percentiles.py --table results/G*-rx_r1.log
```

Because `hist()` uses log2 buckets, the helper reports the upper bound of the
bucket containing each percentile. This is intentionally tail-safe rather than
an exact interpolation.

### 4.5 Interpretation cautions

- Flow Limit drops packets before they reach the socket. Latency histograms
  therefore describe delivered packets only. For G4, compare
  `@drop_cpu_backlog` (and external retransmit counters) as well, otherwise a
  drop-heavy run can look like a latency win. `@drop_cpu_backlog` counts
  `SKB_DROP_REASON_CPU_BACKLOG`, i.e. the per-CPU backlog pressure that Flow
  Limit operates on; it does not attribute drops to individual flows.
- `@rx_ready_latency_us` is per-socket and uses the oldest in-flight skb for
  that socket. TCP coalescing and receive-queue batching can collapse multiple
  packets into one readiness event.
- `@rx_entry_cpu`, `@wlan_softirq_cpu`, and `@rx_queue_softirq_cpu` should move
  to CPU 4-5 in G3/G4 when RPS is active (with RFS disabled); `@rx_queue_packets_by_cpu`
  also includes process-context `release_sock()` calls on application CPUs.
  If RPS does not steer to CPU 4-5, check `rps_cpus`, `rps_flow_cnt`, and
  `net.core.rps_sock_flow_entries`.
- With `irqbalance` inactive on x86_64 PCI-MSI, `smp_affinity_list` `0-15` (G1)
  still routes interrupts to a single effective CPU, making G1 and G2 equivalent
  at the IRQ layer.
- Run each group for the same duration and with the same traffic profile. The
  histogram is not directly comparable across different packet sizes or rates.
