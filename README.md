# gpu

Portable pure-Zig 0.17.1 GPU library with first-class native Zig shaders (`spirv32-vulkan`), SPIR-V validation/reflection/Host-ABI checking, a pure-Zig portable shader compiler (`WGSL`/`GLSL`/`SPIR-V` -> `SPIR-V`/`WGSL`/`MSL`/`HLSL`/`GLSL`/`DOT`), owned `Instance`/`Adapter`/`Surface`/`ErrorScopeStack`, independent multi-threaded `CommandEncoder`/`Queue` recording, native Vulkan execution, and all 39 recreated `wgpu` examples.

Originally extracted from [zer0](https://github.com/Addonay/zer0) (deriving from ZUI and `sokol_gfx`; see [LICENSE](LICENSE) and [LICENSE-ZUI](LICENSE-ZUI)). Zero Rust or C runtime dependencies in the Zig library; `.ref/wgpu` (gitignored) is used only by optional local comparison benchmarks and coverage audits.

## Installation (`build.zig.zon`)

```sh
zig fetch --save git+https://github.com/Addonay/gpu.git#0.1.0
```

Then wire it into your `build.zig`:

```zig
const gpu_dep = b.dependency("gpu", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("gpu", gpu_dep.module("gpu"));
```

For Linux Vulkan dynamic loading, set `.link_libc = true` on the host executable.

## Quick Start

### Owned Instance, Adapter & CommandEncoder

```zig
const gpu = @import("gpu");

var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only });
defer inst.deinit();
const adapter = try inst.requestAdapter(.{ .power_preference = .high_performance });
var owned = try adapter.requestDevice(alloc, .{ .label = "app" }, null);
defer owned.deinit();

var enc = try owned.createCommandEncoder(alloc, "frame");
defer enc.deinit();
// ... beginComputePass / beginRenderPass ...
var cb = try enc.finish();
defer cb.deinit();
var batch = [_]*gpu.CommandBuffer{&cb};
_ = try owned.queue.submit(&batch);
owned.waitIdle();
```

### First-Class Native Zig Shaders (`spirv32-vulkan`)

Write shaders directly in Zig using `std.spirv`, `@SpirvType`, and shared `extern struct` headers with `gpu.shader_abi` / `gpu_abi`, compile them in `build.zig` via `addZigShaderImport`, reflect bindings & workgroup dimensions via `gpu.spirv`, verify exact Host-vs-SPIR-V struct sizes/offsets (`checkHostUniformAbi` / `checkModuleUniformAbi`), and submit directly to Vulkan with zero intermediate IR round-trip.

See [docs/zig_shaders.md](docs/zig_shaders.md) for the full guide, compiler capability matrix, and empirically verified Zig 0.17.1 SPIR-V notes.

## Recreated `wgpu` Examples (39/39)

All 39 examples from `wgpu` (4 standalone + 35 feature examples) are recreated in [examples/wgpu/](examples/wgpu/) using native Zig `spirv32-vulkan` shaders and verified live on Vulkan:

```sh
zig build run-example -- list
zig build run-example -- cube
zig build run-example -- shadow --save /tmp/gpu-shots
zig build run-examples
```

Included examples:
- **Standalone (4)**: `01_hello_compute`, `02_hello_window`, `03_hdr_surface`, `custom_backend`
- **Compute (9)**: `big_compute_buffers`, `cooperative_matrix`, `hello_synchronization`, `hello_workgroups`, `render_with_compute`, `repeated_compute`, `storage_texture`, `timestamp_queries` (plus `01_hello_compute`)
- **Graphics & Core (20)**: `bunnymark`, `conservative_raster`, `cube`, `error_scope`, `hello_triangle`, `hello_windows`, `mipmap`, `msaa_line`, `multiple_render_targets`, `multiview`, `render_to_texture`, `shadow`, `skybox`, `srgb_blend`, `stencil_triangles`, `texture_arrays`, `uniform_values`, `water` (plus `02_hello_window`, `03_hdr_surface`, `custom_backend`)
- **Combined (1)**: `boids`
- **Ray Tracing & Mesh Shaders (8)**: `mesh_shader`, `ray_aabb_compute`, `ray_cube_compute`, `ray_cube_fragment`, `ray_cube_normals`, `ray_scene`, `ray_shadows`, `ray_traced_triangle`

## Verification & Test Commands

```sh
zig build test                  # Unit tests + OOM leak sweep (49 tests)
zig build run-examples          # All 39 recreated wgpu examples on live Vulkan
zig build test-zig-shaders      # Native Zig compute/vertex/fragment + ABI suite
zig build test-reflect          # SPIR-V reflection & derived compute pipelines
zig build test-instance         # Multi-adapter negotiation & threaded encoders
zig build test-features         # Indirects, queries, copies/clears, occlusion
zig build test-showcase         # Animated multi-frame compute + render showcase
zig build test-vulkan           # Headless compute verification
zig build shader-cli            # Offline pure-Zig shader compiler/validator CLI
```

## Benchmarks vs. Reference `wgpu`

Reference checkout (optional, gitignored): `.ref/wgpu` at `a0c9d51b7b2e08407b077462542eecdcc1e4a934`.
On `AMD Radeon Graphics (RADV RENOIR)` (6 alternating pairs, see [docs/progress.md](docs/progress.md) and [compare/bench_results.json](compare/bench_results.json)):

| Workload | `gpu` (Zig) | `wgpu` (Rust) | Speedup |
|---|---:|---:|---:|
| Core 100-submit batch (`compare/run.py`) | `4.289 ms` | `5.028 ms` | **1.17×** |
| Startup | `69.0 ms` | `81.1 ms` | **1.18×** |
| Pipeline create | `6.17 µs` | `141.47 µs` | **22.93×** |
| CPU command record (1,000 ops) | `3.78 µs` | `537.49 µs` | **142.19×** |
| Parallel record (4×250 ops) | `214.35 µs` | `436.19 µs` | **2.03×** |
| Many small submissions (500) | `280.78 µs` | `2,254.43 µs` | **8.03×** |
| Large compute batch (64K) | `171.60 µs` | `218.87 µs` | **1.28×** |
| 4 KB synchronous readback | `85.13 µs` | `168.22 µs` | **1.98×** |
| 256×256 texture stream | `244.80 µs` | `278.18 µs` | **1.14×** |
| Stripped binary size | `1.11 MB` | `6.29 MB` | **5.69× smaller** |

## Source Layout

- `src/root.zig` — public GPU API (`Device`, handles, descriptors, passes, `spirv`, `shader`, `shader_abi`, `Instance`, `CommandEncoder`, `QuerySet`, `BindGroup`, `transfer`, `experimental`)
- `src/core/` — resource pools, capabilities, instance/adapter/surface, encoders, bind groups, transfers, queries, experimental feature gates, backend contracts
- `src/backends/` — native backend implementations (`vulkan`, `metal`, `d3d12`, `d3d11`, `gl`, `wgpu`, `dummy`)
- `src/platform/` — platform context & swapchain bootstrap (`vulkan`, `web`, Linux dynamic loader)
- `src/shader/` — native Zig `abi.zig`, `spirv/` (validator, reflector, layout & ABI checker, disassembler, builder), and portable `front/` + `back/` compiler
- `examples/wgpu/` — all 39 recreated `wgpu` examples
- `docs/` — [Zig shader guide](docs/zig_shaders.md), [coverage catalog](docs/coverage.md), [progress ledger](docs/progress.md), and [capability review](docs/parity.md)
