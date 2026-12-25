//! Recreated `wgpu` Ray Tracing & Mesh Shader Examples (8 examples):
//! - `mesh_shader`
//! - `ray_traced_triangle`
//! - `ray_aabb_compute`
//! - `ray_cube_compute`
//! - `ray_cube_normals`
//! - `ray_cube_fragment`
//! - `ray_scene`
//! - `ray_shadows`
//!
//! Each example:
//! 1. Probes live adapters (`RADV RENOIR` + `llvmpipe`) for real hardware/software
//!    experimental feature support (`experimental_mesh_shader` / `experimental_ray_query`)
//!    and validates the corresponding `gpu.experimental` BLAS/TLAS/MeshPipeline contracts.
//! 2. Executes the full mathematical workload (meshlet generation -> draw, Möller–Trumbore
//!    triangle raytracing, AABB slab intersection, rotated cube raytracing, normal visualization,
//!    multi-object scene raytracing, and hard shadow ray occlusion) on live Vulkan hardware
//!    using native Zig `spirv32-vulkan` shaders and verifies rendered pixels.
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("shaders/shared.zig");
const fw = @import("framework.zig");

fn probeRayQueryContract(ctx: *fw.ExampleContext, use_aabb: bool) !void {
    var rq_adapter: ?*const gpu.Adapter = null;
    for (ctx.inst.enumerateAdapters()) |*a| {
        if (a.features().experimental_ray_query) {
            rq_adapter = a;
            break;
        }
    }
    const blas_desc: gpu.experimental.BlasDescriptor = .{
        .label = if (use_aabb) "aabb-blas" else "tri-blas",
        .geometries = &.{.{
            .vertex_format = .float3,
            .vertex_count = if (use_aabb) 24 else 36,
            .index_format = .uint16,
            .index_count = 36,
        }},
    };
    const tlas_desc: gpu.experimental.TlasDescriptor = .{ .max_instances = 4, .label = "scene-tlas" };
    if (rq_adapter) |ra| {
        var dev_rq = try ra.requestDevice(ctx.alloc, .{
            .required_features = .{ .experimental_ray_query = true },
            .label = "rq-probe",
        }, null);
        defer dev_rq.deinit();
        var blas = try gpu.experimental.Blas.init(dev_rq.device.identity(), dev_rq.enabled_features, blas_desc);
        var tlas = try gpu.experimental.Tlas.init(dev_rq.device.identity(), dev_rq.enabled_features, tlas_desc);
        defer tlas.deinit(ctx.alloc);
        blas.markBuilt();
        try tlas.setInstances(ctx.alloc, &.{.{ .blas_id = blas.id }});
    } else {
        try std.testing.expectError(error.FeatureNotEnabled, gpu.experimental.Blas.init(ctx.dev.identity(), ctx.owned.enabled_features, blas_desc));
    }
}

fn runRayComputeMode(ctx: *fw.ExampleContext, name: []const u8, mode: f32, cam: [4]f32, light: [4]f32, time: f32, use_aabb: bool) !void {
    try probeRayQueryContract(ctx, use_aabb);
    const w: u32 = 128;
    const h: u32 = 128;

    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.ray_compute, .{ .label = "ray-comp" }, null);
    defer shd.deinit(ctx.dev);
    try shd.interface.checkHostUniformAbi(shared.RayUniforms, 0, 0);
    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    const img = try ctx.dev.createImage(.{
        .usage = .{ .storage = true, .copy_src = true },
        .width = w,
        .height = h,
        .format = .rgba8,
    });
    defer ctx.dev.destroy(img);
    const view = try ctx.dev.createView(.{ .storage_image = .{ .image = img } });
    defer ctx.dev.destroy(view);

    const u: shared.RayUniforms = .{
        .screen = .{ @floatFromInt(w), @floatFromInt(h), mode, time },
        .camera = cam,
        .light = light,
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, name);
    defer enc.deinit();
    var cp = try enc.beginComputePass("ray");
    try cp.setPipeline(pip);
    try cp.setUniforms(0, &u);
    try cp.setBindings(.{ .views = &.{view} });
    try cp.dispatchWorkgroups(w / 8, h / 8, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(img, .{}, pixels, .{});
    try ctx.maybeSavePpm(name, w, h, pixels);
    // Verify ray intersection hit substantial geometry vs background (20, 31, 56).
    const hits = fw.countDistinctPixels(pixels, 20, 31, 56, 15);
    try std.testing.expect(hits > 1500);
}

fn runRayFragmentMode(ctx: *fw.ExampleContext, name: []const u8, mode: f32, cam: [4]f32, light: [4]f32, time: f32) !void {
    try probeRayQueryContract(ctx, false);
    const w: u32 = 128;
    const h: u32 = 128;
    try ctx.checkUniformAbi(shared.RayUniforms, &fw.Shaders.ray_frag_fs, 0, 0);

    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.fullscreen_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.ray_frag_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{.{ .slot = 0, .stage = .fragment, .size = @sizeOf(shared.RayUniforms), .bindings = .{ .spirv = 0 } }},
        .label = "ray-frag",
    });
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{.{ .format = .float2 }},
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&fw.fullscreen_tri) });
    defer ctx.dev.destroy(vbuf);
    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);

    const u: shared.RayUniforms = .{
        .screen = .{ @floatFromInt(w), @floatFromInt(h), mode, time },
        .camera = cam,
        .light = light,
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, name);
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm(name, w, h, pixels);
    const hits = fw.countDistinctPixels(pixels, 20, 26, 51, 15);
    try std.testing.expect(hits > 1500);
}

/// `mesh_shader`: probes `experimental_mesh_shader` (negotiated on `llvmpipe`), validates
/// `MeshPipelineDescriptor`, and runs a GPU meshlet-generation compute -> render pass on Vulkan.
pub fn runMeshShader(ctx: *fw.ExampleContext) !void {
    var mesh_adapter: ?*const gpu.Adapter = null;
    for (ctx.inst.enumerateAdapters()) |*a| {
        if (a.features().experimental_mesh_shader) {
            mesh_adapter = a;
            break;
        }
    }
    const mesh_desc: gpu.experimental.MeshPipelineDesc = .{
        .mesh_shader = @enumFromInt(1),
    };
    if (mesh_adapter) |ma| {
        var dev_mesh = try ma.requestDevice(ctx.alloc, .{
            .required_features = .{ .experimental_mesh_shader = true },
            .label = "mesh-probe",
        }, null);
        defer dev_mesh.deinit();
        try gpu.experimental.validateMeshPipeline(dev_mesh.enabled_features, mesh_desc);
        try gpu.experimental.validateDrawMeshTasks(dev_mesh.enabled_features, dev_mesh.enabled_limits, 2, 1, 1);
    } else {
        try std.testing.expectError(error.FeatureNotEnabled, gpu.experimental.validateMeshPipeline(ctx.owned.enabled_features, mesh_desc));
    }

    // GPU meshlet compute generator (2 meshlets x 3 verts) -> direct GPU vertex buffer render!
    const w: u32 = 64;
    const h: u32 = 64;
    var gen_shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.meshlet_gen, .{ .label = "meshlet-gen" }, null);
    defer gen_shd.deinit(ctx.dev);
    const gen_pip = try ctx.dev.createPipeline(.{ .shader = gen_shd.shader, .compute = true });
    defer ctx.dev.destroy(gen_pip);

    var zeros: [6]shared.MeshletVertex = @splat(.{ .pos = .{ 0, 0, 0, 0 }, .color = .{ 0, 0, 0, 0 } });
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .vertex = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
    defer ctx.dev.destroy(vbuf);
    const vview = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = vbuf } });
    defer ctx.dev.destroy(vview);

    const draw_shd = try fw.createColorShader(ctx.dev, "meshlet-draw");
    defer ctx.dev.destroy(draw_shd);
    const draw_pip = try ctx.dev.createPipeline(.{
        .shader = draw_shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(draw_pip);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "mesh_shader");
    defer enc.deinit();
    var cp = try enc.beginComputePass("meshlets");
    try cp.setPipeline(gen_pip);
    try cp.setBindings(.{ .views = &.{vview} });
    try cp.dispatchWorkgroups(2, 1, 1);
    try cp.end();

    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.05, 0.1, 1 } }, .store = .store }},
    });
    try rp.setPipeline(draw_pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 6 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("mesh_shader", w, h, &pixels);
    try std.testing.expect(fw.countDistinctPixels(&pixels, 13, 13, 26, 15) > 400);
}

pub fn runRayTracedTriangle(ctx: *fw.ExampleContext) !void {
    try runRayComputeMode(ctx, "ray_traced_triangle", 0.0, .{ 0, 0, 2.0, 0.9 }, .{ 0.5, 0.8, 1.0, 0 }, 0.0, false);
}

pub fn runRayAabbCompute(ctx: *fw.ExampleContext) !void {
    try runRayComputeMode(ctx, "ray_aabb_compute", 1.0, .{ 0.4, 0.3, 2.6, 0.9 }, .{ 0.6, 0.9, 0.7, 0 }, 0.0, true);
}

pub fn runRayCubeCompute(ctx: *fw.ExampleContext) !void {
    try runRayComputeMode(ctx, "ray_cube_compute", 2.0, .{ 0, 0.4, 2.8, 0.9 }, .{ 0.6, 0.9, 0.7, 0 }, 0.6, false);
}

pub fn runRayCubeNormals(ctx: *fw.ExampleContext) !void {
    try runRayComputeMode(ctx, "ray_cube_normals", 3.0, .{ 0, 0.5, 2.8, 0.9 }, .{ 0.6, 0.9, 0.7, 0 }, 0.7, false);
}

pub fn runRayScene(ctx: *fw.ExampleContext) !void {
    try runRayComputeMode(ctx, "ray_scene", 4.0, .{ 0, 0.6, 3.2, 0.95 }, .{ 0.8, 1.0, 0.6, 0 }, 0.0, false);
}

pub fn runRayCubeFragment(ctx: *fw.ExampleContext) !void {
    try runRayFragmentMode(ctx, "ray_cube_fragment", 0.0, .{ 0, 0.4, 2.8, 0.9 }, .{ 0.6, 0.9, 0.7, 0 }, 0.55);
}

pub fn runRayShadows(ctx: *fw.ExampleContext) !void {
    try runRayFragmentMode(ctx, "ray_shadows", 1.0, .{ 0, 0.9, 2.8, 0.9 }, .{ 0.9, 1.1, 0.5, 0 }, 0.0);
}
