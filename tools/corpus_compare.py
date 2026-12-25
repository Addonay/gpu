#!/usr/bin/env python3
"""Automated shader corpus comparison against pinned .ref/wgpu/naga/tests/in/
and validation against the local Naga 31.0.0 CLI oracle.

Runs zig-out/bin/gpu-shader on WGSL, GLSL, and SPV fixtures from .ref/wgpu/naga/tests/in/,
checks which inputs parse/validate/emit cleanly, and cross-validates emitted WGSL
and SPIR-V outputs with ./compare/oracle-target/release/naga.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WGPU_IN = ROOT / ".ref/wgpu/naga/tests/in"
GPU_SHADER = ROOT / "zig-out/bin/gpu-shader"
NAGA_ORACLE = ROOT / "compare/oracle-target/release/naga"


def run_cmd(args: list[str], timeout: float = 10.0) -> tuple[int, str]:
    try:
        p = subprocess.run(
            args,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout,
        )
        return p.returncode, p.stdout.strip()
    except subprocess.TimeoutExpired:
        return 124, "TIMEOUT"


def main() -> int:
    if not GPU_SHADER.exists():
        print(f"missing {GPU_SHADER}; run `zig build shader-cli`", file=sys.stderr)
        return 2
    has_naga = NAGA_ORACLE.exists()

    summary: dict[str, dict] = {}
    with tempfile.TemporaryDirectory(prefix="gpu-corpus-") as tmp:
        tmp_dir = Path(tmp)

        for lang, subdir, ext in [
            ("wgsl", WGPU_IN / "wgsl", ".wgsl"),
            ("glsl", WGPU_IN / "glsl", ".comp"),
            ("spv", WGPU_IN / "spv", ".spvasm"),
        ]:
            files = sorted(subdir.glob(f"*{ext}")) if subdir.exists() else []
            if lang == "spv":
                # Also check binary .spv fixtures in our own repo + compare/
                files = sorted(
                    list((ROOT / "src/shader/spirv/fixtures").glob("*.spv"))
                    + list((ROOT / "compare").glob("*.spv"))
                )
            passed_validate = []
            passed_roundtrip_spv = []
            passed_naga_spv = []
            passed_naga_wgsl = []
            failed = []

            for f in files:
                rc, out = run_cmd([str(GPU_SHADER), "validate", str(f)])
                if rc != 0:
                    failed.append({"file": f.name, "error": out.splitlines()[0] if out else f"rc={rc}"})
                    continue
                passed_validate.append(f.name)

                spv_out = tmp_dir / f"{f.stem}.spv"
                wgsl_out = tmp_dir / f"{f.stem}.wgsl"
                rc_spv, _ = run_cmd([str(GPU_SHADER), "convert", str(f), str(spv_out)])
                if rc_spv == 0 and spv_out.exists():
                    passed_roundtrip_spv.append(f.name)
                    if has_naga:
                        nrc, _ = run_cmd([str(NAGA_ORACLE), str(spv_out)])
                        if nrc == 0:
                            passed_naga_spv.append(f.name)
                rc_wgsl, _ = run_cmd([str(GPU_SHADER), "convert", str(f), str(wgsl_out)])
                if rc_wgsl == 0 and wgsl_out.exists() and has_naga:
                    nrc, _ = run_cmd([str(NAGA_ORACLE), str(wgsl_out)])
                    if nrc == 0:
                        passed_naga_wgsl.append(f.name)

            # Group top failure reasons for diagnostics.
            reasons: dict[str, int] = {}
            for item in failed:
                key = item["error"]
                reasons[key] = reasons.get(key, 0) + 1
            top_reasons = sorted(reasons.items(), key=lambda kv: -kv[1])[:10]

            summary[lang] = {
                "total": len(files),
                "validated": len(passed_validate),
                "emitted_spv": len(passed_roundtrip_spv),
                "naga_verified_spv": len(passed_naga_spv),
                "naga_verified_wgsl": len(passed_naga_wgsl),
                "failed": len(failed),
                "validated_files": passed_validate[:25],
                "top_failure_reasons": top_reasons,
            }

    out_path = ROOT / "docs/corpus_report.json"
    out_path.write_text(json.dumps(summary, indent=2) + "\n")
    for lang, stats in summary.items():
        print(
            f"{lang:5s}: total={stats['total']:3d} validated={stats['validated']:3d} "
            f"emitted_spv={stats['emitted_spv']:3d} naga_spv={stats['naga_verified_spv']:3d} "
            f"naga_wgsl={stats['naga_verified_wgsl']:3d} failed={stats['failed']:3d}"
        )
        for r, cnt in stats["top_failure_reasons"][:5]:
            print(f"       {cnt:3d}x {r}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
