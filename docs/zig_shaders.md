# First-Class Native Zig Shaders (`spirv32-vulkan`)

`ports/gpu` treats **native Zig shaders** compiled by Zig 0.17.1's built-in `spirv32-vulkan` backend as the primary, zero-overhead shader authoring path for Vulkan, while keeping `gpu.spirv` (reflection, validation, ABI checking, disassembly, and programmatic SPIR-V emission) and `gpu.shader` (the portable WGSL/GLSL/SPIR-V <-> SPIR-V/WGSL/MSL/HLSL/GLSL compiler) cleanly separated.

## Architecture: Direct Fast Path vs. Portable Translation Path

```
                     ┌───────────────────────────────────────────┐
                     │        Shared CPU/GPU ABI Header          │
                     │   extern struct + gpu.shader_abi.Vec4     │
                     └──────────────┬──────────────┬─────────────┘
                                    │              │
                  host target       ▼              ▼   spirv32-vulkan-none
                        ┌──────────────────┐  ┌─────────────────────────┐
                        │ Host Zig Binary  │  │ Zig 0.17.1 SPIR-V       │
                        │ @embedFile(spv)  │◄─┤ Backend (build.zig      │
                        └────────┬─────────┘  │ addZigShaderImport)     │
                                 │            └─────────────────────────┘
                                 ▼
                  ┌──────────────────────────────────────┐
                  │ gpu.spirv (Validate, Reflect,        │
                  │ Derive Bindings & Workgroup Size,    │
                  │ Check Host-vs-SPIR-V ABI Offsets)    │
                  └──────┬───────────────────────┬───────┘
                         │                       │
      FAST DIRECT PATH   ▼                       ▼   SEPARATE PORTABLE PATH
        (zero IR round-trip)               (non-Vulkan backends / cross-compile)
      ┌────────────────────────┐      ┌────────────────────────────────────────┐
      │ Native Vulkan Pipeline │      │ gpu.shader.front.spv -> IR -> Validate │
      │ (raw SPIR-V bytecode)  │      │ -> back.{wgsl, msl, hlsl, glsl}        │
      └────────────────────────┘      └────────────────────────────────────────┘
```

### Key Design Decisions

1. **Use Zig's real SPIR-V backend — do not build a second Zig frontend.**
   Shaders are authored in real Zig (`std.spirv`, `@SpirvType`, `@extern`, native calling conventions) and compiled directly to SPIR-V 1.5 bytecode by Zig 0.17.1 (`-fno-llvm -fno-lld`).
2. **Build-generated embedded shader modules over cross-target CPU function pointers.**
   GPU calling conventions (`.spirv_kernel`, `.spirv_vertex`, `.spirv_fragment`), `@SpirvType`, and GPU `addrspace(...)` semantics only exist when targeting `spirv32-vulkan`. Exposing `addZigShader` and `addZigShaderImport` in `build.zig` gives full Zig typechecking, comptime metaprogramming, shared `extern struct` headers, deterministic build caching, and zero runtime compiler overhead without promising impossible cross-target CPU function pointers.
3. **Host-vs-SPIR-V ABI verification closes the loop.**
   Even with a shared `extern struct`, layout mismatches can sneak in via target vector alignment or struct padding. `gpu.spirv` reflects `OpMemberDecorate Offset`, block size, and `ArrayStride`, and exposes:
   - `ComputeInterface.checkHostUniformAbi(HostStruct, set, binding)`
   - `ComputeInterface.checkHostStorageAbi(HostElem, set, binding)`
   - `gpu.spirv.checkModuleUniformAbi(HostStruct, &mod_reflection, set, binding)`
   - `gpu.spirv.checkModuleStorageAbi(HostElem, &mod_reflection, set, binding)`
4. **Fast Vulkan submission stays completely separate from portable translation.**
   Vulkan receives the Zig-emitted SPIR-V directly without round-tripping through `gpu.shader.ir`. Portable translation (`gpu.shader.front.spv` -> `back.{wgsl, msl, hlsl, glsl}`) lives on a separate opt-in path for non-Vulkan targets or inspection.

---

## Quick Start (`build.zig` + Shared ABI + Host Execution)

### 1. Define Shared CPU/GPU Types (`shared.zig`)

Use `gpu_abi` (`src/shader/abi.zig`, also exported on the host as `gpu.shader_abi`) so 4-wide vectors lower to `@Vector(4, f32)` on SPIR-V (`OpTypeVector`) and `[4]f32` on CPU (`extern struct` compatible):

```zig
const builtin = @import("builtin");
const abi = if (builtin.cpu.arch == .spirv32 or builtin.cpu.arch == .spirv64)
    @import("gpu_abi")
else
    @import("gpu").shader_abi;

pub const AffineParams = extern struct {
    mul: u32,
    add: u32,
    _pad0: u32 = 0,
    _pad1: u32 = 0,
};

pub const QuadUniforms = extern struct {
    rect: abi.Vec4 align(16),
    inside_color: abi.Vec4 align(16),
    outside_color: abi.Vec4 align(16),
};
```

### 2. Author a Compute or Render Shader in Zig

Compute (`examples/zig_shaders/math.zig`):

```zig
const std = @import("std");

const OutBuf = extern struct {
    data: [1024]u32,
};

const out_buf = @extern(*addrspace(.storage_buffer) OutBuf, .{
    .name = "out_buf",
    .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
});

export fn main() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
    const i = std.spirv.global_invocation_id[0];
    if (i < 1024) {
        out_buf.data[i] = i *% i +% 7;
    }
}
```

Single-file Vertex + Fragment pair (`examples/zig_shaders/quad.zig`):
Pass `.stage = "vertex"` and `.stage = "fragment"` to `addZigShaderImport`; the helper injects `@import("shader_stage").stage` so one source file can export `vs_main` (`callconv(.spirv_vertex)`) and `fs_main` (`callconv(.{ .spirv_fragment = .{} })`) while sharing varying definitions and `shared.QuadUniforms`.

### 3. Compile & Embed in `build.zig`

```zig
const gpu_build = @import("gpu"); // or local build.zig helpers

gpu_build.addZigShaderImport(b, host_mod, "zig_math_spv", .{
    .name = "zig-math-comp",
    .root_source_file = b.path("examples/zig_shaders/math.zig"),
    .optimize = optimize,
    .imports = &.{.{ .name = "gpu_abi", .module = gpu_abi_mod }},
});
```

### 4. Reflect, Verify ABI, and Dispatch Directly on Vulkan

```zig
const zig_math_spv align(4) = @embedFile("zig_math_spv").*;

var shd = try dev.createComputeShaderFromSpirv(alloc, &zig_math_spv, .{ .label = "zig-math" }, &diag);
defer shd.deinit(dev);

// Enforces resource kind, exact byte size, every member byte offset, and storage ArrayStride.
try shd.interface.checkHostStorageAbi(u32, 1, 0);
```

Run the full live Vulkan verification suite:

```bash
zig build test-zig-shaders
zig build test-zig-shaders -Doptimize=ReleaseFast -Dgpu-debug=true
```

---

## Verified Live Vulkan Results (`AMD Radeon Graphics (RADV RENOIR)`)

`examples/zig_shaders.zig` verifies four stages end-to-end on real Vulkan hardware:

1. **Compute parity (`examples/zig_shaders/math.zig`)**: Compiles to `672 B` SPIR-V, reflects `entry="main"`, `wg=(64,1,1)`, `(set=1, binding=0)` storage buffer with `ArrayStride 4`, passes positive/negative `checkHostStorageAbi`, executes directly on Vulkan with zero IR round-trip, and matches both `compare/math.spv` (`math.comp`) and CPU oracle `i*i+7` across all `1,024/1,024` outputs.
2. **Shared CPU/GPU `extern struct` ABI (`examples/zig_shaders/affine_shared.zig`)**: Compiles to `976 B` SPIR-V, passes positive `checkHostUniformAbi(shared.AffineParams, 0, 0)` and negative `SizeMismatch` / `MemberCountMismatch` checks, and matches `i * 13 + 42` across `1,024/1,024` GPU outputs.
3. **Vertex + Fragment pixel test (`examples/zig_shaders/quad.zig`)**: Compiles to `vs=1,100 B`, `fs=3,884 B` SPIR-V, verifies `vs_main`/`fs_main` reflection and `checkModuleUniformAbi(shared.QuadUniforms, &fs_refl, 0, 0)` (48 bytes, offsets `[0, 16, 32]`), renders a `32x32` RGBA8 target on Vulkan, and verifies all `1,024/1,024` pixels (`256` interior, `768` exterior, exact half-open rectangle edges).
4. **Separate portable translation path**: Lifts Zig-compiled `math.zig` SPIR-V through `gpu.shader.front.spv`, validates the portable IR, and emits WGSL (`299 B`), MSL (`264 B`), HLSL (`227 B`), and GLSL (`265 B`).

---

## Verified Zig 0.17.1 SPIR-V Capabilities

Every item below was empirically compiled with `zig 0.17.1` (`-target spirv32-vulkan-none -mcpu vulkan_v1_2 -fno-llvm -fno-lld`) and disassembled/inspected:

| Feature | Zig 0.17.1 Syntax | Verified SPIR-V Output |
|---|---|---|
| Compute / Vertex / Fragment / Task / Mesh stages | `callconv(.{ .spirv_kernel = .{ .x, .y, .z } })`, `.spirv_vertex`, `.{ .spirv_fragment = .{} }` | `OpEntryPoint`, `OpExecutionMode LocalSize` / `OriginUpperLeft` |
| Uniform buffer | `@extern(*addrspace(.uniform) const T, .{ .decoration = .{ .descriptor = .{ .set, .binding } } })` | `OpVariable ... Uniform`, `Block`, `Offset` |
| Read-write storage buffer | `@extern(*addrspace(.storage_buffer) T, ...)` | `OpVariable ... StorageBuffer`, `Block`, `ArrayStride` |
| Read-only storage buffer | `@extern(*addrspace(.storage_buffer) const T, ...)` | Emits `OpDecorate %var NonWritable` automatically |
| Unbounded storage buffer | `@SpirvType(.{ .runtime_array = u32 })` | `OpTypeRuntimeArray`, `ArrayStride 4` |
| Push constants | `@extern(*addrspace(.push_constant) const PC, .{ .name = "pc" })` | `OpVariable ... PushConstant` (storage class 9), `Block`, `Offset` |
| Workgroup barrier | `std.spirv.workgroupBarrier()` | `OpControlBarrier` (Workgroup, Workgroup, AcquireRelease\|WorkgroupMemory) |
| Workgroup shared memory | `@extern(*addrspace(.shared) [64]u32, .{ .name = "tile" })` | `OpVariable ... Workgroup` (storage class 4) |
| Combined sampled image | `@extern(*addrspace(.constant) const @SpirvType(.{ .sampled_image = Img }), ...)` + `std.spirv.imageSampleImplicitLod` | `OpVariable ... UniformConstant`, `OpTypeSampledImage`, `OpImageSampleImplicitLod` |
| Storage image | `@extern(*addrspace(.constant) @SpirvType(.{ .image = .{ .usage = .{ .storage = f32 }, .format = .rgba8unorm, .access = .write_only, ... } }), ...)` + `std.spirv.imageWrite` | `OpDecorate %var NonReadable`, `OpTypeImage ... Rgba8`, `OpImageWrite` |
| Separate texture + sampler | `*addrspace(.constant) const Image2D` + `*addrspace(.constant) const @SpirvType(.sampler)` + inline `asm` `OpSampledImage` | Matches WebGPU/`gpu.ShaderDesc` separate texture/sampler binding model |
| Specialization constants | `std.spirv.specConst(T, default, spec_id)` | `OpSpecConstant` + `OpDecorate SpecId` |

---

## Verified Zig 0.17.1 SPIR-V Limitations & Minimal Reproducers

All limitations below were verified against Zig `0.17.1` on Linux x86_64.

### 1. `extern struct` Rejects `@Vector` on CPU Targets (but Requires It for std140 on SPIR-V)

**Reproducer (host CPU target):**
```zig
pub const Bad = extern struct { v: @Vector(4, f32) };
export fn f(x: *const Bad) f32 { return x.v[0]; }
```
**Observed compiler error (`zig build-obj` on `x86_64-linux`):**
```
error: extern structs cannot contain fields of type '@Vector(4, f32)'
note: vectors have no guaranteed in-memory representation
```
Conversely, using `[4]f32` in a uniform block on `spirv32-vulkan` compiles, but Zig emits `OpTypeArray %f32 4` with `OpDecorate ArrayStride 4` (violating strict std140's 16-byte array element stride and inflating `quad.zig`'s fragment shader from `3,884 B` to `4,964 B` due to scalar unpack code).

**Workaround:** Use `gpu.shader_abi.Vec4` (`src/shader/abi.zig`), which resolves to `@Vector(4, f32)` on `spirv32`/`spirv64` and `[4]f32` on CPU, paired with `align(16)` on `extern struct` fields and validated at runtime/test time via `checkHostUniformAbi` / `checkModuleUniformAbi`.

### 2. Zig 0.17.1 `OpLoad` / `OpStore` `Aligned` Operand Breaks Upstream Naga 31.0.0

**Observed bytecode emitted by Zig 0.17.1 (every shader):**
```
OpLoad  %u32 %14 %12 Aligned 4    ; 6 words (legal SPIR-V 1.5)
OpStore %27  %31     Aligned 4    ; 5 words (legal SPIR-V 1.5)
```
**Observed upstream `naga-cli` 31.0.0 error on every Zig-compiled `.spv`:**
```
error: invalid operand count 6 for Load
```
Native Vulkan drivers (Mesa RADV), `gpu.spirv`, and `gpu.shader.front.spv` handle 6-word `OpLoad` and 5-word `OpStore` cleanly.

**Architectural implication:** Any pipeline that pipes Zig-compiled SPIR-V through upstream Naga 31.0.0 fails immediately. Keeping Vulkan on the direct SPIR-V path AND maintaining our pure-Zig `gpu.shader.front.spv` frontend for portable WGSL/MSL/HLSL/GLSL emission avoids this failure entirely.

### 3. Workgroup Shared Memory Global-Variable Diagnostic Catch-22

**Reproducer A (`var` global):**
```zig
var tile: [64]u32 addrspace(.shared) = undefined;
```
**Observed compiler error:**
```
error: SPIR-V target does not support global variables
note: consider using 'threadlocal'
```
**Reproducer B (following the compiler's own note with `threadlocal`):**
```zig
threadlocal var tile: [64]u32 addrspace(.shared) = undefined;
```
**Observed compiler error:**
```
error: threadlocal variables with address space 'shared' are not supported on vulkan
```
**Workaround:** Declare workgroup shared memory via `@extern`:
```zig
const tile = @extern(*addrspace(.shared) [64]u32, .{ .name = "tile" });
```
Verified to compile cleanly (`1,436 B`) and emit `OpVariable %ptr %tile Workgroup`.

### 4. Target CPU Model Limited to `vulkan_v1_2` (SPIR-V 1.5)

In `/lib/std/Target/spirv.zig` of Zig 0.17.1, `std.Target.spirv.cpu` only provides `generic`, `opencl_v2`, and `vulkan_v1_2` (which enables SPIR-V 1.5). There is no `vulkan_v1_3` or `vulkan_v1_4` CPU model yet; `addZigShader` pins `vulkan_v1_2` accordingly.

### 5. `std.spirv` Built-In, Image, and Decoration Gaps

Verified directly from Zig 0.17.1's `lib/std/spirv.zig` and `lib/std/lang.zig`:
- **Built-ins commented out as `TODO`**: `front_facing` and `sample_mask` are not exposed in `std.spirv`.
- **Image intrinsics**: `std.spirv` provides only `imageSampleImplicitLod`, `imageQuerySize`, and `imageWrite`. Combining separate `Image` + `Sampler` descriptors (`OpSampledImage`), explicit LOD sampling, texel fetch, gather, derivatives (`dFdx`/`dFdy`), fragment discard/demote, atomics, and subgroup operations require inline SPIR-V `asm`.
- **`@SpirvType(.{ .image = ... })` coverage**: Supports 4 dimensionalities (`1d`, `2d`, `3d`, `cube`; no `buffer` or `subpass_data`) and 14 `Format` values (`unknown`, `rgba32{f,i,u}`, `rgba16{f,i,u}`, `rgba8{unorm,snorm,i,u}`, `r32{f,i,u}`; no `rg*`, `r8`, `r16`, `rgb10a2`, `rg11b10f`).
- **`ExternOptions.Decoration`**: Only supports `.location`, `.flat`, and `.descriptor = .{ .set, .binding }`. No `.component`, `.noperspective`, `.input_attachment_index`, or explicit `.non_writable` (use `const` pointer qualification instead, which emits `NonWritable`).
- **AddressSpace naming**: SPIR-V `UniformConstant` is `addrspace(.constant)` in Zig (there is no `.uniform_constant` enum member).

### 6. `front.spv` Lifting of Complex Zig Control Flow

Zig 0.17.1's SPIR-V backend emits verbose CFG blocks (e.g., `OpCopyLogical`, `OpPhi`, `OpSelect`, and local `Function`-class scratch variables) for multi-condition branches in fragment shaders such as `quad.zig` (`3,884 B`). Direct Vulkan execution and `gpu.spirv.reflect` handle these modules cleanly, while lifting arbitrary complex Zig fragment CFG through `gpu.shader.front.spv` for cross-backend translation is currently proven on structured compute kernels (`math.zig`) and remains tracked for expansion alongside the Naga corpus work.

---

## Equivalence-Gated Migration Plan for `zer0` Renderer Shaders

> **Scope note:** Parent `/home/addo/dev/stupid/zer0` is strictly read-only in this standalone `ports/gpu` task. The plan below documents how `zer0/src/renderer/shaders.zig` (currently 1,355 lines of hand-assembled `ModuleBuilder` SSA instructions across 8 shaders) can be migrated safely to native Zig shaders once `ports/gpu` is integrated.

### Inventory of Hand-Built Shaders in `zer0/src/renderer/shaders.zig`

| Shader | Stage | Resources | Migration Phase |
|---|---|---|---|
| `buildUiQuadVert` | Vertex | `set=0, binding=0` UBO (`FrameUniforms`), `loc 0..4` vertex inputs | Phase 1 (pure math + UBO) |
| `fullscreenVert` | Vertex | `std.spirv.vertex_index` | Phase 1 (pure math) |
| `solidColorFrag` | Fragment | `set=0, binding=0` UBO + clip UBO | Phase 1 (pure math + UBO) |
| `gradientFrag` | Fragment | `set=0, binding=0` UBO + clip UBO | Phase 1 (pure math + UBO) |
| `roundedRectFrag` | Fragment | `set=0, binding=0` UBO + clip UBO (analytic SDF + AA) | Phase 1 (pure math + UBO) |
| `foilFrag` | Fragment | `FoilParams` (48 B, align 16) UBO + clip UBO | Phase 1 (shared `extern struct` + `checkModuleUniformAbi`) |
| `texturedQuadFrag` | Fragment | `set=1` separate 2D texture + sampler, tint UBO | Phase 2 (shared inline-asm `sample2D` helper) |
| `blurFrag` | Fragment | `set=1` separate 2D texture + sampler, separable Gaussian UBO | Phase 2 (shared inline-asm `sample2D` helper) |

### Migration Gate Criteria (Required Before Retiring Hand-Built `ModuleBuilder` Bodies)

1. **Compile-time ABI lock**: Share every uniform struct (`FrameUniforms`, `ClipUniforms`, `FoilParams`, `BlurParams`) via `gpu_abi` and assert `gpu.spirv.checkModuleUniformAbi` in tests.
2. **Reflection equivalence**: Assert reflected `(set, binding)`, storage class, stage IO locations, and uniform sizes match the existing `ModuleBuilder` shaders.
3. **Live Vulkan pixel equivalence**: Render both the legacy `ModuleBuilder` SPIR-V and the native Zig `spirv32-vulkan` SPIR-V side-by-side on identical scenes (including edge AA, clip rects, gradients, foil material, and blur kernels) and verify exact/1-LSB pixel match across all existing `zer0` Vulkan regression checks (`30/30` checks) before removing the old builders.
4. **Retain `gpu.spirv.module`**: Keep programmatic SPIR-V emission in `ports/gpu` for synthetic reflection tests, `gpu.shader.back.spv`, and dynamic codegen use cases.
