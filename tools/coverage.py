#!/usr/bin/env python3
"""Auditable capability catalog generator & freshness/completeness checker.

Inventories the pinned .ref/wgpu checkout (a0c9d51b7b2e08407b077462542eecdcc1e4a934)
across wgpu/src/api, wgpu-types/src, wgpu-hal, wgpu-core, naga, naga-types,
wgpu-naga-bridge, tooling, tracing, remote execution, browser, and backend-specific
paths. Emits docs/coverage.json and docs/coverage.md, and in --check mode verifies
zero unclassified reference additions and zero stale tests/evidence.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WGPU_DIR = (ROOT / ".ref/wgpu").resolve()
PINNED_REV = "a0c9d51b7b2e08407b077462542eecdcc1e4a934"
STATE_PATH = ROOT / "docs/coverage_state.json"
JSON_OUT = ROOT / "docs/coverage.json"
MD_OUT = ROOT / "docs/coverage.md"


def verify_pinned_rev() -> str:
    rev = subprocess.check_output(
        ["git", "-C", str(WGPU_DIR), "rev-parse", "HEAD"], text=True
    ).strip()
    if rev != PINNED_REV:
        raise RuntimeError(f"Expected .ref/wgpu at {PINNED_REV}, got {rev}")
    return rev


def scan_zig_tests_and_files() -> tuple[set[str], set[str]]:
    tests: set[str] = set()
    files: set[str] = set()
    for base in ("src", "examples", "compare", "docs", "tools"):
        p = ROOT / base
        if not p.exists():
            continue
        for fp in p.rglob("*"):
            if not fp.is_file():
                continue
            rel = fp.relative_to(ROOT).as_posix()
            if ".zig-cache" in rel or "target/" in rel or "oracle-target/" in rel:
                continue
            files.add(rel)
            if fp.suffix == ".zig":
                text = fp.read_text(errors="replace")
                for m in re.finditer(r'^\s*test\s+"([^"]+)"', text, re.M):
                    tests.add(m.group(1))
                for m in re.finditer(r'fn\s+(run[A-Za-z0-9_]+|test[A-Za-z0-9_]+)\s*\(', text):
                    tests.add(f"{rel}:{m.group(1)}")
    return tests, files


def extract_api_items() -> list[dict]:
    items = []
    api_dir = WGPU_DIR / "wgpu/src/api"
    for fp in sorted(api_dir.glob("*.rs")):
        rel = fp.relative_to(WGPU_DIR).as_posix()
        if fp.name in ("mod.rs", "command_buffer_actions.rs"):
            continue
        text = fp.read_text(errors="replace")
        # Public types/items
        for m in re.finditer(
            r"^pub\s+(?:unsafe\s+)?(struct|enum|trait|type|fn|const)\s+([A-Za-z_][A-Za-z0-9_]*)",
            text,
            re.M,
        ):
            kind, name = m.group(1), m.group(2)
            items.append(
                {
                    "category": "api",
                    "kind": kind,
                    "ref_symbol": f"wgpu::{name}",
                    "ref_path": rel,
                }
            )
        # Public methods on types in this file
        cur_impl = None
        for line in text.splitlines():
            mi = re.match(
                r"^impl(?:<[^>]*>)?\s+(?:[A-Za-z0-9_:<>]+\s+for\s+)?([A-Za-z_][A-Za-z0-9_]*)",
                line,
            )
            if mi:
                cur_impl = mi.group(1)
            mf = re.match(
                r"^\s+pub\s+(?:unsafe\s+)?(?:const\s+)?(?:async\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)",
                line,
            )
            if mf and cur_impl:
                items.append(
                    {
                        "category": "api",
                        "kind": "method",
                        "ref_symbol": f"wgpu::{cur_impl}::{mf.group(1)}",
                        "ref_path": rel,
                    }
                )
    return items


def extract_feature_flags() -> list[dict]:
    fp = WGPU_DIR / "wgpu-types/src/features.rs"
    rel = fp.relative_to(WGPU_DIR).as_posix()
    text = fp.read_text(errors="replace")
    items = []
    section = "wgpu"
    for line in text.splitlines():
        if "pub struct FeaturesWGPU" in line:
            section = "wgpu"
        elif "pub struct FeaturesWebGPU" in line:
            section = "webgpu"
        m = re.match(r"^\s+const\s+([A-Z0-9_]+)\s*=", line)
        if m:
            name = m.group(1)
            if name == "EXPERIMENTAL_PASSTHROUGH_SHADERS" or name.startswith("EXPERIMENTAL_"):
                tier = "experimental"
            elif section == "webgpu":
                tier = "optional"
            else:
                tier = "optional"
            items.append(
                {
                    "category": "features",
                    "kind": "feature_flag",
                    "tier": tier,
                    "ref_symbol": f"wgpu_types::Features::{name}",
                    "ref_path": rel,
                    "feature_group": section,
                }
            )
    return items


def extract_limits_and_downlevel() -> list[dict]:
    fp = WGPU_DIR / "wgpu-types/src/limits.rs"
    rel = fp.relative_to(WGPU_DIR).as_posix()
    text = fp.read_text(errors="replace")
    items = []
    in_limits = False
    in_dl_flags = False
    for line in text.splitlines():
        if re.match(r"^pub struct Limits\b", line):
            in_limits = True
            continue
        if in_limits and line.startswith("}"):
            in_limits = False
        if in_limits:
            m = re.match(r"^\s+pub\s+([a-z0-9_]+):\s*([A-Za-z0-9_]+)", line)
            if m:
                items.append(
                    {
                        "category": "limits",
                        "kind": "limit_field",
                        "tier": "core",
                        "ref_symbol": f"wgpu_types::Limits::{m.group(1)}",
                        "ref_path": rel,
                    }
                )
        if "pub struct DownlevelFlags" in line:
            in_dl_flags = True
            continue
        if in_dl_flags and re.match(r"^\s+\}", line):
            in_dl_flags = False
        if in_dl_flags:
            m = re.match(r"^\s+const\s+([A-Z0-9_]+)\s*=", line)
            if m:
                items.append(
                    {
                        "category": "downlevel",
                        "kind": "downlevel_flag",
                        "tier": "downlevel",
                        "ref_symbol": f"wgpu_types::DownlevelFlags::{m.group(1)}",
                        "ref_path": rel,
                    }
                )
    return items


def extract_wgpu_types_items() -> list[dict]:
    items = []
    base = WGPU_DIR / "wgpu-types/src"
    for fp in sorted(base.rglob("*.rs")):
        rel = fp.relative_to(WGPU_DIR).as_posix()
        text = fp.read_text(errors="replace")
        for m in re.finditer(
            r"^pub\s+(?:unsafe\s+)?(struct|enum|trait|type|fn|const)\s+([A-Za-z_][A-Za-z0-9_]*)",
            text,
            re.M,
        ):
            items.append(
                {
                    "category": "types",
                    "kind": m.group(1),
                    "ref_symbol": f"wgpu_types::{m.group(2)}",
                    "ref_path": rel,
                }
            )
    return items


def extract_hal_items() -> list[dict]:
    items = []
    lib_fp = WGPU_DIR / "wgpu-hal/src/lib.rs"
    rel = lib_fp.relative_to(WGPU_DIR).as_posix()
    text = lib_fp.read_text(errors="replace")
    cur_trait = None
    for line in text.splitlines():
        mt = re.match(r"^pub\s+trait\s+([A-Za-z_][A-Za-z0-9_]*)", line)
        if mt:
            cur_trait = mt.group(1)
            items.append(
                {
                    "category": "hal",
                    "kind": "trait",
                    "ref_symbol": f"wgpu_hal::{cur_trait}",
                    "ref_path": rel,
                }
            )
            continue
        if cur_trait and line.startswith("}"):
            cur_trait = None
        if cur_trait:
            mf = re.match(r"^\s+(?:unsafe\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)", line)
            if mf:
                items.append(
                    {
                        "category": "hal",
                        "kind": "trait_method",
                        "ref_symbol": f"wgpu_hal::{cur_trait}::{mf.group(1)}",
                        "ref_path": rel,
                    }
                )
    # Backend modules in wgpu-hal/src
    for sub in sorted((WGPU_DIR / "wgpu-hal/src").iterdir()):
        if sub.is_dir() and (sub / "mod.rs").exists():
            items.append(
                {
                    "category": "backend",
                    "kind": "hal_backend",
                    "tier": "backend_specific",
                    "ref_symbol": f"wgpu_hal::{sub.name}",
                    "ref_path": (sub / "mod.rs").relative_to(WGPU_DIR).as_posix(),
                }
            )
    return items


def extract_core_items() -> list[dict]:
    items = []
    base = WGPU_DIR / "wgpu-core/src"
    for fp in sorted(base.rglob("*.rs")):
        rel = fp.relative_to(WGPU_DIR).as_posix()
        mod_name = rel.removeprefix("wgpu-core/src/").removesuffix(".rs").replace("/mod", "").replace("/", "::")
        if mod_name == "lib":
            continue
        text = fp.read_text(errors="replace")
        pub_fns = re.findall(r"^\s+pub\s+(?:unsafe\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)", text, re.M)
        items.append(
            {
                "category": "core",
                "kind": "core_module",
                "ref_symbol": f"wgpu_core::{mod_name}",
                "ref_path": rel,
                "method_count": len(pub_fns),
            }
        )
    return items


def extract_naga_and_bridge_items() -> list[dict]:
    items = []
    # wgpu-naga-bridge
    bridge_fp = WGPU_DIR / "wgpu-naga-bridge/src/lib.rs"
    rel = bridge_fp.relative_to(WGPU_DIR).as_posix()
    for m in re.finditer(r"^pub\s+fn\s+([A-Za-z_][A-Za-z0-9_]*)", bridge_fp.read_text(), re.M):
        items.append(
            {
                "category": "bridge",
                "kind": "fn",
                "ref_symbol": f"wgpu_naga_bridge::{m.group(1)}",
                "ref_path": rel,
            }
        )
    # naga-types
    for fp in sorted((WGPU_DIR / "naga-types/src").glob("*.rs")):
        rel = fp.relative_to(WGPU_DIR).as_posix()
        for m in re.finditer(
            r"^pub\s+(struct|enum|type|fn)\s+([A-Za-z_][A-Za-z0-9_]*)",
            fp.read_text(errors="replace"),
            re.M,
        ):
            items.append(
                {
                    "category": "naga",
                    "kind": m.group(1),
                    "ref_symbol": f"naga_types::{fp.stem}::{m.group(2)}",
                    "ref_path": rel,
                }
            )
    # naga modules: front, ir, valid, proc, compact, back, arena, diagnostic_filter
    naga_src = WGPU_DIR / "naga/src"
    for sub_rel in [
        "ir/mod.rs",
        "arena/mod.rs",
        "front/wgsl/mod.rs",
        "front/spv/mod.rs",
        "front/glsl/mod.rs",
        "front/atomic_upgrade.rs",
        "valid/mod.rs",
        "valid/analyzer.rs",
        "valid/compose.rs",
        "valid/expression.rs",
        "valid/function.rs",
        "valid/handles.rs",
        "valid/interface.rs",
        "valid/type.rs",
        "proc/constant_evaluator.rs",
        "proc/emitter.rs",
        "proc/index.rs",
        "proc/layouter.rs",
        "proc/namer.rs",
        "proc/overloads/mod.rs",
        "proc/terminator.rs",
        "proc/typifier.rs",
        "compact/mod.rs",
        "back/pipeline_constants.rs",
        "back/spv/mod.rs",
        "back/wgsl/mod.rs",
        "back/hlsl/mod.rs",
        "back/msl/mod.rs",
        "back/glsl/mod.rs",
        "back/dot/mod.rs",
        "diagnostic_filter.rs",
    ]:
        fp = naga_src / sub_rel
        if fp.exists():
            sym = "naga::" + sub_rel.removesuffix(".rs").removesuffix("/mod").replace("/", "::")
            items.append(
                {
                    "category": "naga",
                    "kind": "shader_stage_module",
                    "ref_symbol": sym,
                    "ref_path": fp.relative_to(WGPU_DIR).as_posix(),
                }
            )
    return items


def extract_tooling_remote_browser() -> list[dict]:
    specs = [
        ("tooling", "naga_cli::cli", "naga-cli/src/bin/naga.rs"),
        ("tooling", "wgpu_info::cli", "wgpu-info/src/main.rs"),
        ("tooling", "wgpu_player::trace_replay", "player/src/lib.rs"),
        ("tooling", "wgpu::util::DeviceExt", "wgpu/src/util/device.rs"),
        ("tooling", "wgpu::util::StagingBelt", "wgpu/src/util/belt.rs"),
        ("tooling", "wgpu::util::DownloadBuffer", "wgpu/src/util/init.rs"),
        ("tooling", "wgpu::util::make_spirv", "wgpu/src/util/mod.rs"),
        ("remote", "wgpu_core_remote::Global", "wgpu-core-remote/src/global/mod.rs"),
        ("remote", "wgpu_core_remote::Hub", "wgpu-core-remote/src/hub.rs"),
        ("remote", "wgpu_core_remote_types::ffi", "wgpu-core-remote-types/src/ffi.rs"),
        ("browser", "wgpu::backend::webgpu", "wgpu/src/backend/webgpu.rs"),
        ("browser", "deno_webgpu", "deno_webgpu/src/lib.rs"),
    ]
    items = []
    for cat, sym, rel in specs:
        if (WGPU_DIR / rel).exists():
            items.append(
                {
                    "category": cat,
                    "kind": "subsystem",
                    "tier": "backend_specific" if cat in ("browser", "remote") else "optional",
                    "ref_symbol": sym,
                    "ref_path": rel,
                }
            )
    return items


RUST_CONVENIENCE_SUFFIXES = (
    "::as_hal",
    "::as_custom",
    "::global_id",
    "::as_core",
    "::as_core_opt",
    "::from_hal",
    "::from_custom",
    "::create_buffer_from_hal",
    "::create_texture_from_hal",
    "::create_surface_unsafe",
    "::into_inner",
    "::forget_lifetime",
    "::start_graphics_debugger_capture",
    "::stop_graphics_debugger_capture",
    "::drop",
)


def classify_item(raw: dict, state: dict, idx_counters: dict[str, int]) -> dict:
    sym = raw["ref_symbol"]
    cat = raw["category"]
    prefix_map = {
        "api": "WGPU-API",
        "features": "WGPU-FEAT",
        "limits": "WGPU-LIM",
        "downlevel": "WGPU-DL",
        "types": "WGPU-TYPE",
        "hal": "WGPU-HAL",
        "core": "WGPU-CORE",
        "naga": "NAGA",
        "bridge": "BRIDGE",
        "tooling": "TOOL",
        "remote": "REMOTE",
        "browser": "BROWSER",
        "backend": "BACK",
    }
    prefix = prefix_map[cat]
    idx_counters[prefix] += 1
    item_id = f"{prefix}-{idx_counters[prefix]:04d}"

    # Check exact override first, then prefix rules in state["rules"].
    ov = state.get("exact", {}).get(sym)
    if ov is None:
        for rule in state.get("prefix_rules", []):
            if sym.startswith(rule["prefix"]):
                ov = rule
                break

    tier = raw.get("tier", "core")
    if ov and "tier" in ov:
        tier = ov["tier"]

    # Rust-language-specific convenience grouping
    is_rust_conv = (
        any(sym.endswith(suf) for suf in RUST_CONVENIENCE_SUFFIXES)
        or "WasmNotSend" in sym
        or "PhantomDrop" in sym
        or sym in ("wgpu::SubmissionIndex", "wgpu_types::WasmNotSend", "wgpu_types::WasmNotSendSync")
    )
    if is_rust_conv and ov is None:
        return {
            "id": item_id,
            "category": cat,
            "tier": "rust_convenience",
            "ref_symbol": sym,
            "ref_path": raw["ref_path"],
            "zig_equivalent": "N/A (Rust-specific ownership/FFI/marker helper; Zig uses explicit allocators, typed handles, and BackendOptions native injection)",
            "behavior": "Language-specific Rust trait/lifetime/escape-hatch helper grouped under equivalent Zig handle/native-adoption semantics.",
            "backend_requirements": "N/A (language binding)",
            "status": "not_applicable",
            "positive_test_ids": [],
            "negative_test_ids": [],
            "evidence": ["docs/parity.md"],
        }

    default_zig = "TBD (planned)"
    default_behavior = f"Reference {raw['kind']} `{sym}` from `{raw['ref_path']}`."
    default_backends = "Vulkan, Metal, D3D12, GL/GLES, WebGPU (D3D11 compatibility)"
    if cat == "features":
        default_backends = "Adapter/device capability-gated; deterministic rejection when unsupported"
    elif cat == "downlevel":
        default_backends = "GL/GLES3/WebGL2/D3D11 downlevel capability reporting"
    elif cat == "naga":
        default_backends = "Portable pure-Zig shader compiler (src/shader/)"
    elif cat == "remote":
        default_backends = "Optional serializable command/object transport"
    elif cat == "browser":
        default_backends = "WebGPU / WebGL2 browser host targets"

    if ov:
        return {
            "id": item_id,
            "category": cat,
            "tier": ov.get("tier", tier),
            "ref_symbol": sym,
            "ref_path": raw["ref_path"],
            "zig_equivalent": ov.get("zig_equivalent", default_zig),
            "behavior": ov.get("behavior", default_behavior),
            "backend_requirements": ov.get("backend_requirements", default_backends),
            "status": ov.get("status", "planned"),
            "positive_test_ids": ov.get("positive_test_ids", []),
            "negative_test_ids": ov.get("negative_test_ids", []),
            "evidence": ov.get("evidence", []),
        }

    return {
        "id": item_id,
        "category": cat,
        "tier": tier,
        "ref_symbol": sym,
        "ref_path": raw["ref_path"],
        "zig_equivalent": default_zig,
        "behavior": default_behavior,
        "backend_requirements": default_backends,
        "status": "planned",
        "positive_test_ids": [],
        "negative_test_ids": [],
        "evidence": [],
    }


def collect_all_raw() -> list[dict]:
    all_raw = []
    all_raw.extend(extract_api_items())
    all_raw.extend(extract_feature_flags())
    all_raw.extend(extract_limits_and_downlevel())
    all_raw.extend(extract_wgpu_types_items())
    all_raw.extend(extract_hal_items())
    all_raw.extend(extract_core_items())
    all_raw.extend(extract_naga_and_bridge_items())
    all_raw.extend(extract_tooling_remote_browser())
    # Deduplicate by (category, ref_symbol, ref_path)
    seen = set()
    uniq = []
    for r in all_raw:
        key = (r["category"], r["ref_symbol"], r["ref_path"])
        if key not in seen:
            seen.add(key)
            uniq.append(r)
    return uniq


def build_catalog(state: dict) -> dict:
    rev = verify_pinned_rev()
    raw_items = collect_all_raw()
    counters: dict[str, int] = defaultdict(int)
    entries = [classify_item(r, state, counters) for r in raw_items]

    by_status = Counter(e["status"] for e in entries)
    by_category = defaultdict(lambda: Counter())
    for e in entries:
        by_category[e["category"]][e["status"]] += 1

    return {
        "wgpu_reference_rev": rev,
        "total_items": len(entries),
        "status_counts": dict(sorted(by_status.items())),
        "category_counts": {k: dict(sorted(v.items())) for k, v in sorted(by_category.items())},
        "entries": entries,
    }


def render_markdown(catalog: dict) -> str:
    lines = [
        "# Auditable wgpu & Naga Capability Coverage Catalog",
        "",
        f"Pinned reference: `.ref/wgpu` at `{catalog['wgpu_reference_rev']}`.",
        "Generated from machine-readable data in `docs/coverage.json` and `docs/coverage_state.json` via `python3 tools/coverage.py --generate`.",
        "Automated completeness and staleness check: `python3 tools/coverage.py --check`.",
        "",
        "## Summary",
        "",
        f"- Total cataloged reference items: **{catalog['total_items']}**",
    ]
    for st, cnt in catalog["status_counts"].items():
        lines.append(f"- `{st}`: **{cnt}**")
    lines.extend(
        [
            "",
            "| Category | Implemented | Partial | Planned | Not Applicable | Total |",
            "| --- | ---: | ---: | ---: | ---: | ---: |",
        ]
    )
    for cat, counts in catalog["category_counts"].items():
        imp = counts.get("implemented", 0)
        par = counts.get("partial", 0)
        pln = counts.get("planned", 0)
        na = counts.get("not_applicable", 0)
        tot = imp + par + pln + na
        lines.append(f"| `{cat}` | {imp} | {par} | {pln} | {na} | {tot} |")

    by_cat: dict[str, list[dict]] = defaultdict(list)
    for e in catalog["entries"]:
        by_cat[e["category"]].append(e)

    for cat in sorted(by_cat.keys()):
        lines.extend(
            [
                "",
                f"## Category: `{cat}` ({len(by_cat[cat])} items)",
                "",
                "| ID | Tier | Reference Symbol & Path | Zig Equivalent | Status | Backends / Gates | Positive Tests | Negative Tests | Evidence |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
        )
        for e in by_cat[cat]:
            pos = ", ".join(f"`{t}`" for t in e["positive_test_ids"]) or "—"
            neg = ", ".join(f"`{t}`" for t in e["negative_test_ids"]) or "—"
            ev = ", ".join(f"`{x}`" for x in e["evidence"]) or "—"
            zig_eq = e["zig_equivalent"].replace("|", "\\|")
            req = e["backend_requirements"].replace("|", "\\|")
            lines.append(
                f"| `{e['id']}` | `{e['tier']}` | `{e['ref_symbol']}` (`{e['ref_path']}`) | {zig_eq} | `{e['status']}` | {req} | {pos} | {neg} | {ev} |"
            )
    lines.append("")
    return "\n".join(lines)


def check_catalog(state: dict) -> int:
    errors: list[str] = []
    catalog = build_catalog(state)
    tests, files = scan_zig_tests_and_files()

    if not JSON_OUT.exists():
        errors.append("Missing docs/coverage.json (run --generate)")
    else:
        existing = json.loads(JSON_OUT.read_text())
        if existing.get("wgpu_reference_rev") != catalog["wgpu_reference_rev"]:
            errors.append("docs/coverage.json reference revision mismatch")
        existing_syms = {(e["category"], e["ref_symbol"], e["ref_path"]) for e in existing.get("entries", [])}
        current_syms = {(e["category"], e["ref_symbol"], e["ref_path"]) for e in catalog["entries"]}
        unclassified = current_syms - existing_syms
        if unclassified:
            errors.append(f"{len(unclassified)} unclassified reference items in .ref/wgpu: {sorted(unclassified)[:5]}")
        stale_syms = existing_syms - current_syms
        if stale_syms:
            errors.append(f"{len(stale_syms)} stale reference items no longer in .ref/wgpu: {sorted(stale_syms)[:5]}")
        if existing != catalog:
            errors.append("docs/coverage.json is out of sync with docs/coverage_state.json (run --generate)")

    if not MD_OUT.exists():
        errors.append("Missing docs/coverage.md (run --generate)")
    else:
        expected_md = render_markdown(catalog)
        if MD_OUT.read_text() != expected_md:
            errors.append("docs/coverage.md is stale relative to docs/coverage.json (run --generate)")

    # Verify evidence and test IDs for all implemented/partial entries.
    for e in catalog["entries"]:
        if e["status"] in ("implemented", "partial"):
            for tid in e["positive_test_ids"] + e["negative_test_ids"]:
                if tid not in tests:
                    errors.append(f"{e['id']} ({e['ref_symbol']}): missing/stale test ID `{tid}`")
            for ev in e["evidence"]:
                ev_path = ev.split("#", 1)[0]
                if ev_path not in files:
                    errors.append(f"{e['id']} ({e['ref_symbol']}): missing evidence file `{ev_path}`")
            if e["status"] == "implemented":
                if not e["positive_test_ids"]:
                    errors.append(f"{e['id']} ({e['ref_symbol']}): implemented item missing positive_test_ids")
                if not e["evidence"]:
                    errors.append(f"{e['id']} ({e['ref_symbol']}): implemented item missing evidence")
                if "TBD" in e["zig_equivalent"]:
                    errors.append(f"{e['id']} ({e['ref_symbol']}): implemented item still has TBD zig_equivalent")

    if errors:
        print("COVERAGE CHECK FAILED:", file=sys.stderr)
        for err in errors[:50]:
            print(f"  - {err}", file=sys.stderr)
        if len(errors) > 50:
            print(f"  ... and {len(errors) - 50} more errors", file=sys.stderr)
        return 1

    print(
        f"COVERAGE CHECK OK: {catalog['total_items']} items verified against {catalog['wgpu_reference_rev'][:10]} "
        f"({catalog['status_counts']})"
    )
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--generate", action="store_true", help="Regenerate docs/coverage.json and docs/coverage.md")
    ap.add_argument("--check", action="store_true", help="Verify completeness and evidence freshness")
    args = ap.parse_args()

    state = json.loads(STATE_PATH.read_text()) if STATE_PATH.exists() else {"exact": {}, "prefix_rules": []}
    if args.generate:
        catalog = build_catalog(state)
        JSON_OUT.write_text(json.dumps(catalog, indent=2) + "\n")
        MD_OUT.write_text(render_markdown(catalog))
        print(f"Generated docs/coverage.json and docs/coverage.md ({catalog['total_items']} items: {catalog['status_counts']})")
    if args.check or not args.generate:
        return check_catalog(state)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
