#!/usr/bin/env python3
"""Comprehensive alternating benchmark runner comparing Zig `gpu` vs pinned `wgpu`.
Captures raw samples, medians, p90, p99, standard deviation, MaxRSS, and binary sizes.
"""
from __future__ import annotations

import json
import os
import resource
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BINARIES = {
    "gpu": ROOT / "zig-out/bin/gpu-bench",
    "wgpu": ROOT / "compare/target/release/wgpu-bench",
}
METRICS = [
    "startup_ns",
    "pipeline_create_ns",
    "cpu_record_1000_ns",
    "parallel_record_4x250_ns",
    "many_small_500_ns",
    "large_batch_64k_ns",
    "readback_4k_ns",
    "texture_stream_256_ns",
]


def percentile(values: list[int], pct: float) -> float:
    s = sorted(values)
    idx = min(len(s) - 1, max(0, int(round((pct / 100.0) * (len(s) - 1)))))
    return float(s[idx])


def run_once(exe: Path) -> tuple[dict, int]:
    # Measure child MaxRSS cleanly via /usr/bin/time if present, else fallback.
    res = subprocess.run(
        ["/usr/bin/time", "-f", "MAXRSS=%M", str(exe)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
    ) if Path("/usr/bin/time").exists() else subprocess.run(
        [str(exe)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
    )
    if res.returncode != 0:
        raise RuntimeError(f"{exe} failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
    combined = (res.stdout + "\n" + res.stderr).splitlines()
    payload = None
    maxrss_kb = 0
    for line in combined:
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            payload = json.loads(line)
        elif line.startswith("MAXRSS="):
            maxrss_kb = int(line.removeprefix("MAXRSS="))
    if payload is None:
        raise RuntimeError(f"No JSON output from {exe}:\n{res.stdout}\n{res.stderr}")
    return payload, maxrss_kb


def main() -> int:
    for name, path in BINARIES.items():
        if not path.exists():
            print(f"Missing binary {path} for {name}", file=sys.stderr)
            return 2

    raw: dict[str, dict[str, list[int]]] = {
        name: {m: [] for m in METRICS} | {"maxrss_kb": []} for name in BINARIES
    }
    adapter = None
    pairs = 6
    for p in range(pairs):
        order = ["gpu", "wgpu"] if p % 2 == 0 else ["wgpu", "gpu"]
        for name in order:
            data, rss_kb = run_once(BINARIES[name])
            if adapter is None:
                adapter = data["adapter"]
            elif adapter != data["adapter"]:
                raise RuntimeError(f"Adapter mismatch: {adapter!r} vs {data['adapter']!r}")
            for m in METRICS:
                raw[name][m].extend(data[m])
            if rss_kb > 0:
                raw[name]["maxrss_kb"].append(rss_kb)

    binary_sizes = {name: path.stat().st_size for name, path in BINARIES.items()}

    summary: dict[str, dict] = {}
    for m in METRICS:
        summary[m] = {}
        for name in BINARIES:
            vals = raw[name][m]
            summary[m][name] = {
                "n": len(vals),
                "median_us": round(statistics.median(vals) / 1e3, 2),
                "p90_us": round(percentile(vals, 90) / 1e3, 2),
                "p99_us": round(percentile(vals, 99) / 1e3, 2),
                "stdev_us": round((statistics.stdev(vals) if len(vals) > 1 else 0.0) / 1e3, 2),
            }

    out = {
        "adapter": adapter,
        "wgpu_revision": "a0c9d51b7b2e08407b077462542eecdcc1e4a934",
        "binary_size_bytes": binary_sizes,
        "maxrss_kb": {k: raw[k]["maxrss_kb"] for k in BINARIES},
        "summary_us": summary,
        "raw_ns": {k: {m: raw[k][m] for m in METRICS} for k in BINARIES},
    }
    out_path = ROOT / "compare/bench_results.json"
    out_path.write_text(json.dumps(out, indent=2) + "\n")

    print(f"Adapter: {adapter}")
    print(f"Binary size: gpu={binary_sizes['gpu']:,} B, wgpu={binary_sizes['wgpu']:,} B")
    if raw["gpu"]["maxrss_kb"] and raw["wgpu"]["maxrss_kb"]:
        print(
            f"Peak MaxRSS: gpu={max(raw['gpu']['maxrss_kb']):,} KB, "
            f"wgpu={max(raw['wgpu']['maxrss_kb']):,} KB"
        )
    print(f"{'Metric':26s} | {'gpu med (us)':>12s} | {'gpu p90':>10s} | {'wgpu med (us)':>13s} | {'wgpu p90':>10s} | {'ratio':>7s}")
    print("-" * 92)
    for m in METRICS:
        gm = summary[m]["gpu"]["median_us"]
        gp = summary[m]["gpu"]["p90_us"]
        wm = summary[m]["wgpu"]["median_us"]
        wp = summary[m]["wgpu"]["p90_us"]
        ratio = wm / gm if gm > 0 else 0.0
        print(f"{m:26s} | {gm:12.2f} | {gp:10.2f} | {wm:13.2f} | {wp:10.2f} | {ratio:6.2f}x")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
