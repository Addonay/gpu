//! Recreated `wgpu` 3D, Textured, Multi-Pass & Combined Compute+Render Examples (9 examples):
//! - `cube`
//! - `bunnymark`
//! - `mipmap`
//! - `texture_arrays`
//! - `skybox`
//! - `shadow`
//! - `water`
//! - `multiview`
//! - `boids`
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("shaders/shared.zig");
const fw = @import("framework.zig");

const cube_verts = [_]fw.TexVert{
    // Front (+Z)
    .{ .pos = .{ -1, -1, 1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ 1, -1, 1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ 1, 1, 1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ -1, 1, 1, 1 }, .uv = .{ 0, 0 } },
    // Back (-Z)
    .{ .pos = .{ 1, -1, -1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ -1, -1, -1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ -1, 1, -1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ 1, 1, -1, 1 }, .uv = .{ 0, 0 } },
    // Top (+Y)
    .{ .pos = .{ -1, 1, 1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ 1, 1, 1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ 1, 1, -1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ -1, 1, -1, 1 }, .uv = .{ 0, 0 } },
    // Bottom (-Y)
    .{ .pos = .{ -1, -1, -1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ 1, -1, -1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ 1, -1, 1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ -1, -1, 1, 1 }, .uv = .{ 0, 0 } },
    // Right (+X)
    .{ .pos = .{ 1, -1, 1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ 1, -1, -1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ 1, 1, -1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ 1, 1, 1, 1 }, .uv = .{ 0, 0 } },
    // Left (-X)
    .{ .pos = .{ -1, -1, -1, 1 }, .uv = .{ 0, 1 } },
    .{ .pos = .{ -1, -1, 1, 1 }, .uv = .{ 1, 1 } },
    .{ .pos = .{ -1, 1, 1, 1 }, .uv = .{ 1, 0 } },
    .{ .pos = .{ -1, 1, -1, 1 }, .uv = .{ 0, 0 } },
};

const cube_indices = [_]u16{
    0,  1,  2,  0,  2,  3,
    4,  5,  6,  4,  6,  7,
    8,  9,  10, 8,  10, 11,
    12, 13, 14, 12, 14, 15,
    16, 17, 18, 16, 18, 19,
    20, 21, 22, 20, 22, 23,
};

fn buildBoxWithNormals(cx: f32, cy: f32, cz: f32, hx: f32, hy: f32, hz: f32) [36]fw.NrmVert {
    const x0 = cx - hx;
    const x1 = cx + hx;
    const y0 = cy - hy;
    const y1 = cy + hy;
    const z0 = cz - hz;
    const z1 = cz + hz;
    return .{
        // +Z
        .{ .pos = .{ x0, y0, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } }, .{ .pos = .{ x1, y0, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } }, .{ .pos = .{ x1, y1, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } },
        .{ .pos = .{ x0, y0, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } }, .{ .pos = .{ x1, y1, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } }, .{ .pos = .{ x0, y1, z1, 1 }, .nrm = .{ 0, 0, 1, 0 } },
        // -Z
        .{ .pos = .{ x1, y0, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } }, .{ .pos = .{ x0, y0, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } }, .{ .pos = .{ x0, y1, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } },
        .{ .pos = .{ x1, y0, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } }, .{ .pos = .{ x0, y1, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } }, .{ .pos = .{ x1, y1, z0, 1 }, .nrm = .{ 0, 0, -1, 0 } },
        // +Y
        .{ .pos = .{ x0, y1, z1, 1 }, .nrm = .{ 0, 1, 0, 0 } }, .{ .pos = .{ x1, y1, z1, 1 }, .nrm = .{ 0, 1, 0, 0 } }, .{ .pos = .{ x1, y1, z0, 1 }, .nrm = .{ 0, 1, 0, 0 } },
        .{ .pos = .{ x0, y1, z1, 1 }, .nrm = .{ 0, 1, 0, 0 } }, .{ .pos = .{ x1, y1, z0, 1 }, .nrm = .{ 0, 1, 0, 0 } }, .{ .pos = .{ x0, y1, z0, 1 }, .nrm = .{ 0, 1, 0, 0 } },
        // -Y
        .{ .pos = .{ x0, y0, z0, 1 }, .nrm = .{ 0, -1, 0, 0 } }, .{ .pos = .{ x1, y0, z0, 1 }, .nrm = .{ 0, -1, 0, 0 } }, .{ .pos = .{ x1, y0, z1, 1 }, .nrm = .{ 0, -1, 0, 0 } },
        .{ .pos = .{ x0, y0, z0, 1 }, .nrm = .{ 0, -1, 0, 0 } }, .{ .pos = .{ x1, y0, z1, 1 }, .nrm = .{ 0, -1, 0, 0 } }, .{ .pos = .{ x0, y0, z1, 1 }, .nrm = .{ 0, -1, 0, 0 } },
        // +X
        .{ .pos = .{ x1, y0, z1, 1 }, .nrm = .{ 1, 0, 0, 0 } }, .{ .pos = .{ x1, y0, z0, 1 }, .nrm = .{ 1, 0, 0, 0 } }, .{ .pos = .{ x1, y1, z0, 1 }, .nrm = .{ 1, 0, 0, 0 } },
        .{ .pos = .{ x1, y0, z1, 1 }, .nrm = .{ 1, 0, 0, 0 } }, .{ .pos = .{ x1, y1, z0, 1 }, .nrm = .{ 1, 0, 0, 0 } }, .{ .pos = .{ x1, y1, z1, 1 }, .nrm = .{ 1, 0, 0, 0 } },
        // -X
        .{ .pos = .{ x0, y0, z0, 1 }, .nrm = .{ -1, 0, 0, 0 } }, .{ .pos = .{ x0, y0, z1, 1 }, .nrm = .{ -1, 0, 0, 0 } }, .{ .pos = .{ x0, y1, z1, 1 }, .nrm = .{ -1, 0, 0, 0 } },
        .{ .pos = .{ x0, y0, z0, 1 }, .nrm = .{ -1, 0, 0, 0 } }, .{ .pos = .{ x0, y1, z1, 1 }, .nrm = .{ -1, 0, 0, 0 } }, .{ .pos = .{ x0, y1, z0, 1 }, .nrm = .{ -1, 0, 0, 0 } },
    };
}

/// `cube`: 3D perspective-projected indexed cube with depth buffer & procedural checkerboard texture.
pub fn runCube(ctx: *fw.ExampleContext) !void {
    const w: u32 = 128;
    const h: u32 = 128;
    try ctx.checkUniformAbi(shared.MvpUniforms, &fw.Shaders.mvp_tex_vs, 0, 0);

    const shd = try fw.createMvpTexShader(ctx.dev, "cube");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .index_type = .uint16,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less, .write = true },
    });
    defer ctx.dev.destroy(pip);

    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&cube_verts) });
    defer ctx.dev.destroy(vbuf);
    const ibuf = try ctx.dev.createBuffer(.{ .usage = .{ .index = true }, .data = std.mem.sliceAsBytes(&cube_indices) });
    defer ctx.dev.destroy(ibuf);

    const tex = try fw.createCheckerTexture(ctx.alloc, ctx.dev, 32, 32, 8, .{ 240, 210, 60, 255 }, .{ 40, 90, 220, 255 });
    defer ctx.dev.destroy(tex.view);
    defer ctx.dev.destroy(tex.img);
    const smp = try ctx.dev.createSampler(.{ .min_filter = .linear, .mag_filter = .linear });
    defer ctx.dev.destroy(smp);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, .depth);
    defer rt.deinit(ctx.dev);

    const proj = fw.mat4Perspective(std.math.pi / 4.0, 1.0, 0.1, 20.0);
    const view = fw.mat4LookAt(.{ 2.8, 2.2, 3.6 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    const model = fw.mat4RotateY(0.55);
    const u: shared.MvpUniforms = .{
        .mvp = fw.mat4Mul(proj, fw.mat4Mul(view, model)),
        .tint = .{ 1, 1, 1, 1 },
        .uv_xform = .{ 1, 1, 0, 0 },
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "cube");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view}, .depth_stencil = rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.08, 0.1, 0.16, 1 } }, .store = .store }},
        .depth = .{ .load = .{ .clear = 1.0 }, .store = .dont_care },
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{
        .vertex_buffers = &.{.{ .buffer = vbuf }},
        .index_buffer = .{ .buffer = ibuf },
        .views = &.{tex.view},
        .samplers = &.{smp},
    });
    try rp.setUniforms(0, &u);
    try rp.setUniforms(1, &u);
    try rp.draw(.{ .count = cube_indices.len });
    try rp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("cube", w, h, pixels);
    // Textured cube covers center with distinct yellow & blue checker colors.
    const covered = fw.countDistinctPixels(pixels, 20, 26, 41, 20);
    try std.testing.expect(covered > 2500);
}

/// `bunnymark`: 256 textured sprite draws in a single render pass with distinct per-bunny uniforms.
pub fn runBunnymark(ctx: *fw.ExampleContext) !void {
    const w: u32 = 128;
    const h: u32 = 128;
    const shd = try fw.createMvpTexShader(ctx.dev, "bunnymark");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const quad = [_]fw.TexVert{
        .{ .pos = .{ -0.06, -0.06, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 0.06, -0.06, 0, 1 }, .uv = .{ 1, 1 } },
        .{ .pos = .{ 0.06, 0.06, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -0.06, -0.06, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 0.06, 0.06, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -0.06, 0.06, 0, 1 }, .uv = .{ 0, 0 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&quad) });
    defer ctx.dev.destroy(vbuf);

    const sprite = try fw.createCheckerTexture(ctx.alloc, ctx.dev, 16, 16, 4, .{ 255, 220, 230, 255 }, .{ 230, 90, 140, 255 });
    defer ctx.dev.destroy(sprite.view);
    defer ctx.dev.destroy(sprite.img);
    const smp = try ctx.dev.createSampler(.{ .min_filter = .nearest, .mag_filter = .nearest });
    defer ctx.dev.destroy(smp);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "bunnymark");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.15, 0.1, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }}, .views = &.{sprite.view}, .samplers = &.{smp} });

    // 256 bunnies scattered across NDC in one pass (testing fast uniform streaming + multi-draw).
    var prng = std.Random.DefaultPrng.init(0xb00_777);
    const rng = prng.random();
    for (0..256) |i| {
        const bx = rng.float(f32) * 1.7 - 0.85;
        const by = rng.float(f32) * 1.7 - 0.85;
        const hue = @as(f32, @floatFromInt(i % 16)) / 16.0;
        const u: shared.MvpUniforms = .{
            .mvp = fw.mat4Translate(bx, by, 0),
            .tint = .{ 0.6 + 0.4 * hue, 0.9 - 0.3 * hue, 0.7, 1 },
            .uv_xform = .{ 1, 1, 0, 0 },
        };
        try rp.setUniforms(0, &u);
        try rp.setUniforms(1, &u);
        try rp.draw(.{ .count = 6 });
    }
    try rp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("bunnymark", w, h, pixels);
    try std.testing.expect(fw.countDistinctPixels(pixels, 13, 38, 26, 20) > 4000);
}

/// `mipmap`: generates a 4-level mipmap chain via shader blit passes and samples it on a receding plane.
pub fn runMipmap(ctx: *fw.ExampleContext) !void {
    const shd = try fw.createMvpTexShader(ctx.dev, "mipmap-blit");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const quad = [_]fw.TexVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 1, -1, 0, 1 }, .uv = .{ 1, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -1, -1, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -1, 1, 0, 1 }, .uv = .{ 0, 0 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&quad) });
    defer ctx.dev.destroy(vbuf);

    // Base texture -> 4 separate level render targets (64 -> 32 -> 16 -> 8),
    // then copied into one 4-level mipmapped texture for hardware mipmap sampling!
    const src_tex = try fw.createCheckerTexture(ctx.alloc, ctx.dev, 64, 64, 8, .{ 255, 80, 60, 255 }, .{ 60, 220, 255, 255 });
    defer ctx.dev.destroy(src_tex.view);
    defer ctx.dev.destroy(src_tex.img);

    const dims = [4]u32{ 64, 32, 16, 8 };
    var lvl_rts: [4]fw.RenderTarget = undefined;
    var lvl_tex_views: [4]gpu.View = undefined;
    for (0..4) |m| {
        lvl_rts[m] = try fw.RenderTarget.init(ctx.dev, dims[m], dims[m], .rgba8, null);
        lvl_tex_views[m] = try ctx.dev.createView(.{ .texture = .{ .image = lvl_rts[m].image } });
    }
    defer for (0..4) |m| {
        ctx.dev.destroy(lvl_tex_views[m]);
        lvl_rts[m].deinit(ctx.dev);
    };

    const mip_img = try ctx.dev.createImage(.{
        .usage = .{ .copy_src = true, .writes = .copy },
        .width = 64,
        .height = 64,
        .mip_levels = 4,
        .format = .rgba8,
    });
    defer ctx.dev.destroy(mip_img);
    const full_mip_view = try ctx.dev.createView(.{ .texture = .{ .image = mip_img, .base_mip = 0, .mip_count = 4 } });
    defer ctx.dev.destroy(full_mip_view);

    const smp = try ctx.dev.createSampler(.{ .min_filter = .linear, .mag_filter = .linear, .mipmap_filter = .linear });
    defer ctx.dev.destroy(smp);

    const id_u: shared.MvpUniforms = .{ .mvp = fw.mat4Identity(), .tint = .{ 1, 1, 1, 1 }, .uv_xform = .{ 1, 1, 0, 0 } };
    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "mipmap-gen");
    defer enc.deinit();
    for (0..4) |m| {
        const prev_view = if (m == 0) src_tex.view else lvl_tex_views[m - 1];
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{lvl_rts[m].view} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        });
        try rp.setPipeline(pip);
        try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }}, .views = &.{prev_view}, .samplers = &.{smp} });
        try rp.setUniforms(0, &id_u);
        try rp.setUniforms(1, &id_u);
        try rp.draw(.{ .count = 6 });
        try rp.end();
        try enc.copyImageToImage(.{
            .src = lvl_rts[m].image,
            .dst = mip_img,
            .dst_mip = @intCast(m),
            .extent = .{ .width = dims[m], .height = dims[m] },
        });
    }

    // Render perspective tilted plane sampling the full 4-level mipmap chain
    var rt = try fw.RenderTarget.init(ctx.dev, 64, 64, .rgba8, null);
    defer rt.deinit(ctx.dev);
    const proj = fw.mat4Perspective(std.math.pi / 3.0, 1.0, 0.1, 30.0);
    const view_m = fw.mat4LookAt(.{ 0, 1.2, 2.2 }, .{ 0, 0, -2.0 }, .{ 0, 1, 0 });
    const plane_u: shared.MvpUniforms = .{
        .mvp = fw.mat4Mul(proj, fw.mat4Mul(view_m, fw.mat4Mul(fw.mat4RotateX(1.2), fw.mat4Scale(3, 3, 1)))),
        .tint = .{ 1, 1, 1, 1 },
        .uv_xform = .{ 6, 6, 0, 0 },
    };
    var rp_out = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.08, 0.12, 1 } }, .store = .store }},
    });
    try rp_out.setPipeline(pip);
    try rp_out.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }}, .views = &.{full_mip_view}, .samplers = &.{smp} });
    try rp_out.setUniforms(0, &plane_u);
    try rp_out.setUniforms(1, &plane_u);
    try rp_out.draw(.{ .count = 6 });
    try rp_out.end();
    try ctx.submitAndWait(&enc);

    // Verify mip level 3 (8x8): 8x8 checker cells downsample 2^3 -> 1x1 alternating red & cyan texels!
    var mip3_px: [8 * 8 * 4]u8 = @splat(0);
    try ctx.dev.readImage(mip_img, .{ .mip_level = 3 }, &mip3_px, .{});
    try std.testing.expect(mip3_px[0] > 180 and mip3_px[2] < 120); // texel (0,0) red
    try std.testing.expect(mip3_px[4] < 120 and mip3_px[6] > 180); // texel (1,0) cyan
    var out_px: [64 * 64 * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &out_px, .{});
    try ctx.maybeSavePpm("mipmap", 64, 64, &out_px);
    try std.testing.expect(fw.countDistinctPixels(&out_px, 13, 20, 31, 15) > 1000);
}

/// `texture_arrays`: binds 4 distinct textures (R, G, B, Y) simultaneously and samples one per quadrant.
pub fn runTextureArrays(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;

    // Also validate BindGroupLayout binding-array descriptor contract.
    var array_feats = ctx.owned.enabled_features;
    array_feats.texture_binding_array = true;
    var bgl = try gpu.BindGroupLayout.init(ctx.alloc, ctx.dev.identity(), array_feats, ctx.owned.enabled_limits, .{
        .label = "tex-array-bgl",
        .entries = &.{.{
            .binding = 0,
            .visibility = .{ .fragment = true },
            .ty = .{ .texture = .{} },
            .count = 4,
        }},
    });
    defer bgl.deinit();
    try std.testing.expectEqual(@as(?u32, 4), bgl.entries[0].count);

    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.fullscreen_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.tex_array_fs }, .entry = "main" },
        } },
        .views = &.{
            .{ .slot = 0, .stage = .fragment, .kind = .{ .texture = .{} }, .bindings = .{ .spirv = 0 } },
            .{ .slot = 1, .stage = .fragment, .kind = .{ .texture = .{} }, .bindings = .{ .spirv = 1 } },
            .{ .slot = 2, .stage = .fragment, .kind = .{ .texture = .{} }, .bindings = .{ .spirv = 2 } },
            .{ .slot = 3, .stage = .fragment, .kind = .{ .texture = .{} }, .bindings = .{ .spirv = 3 } },
        },
        .samplers = &.{.{ .slot = 0, .stage = .fragment, .type = .filtering, .bindings = .{ .spirv = 4 } }},
        .texture_sampler_pairs = &.{
            .{ .stage = .fragment, .view = 0, .sampler = 0 },
            .{ .stage = .fragment, .view = 1, .sampler = 0 },
            .{ .stage = .fragment, .view = 2, .sampler = 0 },
            .{ .stage = .fragment, .view = 3, .sampler = 0 },
        },
        .label = "tex-arrays",
    });
    defer ctx.dev.destroy(shd);

    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{.{ .format = .float2 }},
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const t0 = try fw.createSolidTexture(ctx.alloc, ctx.dev, 8, 8, .{ 240, 30, 30, 255 });
    defer ctx.dev.destroy(t0.view);
    defer ctx.dev.destroy(t0.img);
    const t1 = try fw.createSolidTexture(ctx.alloc, ctx.dev, 8, 8, .{ 30, 240, 30, 255 });
    defer ctx.dev.destroy(t1.view);
    defer ctx.dev.destroy(t1.img);
    const t2 = try fw.createSolidTexture(ctx.alloc, ctx.dev, 8, 8, .{ 30, 80, 240, 255 });
    defer ctx.dev.destroy(t2.view);
    defer ctx.dev.destroy(t2.img);
    const t3 = try fw.createSolidTexture(ctx.alloc, ctx.dev, 8, 8, .{ 240, 220, 30, 255 });
    defer ctx.dev.destroy(t3.view);
    defer ctx.dev.destroy(t3.img);
    const smp = try ctx.dev.createSampler(.{});
    defer ctx.dev.destroy(smp);

    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&fw.fullscreen_tri) });
    defer ctx.dev.destroy(vbuf);
    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "texture_arrays");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{
        .vertex_buffers = &.{.{ .buffer = vbuf }},
        .views = &.{ t0.view, t1.view, t2.view, t3.view },
        .samplers = &.{smp},
    });
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var px: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &px, .{});
    try ctx.maybeSavePpm("texture_arrays", w, h, &px);
    // Verify all 4 quadrants have distinct colors!
    const q0 = px[(16 * w + 16) * 4 ..][0..3];
    const q1 = px[(16 * w + 48) * 4 ..][0..3];
    const q2 = px[(48 * w + 16) * 4 ..][0..3];
    const q3 = px[(48 * w + 48) * 4 ..][0..3];
    try std.testing.expect(!std.mem.eql(u8, q0, q1));
    try std.testing.expect(!std.mem.eql(u8, q0, q2));
    try std.testing.expect(!std.mem.eql(u8, q1, q3));
    try std.testing.expect(!std.mem.eql(u8, q2, q3));
}

/// `skybox`: skybox gradient backdrop + depth-tested reflective 3D mesh.
pub fn runSkybox(ctx: *fw.ExampleContext) !void {
    const w: u32 = 128;
    const h: u32 = 128;
    try ctx.checkUniformAbi(shared.SkyboxUniforms, &fw.Shaders.skybox_vs, 0, 0);

    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.skybox_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.skybox_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{
            .{ .slot = 0, .stage = .vertex, .size = @sizeOf(shared.SkyboxUniforms), .bindings = .{ .spirv = 0 } },
            .{ .slot = 1, .stage = .fragment, .size = @sizeOf(shared.SkyboxUniforms), .bindings = .{ .spirv = 1 } },
        },
        .label = "skybox",
    });
    defer ctx.dev.destroy(shd);

    const pip_sky = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less_equal, .write = false },
    });
    defer ctx.dev.destroy(pip_sky);

    const pip_mesh = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less, .write = true },
    });
    defer ctx.dev.destroy(pip_mesh);

    const sky_quad = [_]fw.NrmVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .nrm = .{ 0, 0, 1, 0 } },
        .{ .pos = .{ 3, -1, 0, 1 }, .nrm = .{ 0, 0, 1, 0 } },
        .{ .pos = .{ -1, 3, 0, 1 }, .nrm = .{ 0, 0, 1, 0 } },
    };
    const mesh_verts = buildBoxWithNormals(0, 0, 0, 0.8, 0.55, 1.1);
    const vb_sky = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&sky_quad) });
    defer ctx.dev.destroy(vb_sky);
    const vb_mesh = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&mesh_verts) });
    defer ctx.dev.destroy(vb_mesh);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, .depth);
    defer rt.deinit(ctx.dev);

    const proj = fw.mat4Perspective(std.math.pi / 4.0, 1.0, 0.1, 30.0);
    const view = fw.mat4LookAt(.{ 2.5, 1.6, 3.0 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    const u_sky: shared.SkyboxUniforms = .{ .mvp = fw.mat4Identity(), .cam_pos = .{ 2.5, 1.6, 3.0, 1 }, .mode = .{ 1, 0, 0, 0 } };
    const u_mesh: shared.SkyboxUniforms = .{
        .mvp = fw.mat4Mul(proj, fw.mat4Mul(view, fw.mat4RotateY(0.4))),
        .cam_pos = .{ 2.5, 1.6, 3.0, 1 },
        .mode = .{ 0, 0.8, 0, 0 },
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "skybox");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view}, .depth_stencil = rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        .depth = .{ .load = .{ .clear = 1.0 }, .store = .dont_care },
    });
    // Draw mesh first (writes depth), then skybox at z=0.999
    try rp.setPipeline(pip_mesh);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_mesh }} });
    try rp.setUniforms(0, &u_mesh);
    try rp.setUniforms(1, &u_mesh);
    try rp.draw(.{ .count = mesh_verts.len });

    try rp.setPipeline(pip_sky);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_sky }} });
    try rp.setUniforms(0, &u_sky);
    try rp.setUniforms(1, &u_sky);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("skybox", w, h, pixels);
    // Top sky vs bottom sky gradient differs, and reflective center mesh differs from sky.
    const top_px = pixels[(4 * w + 4) * 4 ..][0..3];
    const bot_px = pixels[((h - 5) * w + 4) * 4 ..][0..3];
    const mid_px = pixels[(h / 2 * w + w / 2) * 4 ..][0..3];
    try std.testing.expect(!std.mem.eql(u8, top_px, bot_px));
    try std.testing.expect(!std.mem.eql(u8, top_px, mid_px));
}

/// `shadow`: two-pass shadow mapping (Pass 1 renders light-space depth map, Pass 2 shades with shadow lookup).
pub fn runShadow(ctx: *fw.ExampleContext) !void {
    const sm_sz: u32 = 128;
    const w: u32 = 128;
    const h: u32 = 128;
    try ctx.checkUniformAbi(shared.ShadowUniforms, &fw.Shaders.shadow_lit_vs, 0, 0);

    const depth_shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.shadow_depth_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.shadow_depth_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{.{ .slot = 0, .stage = .vertex, .size = @sizeOf(shared.ShadowUniforms), .bindings = .{ .spirv = 0 } }},
        .label = "shadow-depth",
    });
    defer ctx.dev.destroy(depth_shd);

    const lit_shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.shadow_lit_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.shadow_lit_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{
            .{ .slot = 0, .stage = .vertex, .size = @sizeOf(shared.ShadowUniforms), .bindings = .{ .spirv = 0 } },
            .{ .slot = 1, .stage = .fragment, .size = @sizeOf(shared.ShadowUniforms), .bindings = .{ .spirv = 1 } },
        },
        .views = &.{.{ .slot = 0, .stage = .fragment, .kind = .{ .texture = .{} }, .bindings = .{ .spirv = 0 } }},
        .samplers = &.{.{ .slot = 0, .stage = .fragment, .type = .filtering, .bindings = .{ .spirv = 1 } }},
        .texture_sampler_pairs = &.{.{ .stage = .fragment, .view = 0, .sampler = 0 }},
        .label = "shadow-lit",
    });
    defer ctx.dev.destroy(lit_shd);

    const pip_depth = try ctx.dev.createPipeline(.{
        .shader = depth_shd,
        .vertex_buffers = &.{.{ .stride = @sizeOf(fw.NrmVert) }},
        .vertex_attrs = &.{.{ .format = .float4, .offset = 0 }},
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less, .write = true },
    });
    defer ctx.dev.destroy(pip_depth);

    const pip_lit = try ctx.dev.createPipeline(.{
        .shader = lit_shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less, .write = true },
    });
    defer ctx.dev.destroy(pip_lit);

    const caster = buildBoxWithNormals(0.0, 0.7, 0.0, 0.45, 0.45, 0.45);
    const ground = buildBoxWithNormals(0.0, -0.1, 0.0, 3.0, 0.1, 3.0);
    const vb_caster = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&caster) });
    defer ctx.dev.destroy(vb_caster);
    const vb_ground = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&ground) });
    defer ctx.dev.destroy(vb_ground);

    var sm_rt = try fw.RenderTarget.init(ctx.dev, sm_sz, sm_sz, .rgba8, .depth);
    defer sm_rt.deinit(ctx.dev);
    const sm_tex_view = try ctx.dev.createView(.{ .texture = .{ .image = sm_rt.image } });
    defer ctx.dev.destroy(sm_tex_view);
    const smp = try ctx.dev.createSampler(.{ .min_filter = .nearest, .mag_filter = .nearest, .wrap_u = .clamp_to_edge, .wrap_v = .clamp_to_edge });
    defer ctx.dev.destroy(smp);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, .depth);
    defer rt.deinit(ctx.dev);

    const light_mvp = fw.mat4Mul(fw.mat4Ortho(-3.5, 3.5, -3.5, 3.5, 0.1, 15.0), fw.mat4LookAt(.{ 2.5, 5.0, 2.0 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    const cam_mvp = fw.mat4Mul(fw.mat4Perspective(std.math.pi / 4.0, 1.0, 0.1, 25.0), fw.mat4LookAt(.{ 0.5, 3.5, 4.5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const u_caster: shared.ShadowUniforms = .{ .camera_mvp = cam_mvp, .light_mvp = light_mvp, .light_dir = .{ 2.5, 5.0, 2.0, 0 }, .base_color = .{ 0.9, 0.35, 0.25, 1 } };
    const u_ground: shared.ShadowUniforms = .{ .camera_mvp = cam_mvp, .light_mvp = light_mvp, .light_dir = .{ 2.5, 5.0, 2.0, 0 }, .base_color = .{ 0.8, 0.82, 0.78, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "shadow");
    defer enc.deinit();

    // Pass 1: Light-space depth map
    var rp1 = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{sm_rt.view}, .depth_stencil = sm_rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 1, 1, 1, 1 } }, .store = .store }},
        .depth = .{ .load = .{ .clear = 1.0 }, .store = .dont_care },
    });
    try rp1.setPipeline(pip_depth);
    try rp1.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_caster }} });
    try rp1.setUniforms(0, &u_caster);
    try rp1.draw(.{ .count = caster.len });
    try rp1.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_ground }} });
    try rp1.setUniforms(0, &u_ground);
    try rp1.draw(.{ .count = ground.len });
    try rp1.end();

    // Pass 2: Lit camera pass sampling shadow map
    var rp2 = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view}, .depth_stencil = rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.08, 0.12, 0.2, 1 } }, .store = .store }},
        .depth = .{ .load = .{ .clear = 1.0 }, .store = .dont_care },
    });
    try rp2.setPipeline(pip_lit);
    try rp2.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_ground }}, .views = &.{sm_tex_view}, .samplers = &.{smp} });
    try rp2.setUniforms(0, &u_ground);
    try rp2.setUniforms(1, &u_ground);
    try rp2.draw(.{ .count = ground.len });
    try rp2.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_caster }}, .views = &.{sm_tex_view}, .samplers = &.{smp} });
    try rp2.setUniforms(0, &u_caster);
    try rp2.setUniforms(1, &u_caster);
    try rp2.draw(.{ .count = caster.len });
    try rp2.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("shadow", w, h, pixels);

    // Verify scene has both bright lit ground (> 140) and darker shadowed ground (40..110) + red caster!
    var bright_ground: usize = 0;
    var dark_shadow: usize = 0;
    for (0..w * h) |i| {
        const r = pixels[i * 4];
        const g = pixels[i * 4 + 1];
        const b = pixels[i * 4 + 2];
        if (r > 140 and g > 140 and b > 130) bright_ground += 1;
        if (r > 50 and r < 115 and g > 50 and g < 120 and @abs(@as(i32, r) - @as(i32, g)) < 15) dark_shadow += 1;
    }
    try std.testing.expect(bright_ground > 500 and dark_shadow > 30);
}

/// `water`: displaced procedural terrain mesh + alpha-blended animated wave water surface.
pub fn runWater(ctx: *fw.ExampleContext) !void {
    const w: u32 = 128;
    const h: u32 = 128;
    try ctx.checkUniformAbi(shared.WaterUniforms, &fw.Shaders.water_vs, 0, 0);

    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.water_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.water_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{
            .{ .slot = 0, .stage = .vertex, .size = @sizeOf(shared.WaterUniforms), .bindings = .{ .spirv = 0 } },
            .{ .slot = 1, .stage = .fragment, .size = @sizeOf(shared.WaterUniforms), .bindings = .{ .spirv = 1 } },
        },
        .label = "water",
    });
    defer ctx.dev.destroy(shd);

    const pip_terrain = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth, .compare = .less, .write = true },
    });
    defer ctx.dev.destroy(pip_terrain);

    const pip_water = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{
            .format = .rgba8,
            .blend = .{ .src_rgb = .src_alpha, .dst_rgb = .one_minus_src_alpha, .src_alpha = .one, .dst_alpha = .one_minus_src_alpha },
        }},
        .depth = .{ .format = .depth, .compare = .less, .write = false },
    });
    defer ctx.dev.destroy(pip_water);

    // Build 16x16 terrain & water grid meshes
    const grid: usize = 16;
    var terrain_verts: std.ArrayList(fw.NrmVert) = .empty;
    defer terrain_verts.deinit(ctx.alloc);
    var water_verts: std.ArrayList(fw.NrmVert) = .empty;
    defer water_verts.deinit(ctx.alloc);

    for (0..grid) |gz| {
        for (0..grid) |gx| {
            const x0 = (@as(f32, @floatFromInt(gx)) / @as(f32, grid) - 0.5) * 4.0;
            const x1 = (@as(f32, @floatFromInt(gx + 1)) / @as(f32, grid) - 0.5) * 4.0;
            const z0 = (@as(f32, @floatFromInt(gz)) / @as(f32, grid) - 0.5) * 4.0;
            const z1 = (@as(f32, @floatFromInt(gz + 1)) / @as(f32, grid) - 0.5) * 4.0;
            const pts = [6][2]f32{ .{ x0, z0 }, .{ x1, z0 }, .{ x1, z1 }, .{ x0, z0 }, .{ x1, z1 }, .{ x0, z1 } };
            for (pts) |pt| {
                const elev = @sin(pt[0] * 1.4) * @cos(pt[1] * 1.4) * 0.55;
                try terrain_verts.append(ctx.alloc, .{ .pos = .{ pt[0], elev, pt[1], 1 }, .nrm = .{ 0.1, 1.0, 0.1, 0 } });
                try water_verts.append(ctx.alloc, .{ .pos = .{ pt[0], 0.0, pt[1], 1 }, .nrm = .{ 0, 1, 0, 0 } });
            }
        }
    }

    const vb_terrain = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(terrain_verts.items) });
    defer ctx.dev.destroy(vb_terrain);
    const vb_water = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(water_verts.items) });
    defer ctx.dev.destroy(vb_water);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, .depth);
    defer rt.deinit(ctx.dev);

    const mvp = fw.mat4Mul(fw.mat4Perspective(std.math.pi / 4.0, 1.0, 0.1, 25.0), fw.mat4LookAt(.{ 0, 2.4, 3.6 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    const u_terrain: shared.WaterUniforms = .{ .mvp = mvp, .params = .{ 1.2, 0.0, 0.0, 0.0 }, .light_dir = .{ 0.4, 1.0, 0.5, 0 } };
    const u_water: shared.WaterUniforms = .{ .mvp = mvp, .params = .{ 1.2, 1.0, 0.06, 0.05 }, .light_dir = .{ 0.4, 1.0, 0.5, 0 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "water");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view}, .depth_stencil = rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.55, 0.72, 0.92, 1 } }, .store = .store }},
        .depth = .{ .load = .{ .clear = 1.0 }, .store = .dont_care },
    });
    try rp.setPipeline(pip_terrain);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_terrain }} });
    try rp.setUniforms(0, &u_terrain);
    try rp.setUniforms(1, &u_terrain);
    try rp.draw(.{ .count = @intCast(terrain_verts.items.len) });

    try rp.setPipeline(pip_water);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_water }} });
    try rp.setUniforms(0, &u_water);
    try rp.setUniforms(1, &u_water);
    try rp.draw(.{ .count = @intCast(water_verts.items.len) });
    try rp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("water", w, h, pixels);
    // Verify both water (blue-dominant) and island terrain (green/tan) pixels exist.
    var water_px: usize = 0;
    var land_px: usize = 0;
    for (0..w * h) |i| {
        const r = pixels[i * 4];
        const g = pixels[i * 4 + 1];
        const b = pixels[i * 4 + 2];
        if (b > r + 40 and b > 100 and r < 100) water_px += 1;
        if (g > b + 15) land_px += 1;
    }
    try std.testing.expect(water_px > 500 and land_px > 500);
}

/// `multiview`: stereo left/right eye views rendered into a 2-layer 2D array texture with parallax check.
pub fn runMultiview(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    const shd = try fw.createMvpTexShader(ctx.dev, "multiview");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .index_type = .uint16,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&cube_verts) });
    defer ctx.dev.destroy(vbuf);
    const ibuf = try ctx.dev.createBuffer(.{ .usage = .{ .index = true }, .data = std.mem.sliceAsBytes(&cube_indices) });
    defer ctx.dev.destroy(ibuf);
    const tex = try fw.createCheckerTexture(ctx.alloc, ctx.dev, 16, 16, 4, .{ 255, 160, 40, 255 }, .{ 60, 120, 255, 255 });
    defer ctx.dev.destroy(tex.view);
    defer ctx.dev.destroy(tex.img);
    const smp = try ctx.dev.createSampler(.{});
    defer ctx.dev.destroy(smp);

    // 2-layer array image (slice 0 = left eye, slice 1 = right eye)
    const stereo_img = try ctx.dev.createImage(.{
        .type = .array,
        .usage = .{ .color_attachment = true, .copy_src = true },
        .width = w,
        .height = h,
        .slices = 2,
        .format = .rgba8,
    });
    defer ctx.dev.destroy(stereo_img);
    const eye_views = [2]gpu.View{
        try ctx.dev.createView(.{ .color_attachment = .{ .image = stereo_img, .slice = 0 } }),
        try ctx.dev.createView(.{ .color_attachment = .{ .image = stereo_img, .slice = 1 } }),
    };
    defer for (eye_views) |v| ctx.dev.destroy(v);

    const proj = fw.mat4Perspective(std.math.pi / 4.0, 1.0, 0.1, 20.0);
    const eye_x = [2]f32{ -0.7, 0.7 };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "multiview");
    defer enc.deinit();
    for (0..2) |eye| {
        const u: shared.MvpUniforms = .{
            .mvp = fw.mat4Mul(proj, fw.mat4LookAt(.{ eye_x[eye], 0.5, 4.2 }, .{ 0, 0, 0 }, .{ 0, 1, 0 })),
            .tint = .{ 1, 1, 1, 1 },
            .uv_xform = .{ 1, 1, 0, 0 },
        };
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{eye_views[eye]} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.05, 0.1, 1 } }, .store = .store }},
        });
        try rp.setPipeline(pip);
        try rp.setBindings(.{
            .vertex_buffers = &.{.{ .buffer = vbuf }},
            .index_buffer = .{ .buffer = ibuf },
            .views = &.{tex.view},
            .samplers = &.{smp},
        });
        try rp.setUniforms(0, &u);
        try rp.setUniforms(1, &u);
        try rp.draw(.{ .count = cube_indices.len });
        try rp.end();
    }
    try ctx.submitAndWait(&enc);

    var left_px: [w * h * 4]u8 = @splat(0);
    var right_px: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(stereo_img, .{ .slice = 0, .slices = 1 }, &left_px, .{});
    try ctx.dev.readImage(stereo_img, .{ .slice = 1, .slices = 1 }, &right_px, .{});
    try std.testing.expect(fw.countDistinctPixels(&left_px, 13, 13, 26, 15) > 400);
    try std.testing.expect(fw.countDistinctPixels(&right_px, 13, 13, 26, 15) > 400);
    // Stereo eyes produce distinct parallax views.
    try std.testing.expect(!std.mem.eql(u8, &left_px, &right_px));
}

/// `boids`: ping-pong GPU compute flocking simulation (256 particles x 8 steps) + instanced render pass.
pub fn runBoids(ctx: *fw.ExampleContext) !void {
    const count: u32 = 256;
    const w: u32 = 128;
    const h: u32 = 128;

    var c_shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.boids_step, .{ .label = "boids-step" }, null);
    defer c_shd.deinit(ctx.dev);
    try c_shd.interface.checkHostUniformAbi(shared.BoidsParams, 0, 0);
    const c_pip = try ctx.dev.createPipeline(.{ .shader = c_shd.shader, .compute = true });
    defer ctx.dev.destroy(c_pip);

    const r_shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.boids_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.boids_fs }, .entry = "main" },
        } },
        .label = "boids-draw",
    });
    defer ctx.dev.destroy(r_shd);
    const r_pip = try ctx.dev.createPipeline(.{
        .shader = r_shd,
        .vertex_buffers = &.{
            .{ .stride = @sizeOf([2]f32), .step = .per_vertex },
            .{ .stride = @sizeOf(shared.Boid), .step = .per_instance },
        },
        .vertex_attrs = &.{
            .{ .format = .float2, .buffer = 0, .offset = 0 },
            .{ .format = .float4, .buffer = 1, .offset = 0 },
        },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(r_pip);

    var prng = std.Random.DefaultPrng.init(0x501d5);
    const rng = prng.random();
    var init_boids: [count]shared.Boid = undefined;
    for (&init_boids) |*b| {
        b.state = .{
            rng.float(f32) * 1.6 - 0.8,
            rng.float(f32) * 1.6 - 0.8,
            (rng.float(f32) - 0.5) * 0.2,
            (rng.float(f32) - 0.5) * 0.2,
        };
    }

    const buf_a = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .vertex = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&init_boids) });
    defer ctx.dev.destroy(buf_a);
    const buf_b = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .vertex = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&init_boids) });
    defer ctx.dev.destroy(buf_b);
    const view_a = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf_a } });
    defer ctx.dev.destroy(view_a);
    const view_b = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf_b } });
    defer ctx.dev.destroy(view_b);

    const tri = [_][2]f32{ .{ 0.0, 0.045 }, .{ -0.025, -0.03 }, .{ 0.025, -0.03 } };
    const vb_tri = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
    defer ctx.dev.destroy(vb_tri);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);

    const params: shared.BoidsParams = .{
        .rules = .{ 0.4, 0.08, 0.16, 0.22 },
        .weights = .{ 0.04, 0.03, 0.02, @floatFromInt(count) },
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "boids");
    defer enc.deinit();
    // 8 ping-pong compute simulation steps
    for (0..8) |step| {
        var cp = try enc.beginComputePass("boids-sim");
        try cp.setPipeline(c_pip);
        try cp.setUniforms(0, &params);
        if ((step & 1) == 0) {
            try cp.setBindings(.{ .views = &.{ view_a, view_b } });
        } else {
            try cp.setBindings(.{ .views = &.{ view_b, view_a } });
        }
        try cp.dispatchWorkgroups(count / 64, 1, 1);
        try cp.end();
    }

    // Render all 256 simulated boids directly from buf_a (zero CPU round-trip!)
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.03, 0.05, 0.09, 1 } }, .store = .store }},
    });
    try rp.setPipeline(r_pip);
    try rp.setBindings(.{ .vertex_buffers = &.{ .{ .buffer = vb_tri }, .{ .buffer = buf_a } } });
    try rp.draw(.{ .count = 3, .instances = count });
    try rp.end();
    try ctx.submitAndWait(&enc);

    // Verify boids actually moved & rendered visibly
    var final_boids: [count]shared.Boid = undefined;
    try ctx.dev.readBuffer(buf_a, 0, std.mem.sliceAsBytes(&final_boids));
    var moved: usize = 0;
    for (init_boids, final_boids) |b0, b1| {
        if (@abs(b0.state[0] - b1.state[0]) > 0.001 or @abs(b0.state[1] - b1.state[1]) > 0.001) moved += 1;
    }
    try std.testing.expect(moved == count);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(rt.image, .{}, pixels, .{});
    try ctx.maybeSavePpm("boids", w, h, pixels);
    try std.testing.expect(fw.countDistinctPixels(pixels, 8, 13, 23, 15) > 250);
}
