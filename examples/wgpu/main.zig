//! Unified CLI runner for all 39 recreated `wgpu` examples (4 standalone + 35 feature
//! examples), compiled with first-class native Zig `spirv32-vulkan` shaders and verified
//! end-to-end on live Vulkan hardware.
//!
//! Usage:
//!   zig build run-example -- list
//!   zig build run-example -- <example_name> [--save <dir>]
//!   zig build run-example -- all [--save <dir>]
//!   zig build run-examples
const std = @import("std");
const gpu = @import("gpu");
const fw = @import("framework.zig");
const comp = @import("examples_compute.zig");
const gfx = @import("examples_graphics.zig");
const e3d = @import("examples_3d.zig");
const ray = @import("examples_ray_mesh.zig");

const ExampleSpec = struct {
    name: []const u8,
    category: []const u8,
    run: *const fn (*fw.ExampleContext) anyerror!void,
};

const examples = [_]ExampleSpec{
    // Standalone examples (4)
    .{ .name = "01_hello_compute", .category = "standalone", .run = comp.run01HelloCompute },
    .{ .name = "02_hello_window", .category = "standalone", .run = gfx.run02HelloWindow },
    .{ .name = "03_hdr_surface", .category = "standalone", .run = gfx.run03HdrSurface },
    .{ .name = "custom_backend", .category = "standalone", .run = gfx.runCustomBackend },
    // Feature examples (35) — exact parity with wgpu/examples/features/src/main.rs
    .{ .name = "big_compute_buffers", .category = "compute", .run = comp.runBigComputeBuffers },
    .{ .name = "boids", .category = "combined", .run = e3d.runBoids },
    .{ .name = "bunnymark", .category = "graphics", .run = e3d.runBunnymark },
    .{ .name = "conservative_raster", .category = "graphics", .run = gfx.runConservativeRaster },
    .{ .name = "cooperative_matrix", .category = "compute", .run = comp.runCooperativeMatrix },
    .{ .name = "cube", .category = "graphics", .run = e3d.runCube },
    .{ .name = "error_scope", .category = "core", .run = gfx.runErrorScope },
    .{ .name = "hello_synchronization", .category = "compute", .run = comp.runHelloSynchronization },
    .{ .name = "hello_triangle", .category = "graphics", .run = gfx.runHelloTriangle },
    .{ .name = "hello_windows", .category = "graphics", .run = gfx.runHelloWindows },
    .{ .name = "hello_workgroups", .category = "compute", .run = comp.runHelloWorkgroups },
    .{ .name = "mesh_shader", .category = "experimental", .run = ray.runMeshShader },
    .{ .name = "mipmap", .category = "graphics", .run = e3d.runMipmap },
    .{ .name = "msaa_line", .category = "graphics", .run = gfx.runMsaaLine },
    .{ .name = "multiple_render_targets", .category = "graphics", .run = gfx.runMultipleRenderTargets },
    .{ .name = "multiview", .category = "graphics", .run = e3d.runMultiview },
    .{ .name = "ray_aabb_compute", .category = "raytracing", .run = ray.runRayAabbCompute },
    .{ .name = "ray_cube_compute", .category = "raytracing", .run = ray.runRayCubeCompute },
    .{ .name = "ray_cube_fragment", .category = "raytracing", .run = ray.runRayCubeFragment },
    .{ .name = "ray_cube_normals", .category = "raytracing", .run = ray.runRayCubeNormals },
    .{ .name = "ray_scene", .category = "raytracing", .run = ray.runRayScene },
    .{ .name = "ray_shadows", .category = "raytracing", .run = ray.runRayShadows },
    .{ .name = "ray_traced_triangle", .category = "raytracing", .run = ray.runRayTracedTriangle },
    .{ .name = "render_to_texture", .category = "graphics", .run = gfx.runRenderToTexture },
    .{ .name = "render_with_compute", .category = "combined", .run = comp.runRenderWithCompute },
    .{ .name = "repeated_compute", .category = "compute", .run = comp.runRepeatedCompute },
    .{ .name = "shadow", .category = "graphics", .run = e3d.runShadow },
    .{ .name = "skybox", .category = "graphics", .run = e3d.runSkybox },
    .{ .name = "srgb_blend", .category = "graphics", .run = gfx.runSrgbBlend },
    .{ .name = "stencil_triangles", .category = "graphics", .run = gfx.runStencilTriangles },
    .{ .name = "storage_texture", .category = "compute", .run = comp.runStorageTexture },
    .{ .name = "texture_arrays", .category = "graphics", .run = e3d.runTextureArrays },
    .{ .name = "timestamp_queries", .category = "compute", .run = comp.runTimestampQueries },
    .{ .name = "uniform_values", .category = "graphics", .run = gfx.runUniformValues },
    .{ .name = "water", .category = "graphics", .run = e3d.runWater },
};

comptime {
    if (examples.len != 39) @compileError("expected all 39 wgpu examples");
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_it.deinit();
    _ = args_it.next(); // program name

    var target_name: []const u8 = "all";
    var save_dir: ?[]const u8 = null;
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--save")) {
            save_dir = args_it.next() orelse return error.MissingSaveDir;
        } else {
            target_name = arg;
        }
    }

    if (std.mem.eql(u8, target_name, "list")) {
        std.debug.print("Available wgpu examples ({d} total):\n", .{examples.len});
        for (examples, 1..) |ex, idx| {
            std.debug.print("  {d:2}. {s:<26} [{s}]\n", .{ idx, ex.name, ex.category });
        }
        return;
    }

    var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-wgpu-examples" });
    defer inst.deinit();
    const adapter = try inst.requestAdapter(.{ .power_preference = .high_performance });
    var owned = try adapter.requestDevice(alloc, .{
        .label = "gpu-wgpu-examples",
        .required_features = .{ .timestamp_query = adapter.features().timestamp_query },
        .validation = .report,
    }, null);
    defer owned.deinit();

    var ctx: fw.ExampleContext = .{
        .alloc = alloc,
        .inst = inst,
        .adapter = adapter,
        .owned = owned,
        .dev = &owned.device,
        .save_dir = save_dir,
    };

    const run_all = std.mem.eql(u8, target_name, "all");
    std.debug.print("Running wgpu example suite on {s} ({d} adapters discovered)\n", .{
        adapter.getInfo().nameSlice(),
        inst.enumerateAdapters().len,
    });

    var ran: usize = 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    for (examples) |ex| {
        if (!run_all and !std.mem.eql(u8, ex.name, target_name)) continue;
        const t0 = std.Io.Clock.awake.now(io);
        ex.run(&ctx) catch |err| {
            std.debug.print("FAIL [{s}] ({s}): {t}\n", .{ ex.name, ex.category, err });
            return err;
        };
        const t1 = std.Io.Clock.awake.now(io);
        const us: f64 = @as(f64, @floatFromInt(t0.durationTo(t1).nanoseconds)) / 1_000.0;
        ran += 1;
        std.debug.print("PASS [{d:2}/{d:2}] {s:<26} ({s:<12}) {d:.1} us\n", .{
            ran,
            if (run_all) examples.len else @as(usize, 1),
            ex.name,
            ex.category,
            us,
        });
    }

    if (ran == 0) {
        std.debug.print("Unknown example '{s}'. Run with `list` to view all {d} examples.\n", .{ target_name, examples.len });
        return error.UnknownExample;
    }
    std.debug.print("ALL {d}/{d} WGPU EXAMPLES PASSED ON LIVE VULKAN.\n", .{ ran, if (run_all) examples.len else ran });
}
