# GPU and wgpu capability review

Baseline reviewed against gfx-rs/wgpu a0c9d51b7b2e08407b077462542eecdcc1e4a934, with zer0 v0.3.0 and its standalone GPU fork. The ignored sibling directories are `ports/gpu` (implementation) and `ports/wgpu` (read-only reference). This is a baseline for the fork. Later changes belong in its evidence ledger. A backend file establishes source coverage only.

## Architecture

| Reference | Zig starting point | Work to close the gap |
| --- | --- | --- |
| wgpu/src/api | src/root.zig, Device and Pass | Owned instances, adapters, queues, encoders, bundles, error scopes and surface configuration |
| wgpu-types | src/types.zig and enums | Explicit feature requests, stage and alignment limits, optional formats and downlevel profiles |
| wgpu-core | src/core, src/validation | Track lifetimes across recording and submission, resource initialization, indirect arguments, query validation and replay |
| wgpu-hal | src/backends | Native feature discovery, portable resource contracts and a shared backend test suite |
| naga, naga-types | src/shader/spirv | Typed portable IR, source languages, semantic validation, transformation and multiple writers |
| wgpu-naga-bridge | ShaderDesc and BindSlots | Derive bindings, validate shader interfaces and infer layouts |
| naga-cli, tests, examples | compare and Zig tests | Conversion CLI, corpus comparison, cross-driver conformance, tooling and performance |
| wgpu-core-remote | No public equivalent | Define a serializable command and object protocol where remote execution is required |

## Shader pipeline

Naga reads WGSL, binary SPIR-V and a subset of Vulkan-style GLSL 440+. It emits SPIR-V, WGSL, HLSL, MSL, desktop GLSL and GLSL ES. DOT visualizes graphs. HLSL and MSL are output languages. Native compilers still produce driver binaries such as DXIL. Individual conversions depend on stage, language version, features and target restrictions. See `naga/README.md`, `naga/src/front`, `ir`, `valid`, `proc` and `back`.

Our SPIR-V builder emits instructions. Its validator checks framing, IDs, section order, functions and entry points. Reflection extracts bindings and locations. Those capabilities do not include a portable semantic IR. A Zig shader compiled through Zig's SPIR-V target still needs a target-specific translation path on other APIs. Currently ShaderFunction accepts native source or bytecode and callers provide backend binding numbers.

Generic binary tools belong to gpu.spirv. UI shaders depend on zer0's material ABI and live with the renderer. Keep the standalone module free of UI dependencies. The two copies of generic code must be compared when promoting standalone changes back to zer0.

## Capability inventory

| Area | Present in the fork at review | Missing or incomplete relative to the reference |
| --- | --- | --- |
| Platforms | Vulkan, Metal, D3D11/12, GL/GLES, WebGPU sources and a dummy backend. Linux Vulkan bootstrap | Portable discovery, surface negotiation, browser and native conformance, recovery after device loss |
| Devices | Independent state, typed handles, format queries, limits, validation modes, loss notifications | Requested versus enabled features, downlevel reporting, structured error capture, completion notifications |
| Recording | One current pass per device, direct draws and dispatch, commit | Independent and parallel encoders, finished command buffers, ordered queue submission, reusable render bundles |
| Bindings | Fixed slots, uniforms, views, samplers, storage buffers and images | Public bind groups and layouts, dynamic offsets, arrays, immediate data and shader-derived layouts |
| Graphics | Indexed and instanced draws, MRT, depth, stencil, MSAA, fixed-function state | Indirect draws, indexed indirect, multi-draw and count variants, multiview, dynamic blend constants and stencil reference |
| Compute | Direct workgroups, storage resources and readback | Indirect dispatch, subgroup capability negotiation, workgroup limits and portable specialization |
| Transfers | Buffer copies, uploads, sealing, transient writes, synchronous and asynchronous reads | Texture copies in both directions, direct texture copies, explicit clears, mapped ranges, external texture support |
| Memory | Pools, backend barriers, upload arenas, deferred deletion | General suballocation, budget reports, initialization tracking, synchronization across independent submissions |
| Diagnostics | Labels, debug groups, frame counters, Vulkan pipeline cache | Timestamp periods, query sets, occlusion and pipeline statistics, capture, trace/replay and structured shader errors |
| Advanced | No comparable public surface | Feature-gated mesh tasks, acceleration structures, ray queries and pipelines, cooperative matrices. Several are experimental in wgpu |

Inspect `wgpu/src/api/{device,adapter,queue,command_encoder,render_pass,compute_pass}.rs`, `wgpu-types/src/{features,limits}.rs` and the backend mapping before judging each item. The table groups work. A full inventory must track individual operations, feature flags and negative cases.

## Measured baseline and acceptance

The standalone fork fixed a stale handle alias after 65,536 slot reuses and a stale Pass ending a subsequent pass. Retain tests for both. The original release predates the fixes. The fork passed the Radeon pixel probe when substituted into a temporary zer0 tree.

On AMD Radeon Graphics (RADV RENOIR), six alternating process pairs, ten timed batches per process, 100 submissions per batch, yielded these end-to-end times. Each dispatch wrote 1,024 unsigned integers using the same SPIR-V input. Readback checked the final contents after each batch outside the timer.

| API | Median ms | P90 ms |
| --- | ---: | ---: |
| Zig GPU | 4.312 | 8.434 |
| wgpu | 5.955 | 10.273 |

This measures command submission and completion on one workload. It excludes compilation, setup and readback. Validation and wait paths differ. Preserve raw timings, pin revisions and compare output before interpreting performance. Add rendering, transfer, compute, memory, latency, build-time and binary-size measurements separately.

For every supported pairing require a public example, positive and negative tests, backend execution with an independent oracle, failure cleanup, and an evidence record. For optional features require accurate capability reporting and deterministic rejection on unsupported devices. Keep source coverage, cross-compilation, execution and performance separate. Test the compiler against Naga fixtures and independent target validators. Keep the benchmark outside the correctness gate.
