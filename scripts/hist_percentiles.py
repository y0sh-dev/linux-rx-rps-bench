#!/usr/bin/env python3
"""
Approximate percentile extraction from bpftrace hist() output.

bpftrace histograms are log2 buckets, so exact percentiles are not available.
This script reports the upper bound of the bucket that contains each requested
percentile. That is a conservative (tail-safe) estimate.

Usage:
    sudo bpftrace scripts/rx_irq_flow_latency.bt -o results/g1-rx.log
    python3 scripts/hist_percentiles.py results/g1-rx.log

    cat results/g1-rx.log | python3 scripts/hist_percentiles.py -
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

PERCENTILES = (50.0, 95.0, 99.0, 99.9)

HEADER_RE = re.compile(r"^(@[A-Za-z0-9_]+(?:\[[^\]]*\])?):\s*$")
# Examples: "[0]", "[1]", "[2, 4)", "[512, 1K)", "[2K, 4M)", "(..., 0)", "[64, ...)"
BUCKET_RE = re.compile(r"^\s*[\[\(]([^\])]+)[\)\]]\s+([\d,]+)\s+\|")
SUFFIXES = {"K": 1024, "M": 1024**2, "G": 1024**3, "T": 1024**4}


def parse_number(text: str) -> int | None:
    text = text.strip().replace(",", "")
    if not text or text in ("...", "inf", "+inf", "-inf"):
        return None
    suffix = text[-1].upper()
    if suffix in SUFFIXES:
        return int(float(text[:-1]) * SUFFIXES[suffix])
    return int(text)


def bucket_bounds(label: str) -> tuple[int | None, int | None]:
    parts = [p.strip() for p in label.split(",")]
    if len(parts) == 1:
        val = parse_number(parts[0])
        return (val, val)
    return (parse_number(parts[0]), parse_number(parts[1]))


def percentile(values: list[tuple[int | None, int | None, int]], pct: float) -> str | None:
    total = sum(count for _, _, count in values)
    if total == 0:
        return None
    target = (pct / 100.0) * total
    cumulative = 0
    for lower, upper, count in values:
        cumulative += count
        if cumulative >= target:
            if upper is not None:
                return f"<= {upper}"
            if lower is not None:
                return f">= {lower}"
            return "unbounded"
    last_lower, last_upper, _ = values[-1]
    if last_upper is not None:
        return f"<= {last_upper}"
    return f">= {last_lower}" if last_lower is not None else "unbounded"


def parse_histograms(lines: list[str]) -> list[tuple[str, list[tuple[int | None, int | None, int]]]]:
    histograms: list[tuple[str, list[tuple[int | None, int | None, int]]]] = []
    current_name: str | None = None
    current_buckets: list[tuple[int | None, int | None, int]] = []

    def flush() -> None:
        nonlocal current_name, current_buckets
        if current_name is not None and current_buckets:
            histograms.append((current_name, current_buckets))
        current_name = None
        current_buckets = []

    for line in lines:
        header = HEADER_RE.match(line)
        if header:
            flush()
            current_name = header.group(1)
            continue

        if current_name is None:
            continue

        bucket = BUCKET_RE.match(line)
        if bucket:
            lower, upper = bucket_bounds(bucket.group(1))
            count = parse_number(bucket.group(2))
            if count is not None:
                current_buckets.append((lower, upper, count))

    flush()
    return histograms


def unit_for(name: str) -> str:
    if "_us" in name or "_time" in name or "latency" in name:
        return "us"
    return "units"


def fmt_pcts(buckets: list[tuple[int | None, int | None, int]] | None) -> str:
    if not buckets:
        return "N/A"
    vals = []
    for pct in PERCENTILES:
        v = percentile(buckets, pct)
        vals.append(v.replace("<= ", "").replace(">= ", ">=") if v else "-")
    return " / ".join(vals)


def extract_scalar_and_switches(lines: list[str]) -> tuple[int, int, int]:
    rx_pkts = 0
    drops = 0
    switches = 0
    for line in lines:
        if line.startswith("@rx_packets:"):
            rx_pkts = int(line.split(":", 1)[1].strip().replace(",", ""))
        elif line.startswith("@drop_cpu_backlog:"):
            drops = int(line.split(":", 1)[1].strip().replace(",", ""))
        elif line.startswith("@ksoftirqd_switches["):
            switches += int(line.split(":", 1)[1].strip().replace(",", ""))
    return rx_pkts, drops, switches


def print_table(files: list[Path]) -> int:
    print(
        "| Log | RX Packets | Backlog Drops | `latency` p50/p95/p99/p99.9 (us) | `ready` p50/p95/p99/p99.9 (us) | `ksoftirqd` switches |"
    )
    print("| :--- | ---: | ---: | :--- | :--- | ---: |")
    for path in files:
        lines = path.read_text(errors="replace").splitlines()
        hmap = dict(parse_histograms(lines))
        rx_pkts, drops, switches = extract_scalar_and_switches(lines)
        lat = hmap.get("@latency_lhist_us") or hmap.get("@latency_us")
        rdy = hmap.get("@rx_ready_lhist_us") or hmap.get("@rx_ready_latency_us")
        print(
            f"| `{path.name}` | {rx_pkts:,} | {drops:,} | {fmt_pcts(lat)} | {fmt_pcts(rdy)} | {switches:,} |"
        )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Extract approximate percentiles from bpftrace hist()/lhist() logs."
    )
    parser.add_argument(
        "--table",
        action="store_true",
        help="Print a Markdown comparison table across one or more log files.",
    )
    parser.add_argument(
        "files",
        nargs="*",
        default=["-"],
        help="bpftrace log file(s), or '-' for stdin.",
    )
    args = parser.parse_args()

    if args.table:
        paths = [Path(p) for p in args.files if p != "-"]
        if not paths:
            print("usage: hist_percentiles.py --table FILE [FILE ...]", file=sys.stderr)
            return 2
        return print_table(paths)

    if len(args.files) > 1:
        print("Pass --table to summarize multiple files.", file=sys.stderr)
        return 2

    source = args.files[0]
    if source == "-":
        lines = sys.stdin.readlines()
    else:
        lines = Path(source).read_text(errors="replace").splitlines()

    histograms = parse_histograms(lines)
    if not histograms:
        print("No bpftrace histograms found.", file=sys.stderr)
        return 1

    for name, buckets in histograms:
        total = sum(count for _, _, count in buckets)
        unit = unit_for(name)
        print(f"{name}: n={total}")
        for pct in PERCENTILES:
            value = percentile(buckets, pct)
            if value is None:
                continue
            print(f"  p{pct:<5g} {value} {unit}")
        print()

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
