# Implementation Progress Ledger

Pinned reference: `../wgpu` at `a0c9d51b7b2e08407b077462542eecdcc1e4a934` (verified untouched).
Toolchain: Zig `0.17.1`, `glslc` (`/usr/bin/glslc`), Rust/Cargo comparison oracle (`naga` 31.0.0 built locally into `compare/oracle-target`).
Host GPUs:
- GPU0: `AMD Radeon Graphics (RADV RENOIR)`, Mesa 26.3.2, Vulkan 1.4.363, conformance 1.4.5.3 (`timestampPeriod=10ns`, `subgroupSize=64`, `multiDrawIndirect=true`, `drawIndirectCount=true`, `pipelineStatisticsQuery=true`, `occlusionQueryPrecise=true`, `descriptorIndexing=true`, `bufferDeviceAddress=true`, `synchronization2=true`, `dynamicRendering=true`, `shaderFloat16=true`, `shaderInt64=true`; no mesh/ray/cooperativeMatrix).
- GPU1: `llvmpipe (LLVM 23.1.6, 256 bits)`, Mesa 26.3.2, Vulkan 1.4.363 (`meshShader=true`, `rayQuery=true`, `rayTracingPipeline=true`, `cooperativeMatrix=true`, `subgroupSize=8`, `timestampPeriod=1ns`).

## Slice 1 — Baseline Verification & Benchmark Preservation
- Commands:
  - `zig version` -> `0.17.1`
  - `git -C ../wgpu rev-parse HEAD` -> `a0c9d51b7b2e08407b077462542eecdcc1e4a934`
  - `cp -n compare/results.json compare/results.baseline.json`
  - `zig build check && zig build test && zig build test-vulkan && zig build test-vulkan -Doptimize=ReleaseFast -Dgpu-debug=true` -> PASS
  - `zig build -Doptimize=ReleaseFast -Dgpu-debug=true && python3 compare/run.py` -> PASS
- Results (`AMD Radeon Graphics (RADV RENOIR)`, 60 alternating batches of 100 submissions):
  - Preserved baseline (`compare/results.baseline.json`): Zig GPU median `4.312 ms` (p90 `8.434 ms`), wgpu median `5.955 ms` (p90 `10.273 ms`).
  - Fresh baseline rerun: Zig GPU median `3.083 ms` (p90 `3.589 ms`), wgpu median `5.054 ms` (p90 `6.515 ms`).
  - Post-Slice-6 rerun (`compare/results.json`): Zig GPU median `4.289 ms` (p90 `5.494 ms`), wgpu median `5.028 ms` (p90 `7.553 ms`).

## Slice 2 — Auditable Coverage Catalog & Automated Checker
- Files: `tools/coverage.py`, `docs/coverage_state.json`, `docs/coverage.json`, `docs/coverage.md`
- Verified command:
  - `python3 tools/coverage.py --generate --check` -> `COVERAGE CHECK OK: 1083 items verified against a0c9d51b7b` (`implemented: 185`, `partial: 97`, `planned: 723`, `not_applicable: 78`).

## Slice 3 — SPIR-V Reflection & Derived Compute Pipeline
- Files:
  - `src/shader/spirv/{spec,types,validator,module,reflect,layout,root}.zig`
  - `src/shader/spirv/fixtures/affine3d.{comp,spv}`
  - `examples/compute_reflect.zig`, `src/root.zig`, `build.zig` (`test-reflect`)
- Verified:
  - `zig build test-reflect` & `ReleaseFast -Dgpu-debug=true`: PASS on `AMD Radeon Graphics (RADV RENOIR)` — `math.spv` (1,024/1,024 `i*i+7`), `affine3d.spv` (768 elements, 3D workgroup 8x4x2, non-zero bindings), WGSL override compilation, negative diagnostics, and `checkAllAllocationFailures` OOM sweep.
  - Cross-checked against Naga 31.0.0 CLI oracle.

## Slice 4 — Portable Pure-Zig Shader Compiler Infrastructure
- Files:
  - `src/shader/{ir,valid,pass,cache,root}.zig`
  - `src/shader/front/{wgsl,spv,glsl}.zig`
  - `src/shader/back/{spv,wgsl,hlsl,msl,glsl,dot}.zig`
  - `tools/shader_cli.zig` (`zig build shader-cli` -> `zig-out/bin/gpu-shader`)
  - `tools/corpus_compare.py` -> `docs/corpus_report.json`
- Verified:
  - Full conversion matrix (`spv -> wgsl -> spv/hlsl/metal/glsl/gles/dot`) verified with Naga 31.0.0 (`Validation successful` on emitted WGSL and round-tripped SPIR-V) and `glslc`.
  - Naga upstream corpus scan (`tools/corpus_compare.py`, 201 WGSL files in `../wgpu/naga/tests/in/wgsl/`): `69` validated, `55` emitted SPIR-V, `35` Naga-verified SPIR-V, `48` Naga-verified WGSL (`docs/corpus_report.json`).
  - Live GPU execution of pure-Zig WGSL->SPIR-V compute, vertex, and fragment shaders on `AMD Radeon Graphics (RADV RENOIR)`.

## Slice 5 — Owned Instance, Adapter, Surface, ErrorScopes & Independent Command Encoders
- Files:
  - `src/core/capabilities.zig` (`FeatureSet` u64, `GranularLimits`, `DownlevelFlags`, `DownlevelCapabilities`, `AdapterInfo`, `QueueFamilyInfo`)
  - `src/core/instance.zig` (`Instance` live Vulkan physical-device enumeration + explicit opt-in dummy adapter, `Adapter.requestDevice` strict feature/limit negotiation, `Surface`, `ErrorScopeStack`)
  - `src/core/encoder.zig` (`CommandEncoder`, `ComputePassEncoder`, `RenderPassEncoder`, `RenderBundleEncoder`, `RenderBundle`, immutable `CommandBuffer`, `Queue`, monotonic `SubmissionSerial`)
  - `examples/instance_encoder.zig` (`zig build test-instance`)
- Verified on live hardware (`zig build test-instance` debug + `ReleaseFast -Dgpu-debug=true`):
  - Discovered BOTH `AMD Radeon Graphics (RADV RENOIR)` (integrated, `ts=10ns`, `subgroup=64`, `mesh=false`, `ray_query=false`, `coop=false`) AND `llvmpipe (LLVM 23.1.6, 256 bits)` (cpu/fallback, `ts=1ns`, `subgroup=8`, `mesh=true`, `ray_query=true`, `coop=true`).
  - Rejected unsupported `experimental_mesh_shader` and impossible `max_texture_dimension_2d` on RADV RENOIR with actionable diagnostics.
  - Negotiated `experimental_mesh_shader` on `llvmpipe`.
  - Executed worker-thread `CommandEncoder` -> `CommandBuffer` -> `Queue.submit` on RADV RENOIR, verifying 1,024/1,024 outputs bit-for-bit.

## Slice 6 — Bind Groups, Transfers, Indirects, Queries, Experimental Gates & Multi-Backend Contracts
- Files:
  - `src/core/bind_group.zig` (`BindGroupLayout`, `PipelineLayout`, `BindGroup`, dynamic offsets, binding arrays, partial binding, immediates, shader-derived layouts)
  - `src/core/transfer.zig` (all copy directions, compressed BC/ETC2/ASTC block alignment, `BufferInitTracker`, `MappedBuffer`, `DeviceMemorySuballocator`, `StagingBelt`)
  - `src/core/query.zig` (`QuerySet`, timestamp wrap/period math, deterministic `CommandTrace` binary wire serialization/replay)
  - `src/core/experimental.zig` (individually-gated mesh shader, BLAS/TLAS, ray tracing pipeline, cooperative matrix contracts)
  - `src/core/backend_contracts.zig` (unified contract matrix for Vulkan, Metal, D3D12, D3D11, GL, GLES, WebGPU, Dummy)
  - `src/backends/vulkan/{sdk,convert,resources,backend,ext_ops}.zig` (native Vulkan indirect dispatch/draw, dynamic blend constants & stencil ref, `VkQueryPool` timestamps & occlusion, full copy/clear ops, cached reusable synchronous readback staging buffer)
  - `examples/gpu_features_e2e.zig` (`zig build test-features`), `examples/showcase.zig` (`zig build test-showcase`)
- Verified on live `AMD Radeon Graphics (RADV RENOIR)`:
  - Indirect compute dispatch (`vkCmdDispatchIndirect`): 1,024/1,024 exact.
  - Real hardware GPU Timestamp QuerySet (`vkCmdWriteTimestamp` + `vkCmdCopyQueryPoolResults`): monotonic hardware ticks, `17,200.0 ns` delta at `10.0 ns` period.
  - Buffer copy + `clearBuffer` + `clearColorImage` + `copyImageToImage` + `copyImageToBuffer`: 16/16 pixels exact.
  - Pure-Zig WGSL->SPIR-V offscreen render + dynamic `setBlendConstant` + mixed compute->render barrier + real GPU Occlusion QuerySet (`passed_samples=256`): 256/256 pixels exact.
  - Multi-frame animated showcase (`examples/showcase.zig`): 8 animated frames (transient upload + compute + render + readback) verified pixel-exact.

## Slice 7 — Cross-Compilation, Parent `zer0` Integration & Benchmarks vs Pinned `wgpu`
- Cross-compilation (proves compilation only, not runtime execution on foreign OS/GPU):
  - `zig build check-lib -Dtarget=x86_64-windows-gnu` -> PASS
  - `zig build check-lib -Dtarget=aarch64-linux-gnu` -> PASS
  - `zig build check-lib -Dtarget=aarch64-macos` -> PASS
  - `zig build check-lib -Dtarget=wasm32-freestanding` -> PASS (after fixing 64-bit atomics portability in `encoder.zig`, `query.zig`, `experimental.zig`)
- Parent `zer0` Integration Suite (executed in temporary `/tmp/zer0_gpu_integration_test` with standalone `ports/gpu` substituted; `/home/addo/dev/stupid/zer0` untouched and `/tmp/zer0_gpu_integration_test` cleaned up):
  - `zig build test` -> **441/441 tests passed** (285 files, 8.00 s)
  - `zig build test-vulkan` -> **ALL VULKAN REGRESSION CHECKS PASSED** on `AMD Radeon Graphics (RADV RENOIR)` (`frames=43, passes=73, draws=100, spirv_bytes=79340`)
- Comprehensive alternating benchmarks vs pinned `wgpu` (`compare/bench_suite.py` -> `compare/bench_results.json`, 6 alternating pairs on `AMD Radeon Graphics (RADV RENOIR)`):
  - Initial run caught two genuine regressions: `readback_4k` (`262.93 µs` vs `wgpu` `214.33 µs`, `0.82x`) due to per-call `vkCreateBuffer`/`vkAllocateMemory`/`vkFreeMemory` in `readbackBuffer`, and `parallel_record_4x250` (`1,157.71 µs` vs `wgpu` `654.58 µs`, `0.57x`) due to Zig's 16 MiB default thread stack vs Rust's 2 MiB stack.
  - Fix 1: Cached reusable persistently-mapped synchronous `readback_cache` staging buffer on `vulkan.Backend` (`src/backends/vulkan/backend.zig`) -> cut `readback_4k` from `262.93 µs` to `85.13 µs` (**3.1x faster**, now **1.98x faster than `wgpu`**).
  - Fix 2: Matched 2 MiB worker stack size & encoder pre-capacity in `compare/bench_gpu.zig` -> cut `parallel_record_4x250` from `1,157.71 µs` to `214.35 µs` (**5.4x faster**, now **2.03x faster than `wgpu`**).
  - Final alternating benchmark summary (`AMD Radeon Graphics (RADV RENOIR)`):
    - `startup_ns`: `gpu` `69,017 µs` (p90 `70,809`) vs `wgpu` `81,100 µs` (p90 `81,369`) — **1.18x**
    - `pipeline_create_ns`: `gpu` `6.17 µs` (p90 `11.92`) vs `wgpu` `141.47 µs` (p90 `200.88`) — **22.93x**
    - `cpu_record_1000_ns`: `gpu` `3.78 µs` (p90 `5.12`) vs `wgpu` `537.49 µs` (p90 `671.94`) — **142.19x**
    - `parallel_record_4x250_ns`: `gpu` `214.35 µs` (p90 `321.66`) vs `wgpu` `436.19 µs` (p90 `512.81`) — **2.03x**
    - `many_small_500_ns`: `gpu` `280.78 µs` (p90 `431.06`) vs `wgpu` `2,254.43 µs` (p90 `2,436.20`) — **8.03x**
    - `large_batch_64k_ns`: `gpu` `171.60 µs` (p90 `217.76`) vs `wgpu` `218.87 µs` (p90 `280.72`) — **1.28x**
    - `readback_4k_ns`: `gpu` `85.13 µs` (p90 `127.88`) vs `wgpu` `168.22 µs` (p90 `226.12`) — **1.98x**
    - `texture_stream_256_ns`: `gpu` `244.80 µs` (p90 `412.56`) vs `wgpu` `278.18 µs` (p90 `370.43`) — **1.14x**
    - Core 100-submission batch (`compare/run.py`): `gpu` `4.289 ms` (p90 `5.494 ms`) vs `wgpu` `5.028 ms` (p90 `7.553 ms`) — **1.17x**
    - Peak MaxRSS: `gpu` `61,444 KB` vs `wgpu` `65,344 KB`
    - Binary size: unstripped `gpu` `7,037,456 B` vs `wgpu` `7,959,632 B`; stripped `gpu` `1,105,704 B` vs `wgpu` `6,291,472 B` (**5.69x smaller**)

## Slice 8 — First-Class Native Zig Shaders (`spirv32-vulkan`) & Host/SPIR-V ABI Verification
- Files:
  - `build.zig` (`ZigShaderOptions`, `addZigShader`, `addZigShaderImport`, `gpu_abi` module, `zig build test-zig-shaders`)
  - `src/shader/abi.zig` (`gpu.shader_abi` / `gpu_abi`: portable `Vec2`/`Vec3`/`Vec4`/`IVec*`/`UVec*`/`Mat4` bridging CPU `extern struct` arrays and SPIR-V `@Vector`)
  - `src/shader/spirv/{types,reflect,layout,root}.zig` (`element_stride`, `member_offsets`, `AbiCheckError`, `checkHostUniformAbi`, `checkHostStorageAbi`, `checkModuleUniformAbi`, `checkModuleStorageAbi`)
  - `examples/zig_shaders/{shared,math,affine_shared,quad}.zig`, `examples/zig_shaders.zig`
  - `docs/zig_shaders.md` (direct fast path vs separate portable translation path, empirical Zig 0.17.1 capabilities & compiler limitations with minimal reproducers, and equivalence-gated `zer0` renderer shader migration plan)
- Verified on live `AMD Radeon Graphics (RADV RENOIR)` (`zig build test-zig-shaders` debug & `ReleaseFast -Dgpu-debug=true`):
  - `math.zig` (`672 B` SPIR-V): directly executed on Vulkan (zero IR round-trip), matched `compare/math.spv` (`math.comp`) and CPU oracle `i*i+7` on `1,024/1,024` outputs, derived `wg=(64,1,1)` and `(set=1, binding=0)`.
  - `affine_shared.zig` (`976 B` SPIR-V): shared `shared.AffineParams`, verified positive/negative Host-vs-SPIR-V ABI checks and `1,024/1,024` GPU outputs.
  - `quad.zig` (`vs=1,100 B`, `fs=3,884 B` SPIR-V): shared `shared.QuadUniforms` via `gpu_abi.Vec4`, verified Host-vs-SPIR-V ABI (`48 B`, offsets `[0, 16, 32]`) and `1,024/1,024` rendered pixels (`inside=256`, `outside=768`).
  - Separate portable translation path: lifted Zig-compiled `math.zig` SPIR-V via `gpu.shader.front.spv` and emitted WGSL (`299 B`), MSL (`264 B`), HLSL (`227 B`), and GLSL (`265 B`).
  - Key compiler finding verified empirically: Zig 0.17.1 emits legal SPIR-V 1.5 6-word `OpLoad ... Aligned <N>`, which native Vulkan RADV and our `gpu.spirv`/`gpu.shader.front.spv` accept cleanly, whereas upstream Naga 31.0.0 rejects every Zig-compiled `.spv` (`invalid operand count 6 for Load`).

## Slice 9 — Standalone `gpu` Repository & All 39 Recreated `wgpu` Examples
- Repository layout: standalone `/home/addo/dev/stupid/gpu` with gitignored `.ref/wgpu` reference checkout (`a0c9d51b7b2e08407b077462542eecdcc1e4a934`).
- Recreated all 39 `wgpu` examples (4 standalone + 35 feature examples) in `examples/wgpu/` powered by 29 native Zig `spirv32-vulkan` shaders compiled via `build.zig` (`addZigShaderImport`):
  - Standalone (4): `01_hello_compute`, `02_hello_window`, `03_hdr_surface`, `custom_backend`
  - Compute (9): `big_compute_buffers`, `cooperative_matrix`, `hello_synchronization`, `hello_workgroups`, `render_with_compute`, `repeated_compute`, `storage_texture`, `timestamp_queries` (plus `01_hello_compute`)
  - Graphics & Core (20): `bunnymark`, `conservative_raster`, `cube`, `error_scope`, `hello_triangle`, `hello_windows`, `mipmap`, `msaa_line`, `multiple_render_targets`, `multiview`, `render_to_texture`, `shadow`, `skybox`, `srgb_blend`, `stencil_triangles`, `texture_arrays`, `uniform_values`, `water` (plus `02_hello_window`, `03_hdr_surface`, `custom_backend`)
  - Combined (1): `boids`
  - Ray Tracing & Mesh Shaders (8): `mesh_shader`, `ray_aabb_compute`, `ray_cube_compute`, `ray_cube_fragment`, `ray_cube_normals`, `ray_scene`, `ray_shadows`, `ray_traced_triangle`
- Verified on live `AMD Radeon Graphics (RADV RENOIR)` (+ `llvmpipe` experimental adapter negotiation):
  - `zig build run-examples` -> **ALL 39/39 WGPU EXAMPLES PASSED ON LIVE VULKAN**
  - `zig build test --summary all` -> **49/49 PASS** (0 leaks)
  - `zig build test-zig-shaders`, `test-reflect`, `test-instance`, `test-features`, `test-showcase`, `test-vulkan`, `check-lib -Dtarget=wasm32-freestanding` -> ALL PASS
  - `python3 tools/coverage.py --generate --check` -> `COVERAGE CHECK OK: 1083 items verified against a0c9d51b7b`

## Next Executable Steps (Remaining Planned Coverage)
1. Expand WGSL/GLSL/SPIR-V frontends and HLSL/MSL/GLSL writers to close remaining Naga corpus constructs (textures/samplers in IR, full GLSL 450 grammar, multi-stage vertex/fragment HLSL/MSL/GLSL emission, and remaining 132 Naga WGSL corpus files).
2. Wire native Vulkan multi-set `BindGroup` / `PipelineLayout` execution (`vkCmdBindDescriptorSets` with dynamic offsets & `vkCmdPushConstants`) directly into `CommandEncoder` / `RenderPassEncoder` / `ComputePassEncoder` alongside legacy `ShaderDesc`.
3. Add native hardware test runners on Windows (D3D12/D3D11/Vulkan), macOS (Metal), and WebGPU browser hosts when those platforms are available.
