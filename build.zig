const std = @import("std");

pub const ZigShaderOptions = struct {
    name: []const u8,
    root_source_file: std.Build.LazyPath,
    optimize: std.builtin.Optimize = .fast,
    strip: bool = true,
    /// Optional stage string exposed via `@import("shader_stage").stage` for
    /// multi-stage single-file Zig shader modules (e.g. `"vertex"` / `"fragment"`).
    stage: ?[]const u8 = null,
    imports: []const std.Build.Module.Import = &.{},
};

/// Compiles a native Zig shader source file directly to SPIR-V bytecode using
/// Zig's built-in `spirv32-vulkan` compiler backend (no external shader compiler
/// and no second Zig frontend). Returns the emitted `.spv` `LazyPath`.
pub fn addZigShader(b: *std.Build, options: ZigShaderOptions) std.Build.LazyPath {
    const spv_target = b.resolveTargetQuery(.{
        .cpu_arch = .spirv32,
        .os_tag = .vulkan,
        .abi = .none,
        .ofmt = .spirv,
        .cpu_model = .{ .explicit = &std.Target.spirv.cpu.vulkan_v1_2 },
    });
    const spv_opt: std.builtin.Optimize = if (options.optimize == .debug) .fast else options.optimize;
    const shader_mod = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = spv_target,
        .optimize = spv_opt,
        .strip = options.strip,
        .imports = options.imports,
    });
    if (options.stage) |stage_name| {
        const stage_opts = b.addOptions();
        stage_opts.addOption([]const u8, "stage", stage_name);
        shader_mod.addOptions("shader_stage", stage_opts);
    }
    const obj = b.addObject(.{
        .name = options.name,
        .root_module = shader_mod,
        .use_llvm = false,
        .use_lld = false,
    });
    return obj.getEmittedBin();
}

/// Compiles a native Zig shader to SPIR-V and registers it as an anonymous
/// `@embedFile(import_name)` artifact on `host_mod`.
pub fn addZigShaderImport(
    b: *std.Build,
    host_mod: *std.Build.Module,
    import_name: []const u8,
    options: ZigShaderOptions,
) void {
    const spv = addZigShader(b, options);
    host_mod.addAnonymousImport(import_name, .{ .root_source_file = spv });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.addModule("gpu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const gpu_abi_mod = b.addModule("gpu_abi", .{
        .root_source_file = b.path("src/shader/abi.zig"),
    });
    const opts = b.addOptions();
    opts.addOption(?bool, "debug", b.option(bool, "gpu-debug", "Enable GPU validation"));
    opts.addOption(bool, "validate_non_fatal", false);
    mod.addOptions("build_options", opts);
    mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("src/shader/spirv/fixtures/math.spv") });
    const tests = b.addTest(.{ .root_module = mod });
    b.step("test", "Test device and resource lifetimes").dependOn(&b.addRunArtifact(tests).step);
    b.step("check", "Compile the GPU tests").dependOn(&tests.step);
    const lib_obj = b.addObject(.{ .name = "gpu-obj", .root_module = mod });
    b.step("check-lib", "Compile the GPU library object (for freestanding/cross targets)").dependOn(&lib_obj.step);

    const compute = b.addExecutable(.{ .name = "gpu-compute", .root_module = b.createModule(.{
        .root_source_file = b.path("compare/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    }) });
    b.installArtifact(compute);
    b.step("test-vulkan", "Dispatch and verify a headless compute workload").dependOn(&b.addRunArtifact(compute).step);

    const reflect_mod = b.createModule(.{
        .root_source_file = b.path("examples/compute_reflect.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    reflect_mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("compare/math.spv") });
    reflect_mod.addAnonymousImport("affine3d_spv", .{ .root_source_file = b.path("src/shader/spirv/fixtures/affine3d.spv") });
    const reflect_exe = b.addExecutable(.{ .name = "gpu-compute-reflect", .root_module = reflect_mod });
    b.installArtifact(reflect_exe);
    b.step("test-reflect", "Verify SPIR-V reflection and derived compute execution on Vulkan").dependOn(&b.addRunArtifact(reflect_exe).step);

    const shader_cli = b.addExecutable(.{ .name = "gpu-shader", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/shader_cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    }) });
    b.installArtifact(shader_cli);
    b.step("shader-cli", "Build offline pure-Zig shader compiler/validator/reflector CLI").dependOn(&b.addInstallArtifact(shader_cli, .{}).step);

    const inst_mod = b.createModule(.{
        .root_source_file = b.path("examples/instance_encoder.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    inst_mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("compare/math.spv") });
    const inst_exe = b.addExecutable(.{ .name = "gpu-instance-encoder", .root_module = inst_mod });
    b.installArtifact(inst_exe);
    b.step("test-instance", "Verify owned Instance/Adapter negotiation and threaded CommandEncoder execution on Vulkan").dependOn(&b.addRunArtifact(inst_exe).step);

    const feat_mod = b.createModule(.{
        .root_source_file = b.path("examples/gpu_features_e2e.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    feat_mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("compare/math.spv") });
    const feat_exe = b.addExecutable(.{ .name = "gpu-features-e2e", .root_module = feat_mod });
    b.installArtifact(feat_exe);
    b.step("test-features", "Verify indirect dispatch, timestamp/occlusion queries, copies/clears, dynamic state, and mixed compute->render on Vulkan").dependOn(&b.addRunArtifact(feat_exe).step);

    const showcase_exe = b.addExecutable(.{ .name = "gpu-showcase", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/showcase.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    }) });
    b.installArtifact(showcase_exe);
    b.step("test-showcase", "Run animated upload + compute + render + readback showcase on Vulkan").dependOn(&b.addRunArtifact(showcase_exe).step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("compare/bench_gpu.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    bench_mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("compare/math.spv") });
    const bench_exe = b.addExecutable(.{ .name = "gpu-bench", .root_module = bench_mod });
    b.installArtifact(bench_exe);
    b.step("bench", "Build the comprehensive GPU benchmark binary").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);

    // First-class native Zig shaders compiled directly by Zig 0.17.1's spirv32-vulkan backend.
    const zig_shaders_mod = b.createModule(.{
        .root_source_file = b.path("examples/zig_shaders.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    zig_shaders_mod.addAnonymousImport("compare_math_spv", .{ .root_source_file = b.path("compare/math.spv") });
    addZigShaderImport(b, zig_shaders_mod, "zig_math_spv", .{
        .name = "zig-math-comp",
        .root_source_file = b.path("examples/zig_shaders/math.zig"),
        .optimize = optimize,
    });
    addZigShaderImport(b, zig_shaders_mod, "zig_affine_spv", .{
        .name = "zig-affine-comp",
        .root_source_file = b.path("examples/zig_shaders/affine_shared.zig"),
        .optimize = optimize,
        .imports = &.{.{ .name = "gpu_abi", .module = gpu_abi_mod }},
    });
    addZigShaderImport(b, zig_shaders_mod, "zig_quad_vs_spv", .{
        .name = "zig-quad-vert",
        .root_source_file = b.path("examples/zig_shaders/quad.zig"),
        .optimize = optimize,
        .stage = "vertex",
        .imports = &.{.{ .name = "gpu_abi", .module = gpu_abi_mod }},
    });
    addZigShaderImport(b, zig_shaders_mod, "zig_quad_fs_spv", .{
        .name = "zig-quad-frag",
        .root_source_file = b.path("examples/zig_shaders/quad.zig"),
        .optimize = optimize,
        .stage = "fragment",
        .imports = &.{.{ .name = "gpu_abi", .module = gpu_abi_mod }},
    });
    const zig_shaders_exe = b.addExecutable(.{ .name = "gpu-zig-shaders", .root_module = zig_shaders_mod });
    b.installArtifact(zig_shaders_exe);
    b.step("test-zig-shaders", "Compile native Zig compute/vertex/fragment shaders to SPIR-V and verify on Vulkan").dependOn(&b.addRunArtifact(zig_shaders_exe).step);

    // All 39 recreated wgpu examples (4 standalone + 35 feature examples) powered by native Zig SPIR-V shaders.
    const wgpu_ex_mod = b.createModule(.{
        .root_source_file = b.path("examples/wgpu/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "gpu", .module = mod }},
    });
    const wgpu_shader_specs = [_]struct { import_name: []const u8, file: []const u8, stage: []const u8 }{
        .{ .import_name = "spv_collatz", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "collatz" },
        .{ .import_name = "spv_workgroups", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "workgroups" },
        .{ .import_name = "spv_sync", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "sync" },
        .{ .import_name = "spv_big_buffers", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "big_buffers" },
        .{ .import_name = "spv_matmul16", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "matmul16" },
        .{ .import_name = "spv_boids_step", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "boids_step" },
        .{ .import_name = "spv_meshlet_gen", .file = "examples/wgpu/shaders/compute_basics.zig", .stage = "meshlet_gen" },
        .{ .import_name = "spv_mandelbrot_storage", .file = "examples/wgpu/shaders/compute_images.zig", .stage = "mandelbrot_storage" },
        .{ .import_name = "spv_procedural_compute", .file = "examples/wgpu/shaders/compute_images.zig", .stage = "procedural_compute" },
        .{ .import_name = "spv_ray_compute", .file = "examples/wgpu/shaders/compute_images.zig", .stage = "ray_compute" },
        .{ .import_name = "spv_color_vs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "color_vs" },
        .{ .import_name = "spv_color_fs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "color_fs" },
        .{ .import_name = "spv_mrt_fs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "mrt_fs" },
        .{ .import_name = "spv_fullscreen_vs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "fullscreen_vs" },
        .{ .import_name = "spv_mandelbrot_fs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "mandelbrot_fs" },
        .{ .import_name = "spv_ray_frag_fs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "ray_frag_fs" },
        .{ .import_name = "spv_boids_vs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "boids_vs" },
        .{ .import_name = "spv_boids_fs", .file = "examples/wgpu/shaders/render_basic.zig", .stage = "boids_fs" },
        .{ .import_name = "spv_mvp_tex_vs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "mvp_tex_vs" },
        .{ .import_name = "spv_mvp_tex_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "mvp_tex_fs" },
        .{ .import_name = "spv_tex_array_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "tex_array_fs" },
        .{ .import_name = "spv_skybox_vs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "skybox_vs" },
        .{ .import_name = "spv_skybox_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "skybox_fs" },
        .{ .import_name = "spv_shadow_depth_vs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "shadow_depth_vs" },
        .{ .import_name = "spv_shadow_depth_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "shadow_depth_fs" },
        .{ .import_name = "spv_shadow_lit_vs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "shadow_lit_vs" },
        .{ .import_name = "spv_shadow_lit_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "shadow_lit_fs" },
        .{ .import_name = "spv_water_vs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "water_vs" },
        .{ .import_name = "spv_water_fs", .file = "examples/wgpu/shaders/render_3d.zig", .stage = "water_fs" },
    };
    for (wgpu_shader_specs) |s| {
        addZigShaderImport(b, wgpu_ex_mod, s.import_name, .{
            .name = b.fmt("wgpu-ex-{s}", .{s.stage}),
            .root_source_file = b.path(s.file),
            .optimize = optimize,
            .stage = s.stage,
            .imports = &.{.{ .name = "gpu_abi", .module = gpu_abi_mod }},
        });
    }
    const wgpu_ex_exe = b.addExecutable(.{ .name = "gpu-examples", .root_module = wgpu_ex_mod });
    b.installArtifact(wgpu_ex_exe);
    const run_one = b.addRunArtifact(wgpu_ex_exe);
    run_one.addPassthruArgs();
    b.step("run-example", "Run one (or 'list' / 'all') recreated wgpu example on Vulkan").dependOn(&run_one.step);
    const run_all = b.addRunArtifact(wgpu_ex_exe);
    run_all.addArg("all");
    b.step("run-examples", "Run and verify all 39 recreated wgpu examples on live Vulkan").dependOn(&run_all.step);
}
