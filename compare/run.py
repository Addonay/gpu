"""Compare warmed, synchronized batches. Run from ports/gpu after building both examples."""
import json
from pathlib import Path
import statistics
import subprocess

ROOT = Path(__file__).resolve().parents[1]
binaries = {"gpu": "zig-out/bin/gpu-compute", "wgpu": "compare/target/release/gpu-comparison"}
samples = {name: [] for name in binaries}
adapter = None
for i in range(6):
    for name in (list(binaries) if i % 2 == 0 else list(reversed(binaries))):
        result = subprocess.run([ROOT / binaries[name]], check=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, timeout=60)
        header, *times = result.stdout.splitlines()
        device = header.removeprefix("adapter ").removesuffix(" compute=true") if name=="gpu" else json.loads(header.removeprefix("wgpu "))
        if adapter is None:
            adapter = device
        if adapter != device or len(times) != 10:
            raise RuntimeError(result.stdout)
        samples[name].extend(map(int,times))
print(adapter)
for name, values in samples.items():
    print(f"{name}: {len(values)} batches of 100, median {statistics.median(values)/1e6:.3f} ms, p90 {statistics.quantiles(values,n=10)[8]/1e6:.3f} ms")
(ROOT / "compare/results.json").write_text(json.dumps({"adapter":adapter,"batch_ns":samples},indent=2)+"\n")
