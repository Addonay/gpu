//! Recreated `wgpu` Core Graphics & Lifecycle Examples (13 examples):
//! - `02_hello_window` (standalone)
//! - `03_hdr_surface` (standalone)
//! - `custom_backend` (standalone)
//! - `hello_triangle`
//! - `hello_windows`
//! - `uniform_values`
//! - `multiple_render_targets`
//! - `render_to_texture`
//! - `msaa_line`
//! - `srgb_blend`
//! - `stencil_triangles`
//! - `error_scope`
//! - `conservative_raster`
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("shaders/shared.zig");
const fw = @import("framework.zig");

/// Standalone `02_hello_window`: configures a surface lifecycle & clears a frame to green.
pub fn run02HelloWindow(ctx: *fw.ExampleContext) !void {
    var surf = gpu.Surface.initHeadless(null);
    try surf.configure(.{ .width = 64, .height = 64, .format = .rgba8, .present_mode = .fifo });
    var tex = try surf.acquireCurrentTexture();
    try std.testing.expectEqual(gpu.SurfaceStatus.ok, tex.status);
    try surf.present(&tex);

    var rt = try fw.RenderTarget.init(ctx.dev, 64, 64, .rgba8, null);
    defer rt.deinit(ctx.dev);
    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "02_hello_window");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.1, 0.2, 0.3, 1.0 } }, .store = .store }},
    });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [64 * 64 * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try fw.expectPixelNear(&pixels, 64, 32, 32, 26, 51, 77, 2);
}

/// Standalone `03_hdr_surface`: inspects HDR color-space capabilities & renders an HDR rgba16f ramp.
pub fn run03HdrSurface(ctx: *fw.ExampleContext) !void {
    const caps: gpu.SurfaceCapabilities = .{
        .formats = &.{ .rgba8, .bgra8, .rgba16f },
        .present_modes = &.{ .fifo, .mailbox },
        .color_spaces = &.{ .srgb_nonlinear, .hdr10_st2084, .extended_linear },
        .alpha_modes = &.{ .opaque_mode, .premultiplied },
    };
    var surf = gpu.Surface.initHeadless(caps);
    try surf.configure(.{ .width = 64, .height = 32, .format = .rgba16f, .color_space = .extended_linear, .present_mode = .fifo });
    try std.testing.expectEqual(gpu.ColorSpace.extended_linear, surf.config.?.color_space);

    // Render an HDR (> 1.0 luminance!) gradient into a real Vulkan rgba16f image.
    const shd = try fw.createColorShader(ctx.dev, "hdr-ramp");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba16f }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const verts = [_]fw.ColorVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .col = .{ 0.0, 0.0, 0.0, 1 } },
        .{ .pos = .{ 1, -1, 0, 1 }, .col = .{ 4.0, 2.0, 1.0, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .col = .{ 4.0, 2.0, 1.0, 1 } },
        .{ .pos = .{ -1, -1, 0, 1 }, .col = .{ 0.0, 0.0, 0.0, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .col = .{ 4.0, 2.0, 1.0, 1 } },
        .{ .pos = .{ -1, 1, 0, 1 }, .col = .{ 0.0, 0.0, 0.0, 1 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&verts) });
    defer ctx.dev.destroy(vbuf);

    var rt = try fw.RenderTarget.init(ctx.dev, 64, 32, .rgba16f, null);
    defer rt.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "03_hdr_surface");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 6 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var raw: [64 * 32 * 4]f16 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, std.mem.sliceAsBytes(&raw), .{});
    const left_r: f32 = @floatCast(raw[(16 * 64 + 1) * 4]);
    const right_r: f32 = @floatCast(raw[(16 * 64 + 62) * 4]);
    try std.testing.expect(left_r < 0.25 and right_r > 3.5);
}

/// Standalone `custom_backend`: demonstrates explicit caller-owned backend bootstrap (both
/// caller-owned Vulkan handles via `gpu.vulkan.Context` and custom `.dummy` backend).
pub fn runCustomBackend(ctx: *fw.ExampleContext) !void {
    // 1. Custom dummy backend device
    var dummy = try gpu.Device.init(ctx.alloc, .{ .backend = .dummy });
    defer dummy.deinit();
    try std.testing.expectEqual(gpu.Backend.dummy, dummy.backend());
    const dbuf = try dummy.createBuffer(.{ .data = "custom-backend-ok" });
    defer dummy.destroy(dbuf);
    try std.testing.expectEqual(gpu.ResourceState.valid, dummy.state(dbuf));

    // 2. Explicit caller-owned Vulkan context wrapped in gpu.Device
    var vk_ctx = try gpu.vulkan.Context.init(.headless, .any);
    defer vk_ctx.deinit();
    var custom_dev = try gpu.Device.init(ctx.alloc, .{ .backend = vk_ctx.device_options(), .validation = .report });
    defer custom_dev.deinit();
    try std.testing.expectEqual(gpu.Backend.vulkan, custom_dev.backend());

    var shd = try custom_dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.collatz, .{ .label = "custom-vk" }, null);
    defer shd.deinit(&custom_dev);
    const pip = try custom_dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer custom_dev.destroy(pip);
    var vals: [64]u32 = @splat(1);
    vals[0] = 27;
    const buf = try custom_dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&vals) });
    defer custom_dev.destroy(buf);
    const view = try custom_dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer custom_dev.destroy(view);
    var pass = custom_dev.beginComputePass("custom");
    pass.setPipeline(pip);
    pass.setBindings(.{ .views = &.{view} });
    pass.dispatch(1, 1, 1);
    pass.end();
    custom_dev.commit();
    var out: [64]u32 = @splat(0);
    try custom_dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out));
    try std.testing.expectEqual(@as(u32, 111), out[0]); // Collatz(27) == 111
}

/// `hello_triangle`: red triangle on a green background rendered on Vulkan.
pub fn runHelloTriangle(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    try ctx.checkUniformAbi(shared.ColorUniforms, &fw.Shaders.color_fs, 0, 0);

    const shd = try fw.createColorShader(ctx.dev, "hello-tri");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const tri = [_]fw.ColorVert{
        .{ .pos = .{ 0.0, 0.6, 0, 1 }, .col = .{ 1, 0, 0, 1 } },
        .{ .pos = .{ -0.6, -0.6, 0, 1 }, .col = .{ 1, 0, 0, 1 } },
        .{ .pos = .{ 0.6, -0.6, 0, 1 }, .col = .{ 1, 0, 0, 1 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
    defer ctx.dev.destroy(vbuf);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "hello_triangle");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 1, 0, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("hello_triangle", w, h, &pixels);
    // Center is red triangle, corner is green background.
    try fw.expectPixelNear(&pixels, w, w / 2, h / 2, 255, 0, 0, 2);
    try fw.expectPixelNear(&pixels, w, 2, 2, 0, 255, 0, 2);
}

/// `hello_windows`: drives 3 independent surfaces/render targets with distinct clear colors in one frame.
pub fn runHelloWindows(ctx: *fw.ExampleContext) !void {
    const clears = [3][4]f32{
        .{ 0.8, 0.1, 0.1, 1.0 },
        .{ 0.1, 0.8, 0.2, 1.0 },
        .{ 0.1, 0.2, 0.9, 1.0 },
    };
    const expected = [3][3]i32{
        .{ 204, 26, 26 },
        .{ 26, 204, 51 },
        .{ 26, 51, 230 },
    };
    var targets: [3]fw.RenderTarget = undefined;
    for (0..3) |i| targets[i] = try fw.RenderTarget.init(ctx.dev, 32, 32, .rgba8, null);
    defer for (&targets) |*rt| rt.deinit(ctx.dev);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "hello_windows");
    defer enc.deinit();
    for (0..3) |i| {
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{targets[i].view} } },
            .colors = &.{.{ .load = .{ .clear = clears[i] }, .store = .store }},
        });
        try rp.end();
    }
    try ctx.submitAndWait(&enc);

    var px: [32 * 32 * 4]u8 = @splat(0);
    for (0..3) |i| {
        try ctx.dev.readImage(targets[i].image, .{}, &px, .{});
        try fw.expectPixelNear(&px, 32, 16, 16, expected[i][0], expected[i][1], expected[i][2], 2);
    }
}

/// `uniform_values`: uniform-buffer-driven Mandelbrot set across two distinct zoom levels.
pub fn runUniformValues(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    try ctx.checkUniformAbi(shared.MandelbrotUniforms, &fw.Shaders.mandelbrot_fs, 0, 0);

    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.fullscreen_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.mandelbrot_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{.{
            .slot = 0,
            .stage = .fragment,
            .size = @sizeOf(shared.MandelbrotUniforms),
            .bindings = .{ .spirv = 0 },
        }},
        .label = "uniform-values",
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

    var frame0: [w * h * 4]u8 = @splat(0);
    var frame1: [w * h * 4]u8 = @splat(0);
    const zooms = [2]f32{ 0.75, 2.5 };
    for (zooms, 0..) |zoom, fi| {
        const u = shared.MandelbrotUniforms{
            .view = .{ @floatFromInt(w), @floatFromInt(h), -0.5, 0.0 },
            .ctrl = .{ zoom, 48.0, 0.0, 0.0 },
        };
        var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "uniform_values");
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
        try ctx.dev.readImage(rt.image, .{}, if (fi == 0) &frame0 else &frame1, .{});
    }
    try ctx.maybeSavePpm("uniform_values", w, h, &frame0);
    // Zooming changes rendered pixels visibly while keeping center bulb dark.
    try std.testing.expect(!std.mem.eql(u8, &frame0, &frame1));
    try std.testing.expectEqual(@as(u8, 0), frame0[(h / 2 * w + w / 2) * 4]);
}

/// `multiple_render_targets`: single fragment shader writes simultaneously to 2 color targets.
pub fn runMultipleRenderTargets(ctx: *fw.ExampleContext) !void {
    const w: u32 = 32;
    const h: u32 = 32;
    const shd = try ctx.dev.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = &fw.Shaders.color_vs }, .entry = "main" },
            .fragment = .{ .code = .{ .bytecode = &fw.Shaders.mrt_fs }, .entry = "main" },
        } },
        .uniform_blocks = &.{.{ .slot = 0, .stage = .fragment, .size = @sizeOf(shared.ColorUniforms), .bindings = .{ .spirv = 0 } }},
        .label = "mrt",
    });
    defer ctx.dev.destroy(shd);

    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{ .{ .format = .rgba8 }, .{ .format = .rgba8 } },
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const tri = [_]fw.ColorVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .col = .{ 0.2, 0.8, 0.4, 1 } },
        .{ .pos = .{ 3, -1, 0, 1 }, .col = .{ 0.2, 0.8, 0.4, 1 } },
        .{ .pos = .{ -1, 3, 0, 1 }, .col = .{ 0.2, 0.8, 0.4, 1 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
    defer ctx.dev.destroy(vbuf);

    var rt0 = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt0.deinit(ctx.dev);
    var rt1 = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt1.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "multiple_render_targets");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{ rt0.view, rt1.view } } },
        .colors = &.{
            .{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store },
            .{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store },
        },
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var px0: [w * h * 4]u8 = @splat(0);
    var px1: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt0.image, .{}, &px0, .{});
    try ctx.dev.readImage(rt1.image, .{}, &px1, .{});
    // Target 0 has (51, 204, 102), Target 1 has exact complement (204, 51, 153).
    try fw.expectPixelNear(&px0, w, 16, 16, 51, 204, 102, 2);
    try fw.expectPixelNear(&px1, w, 16, 16, 204, 51, 153, 2);
}

/// `render_to_texture`: offscreen screenshot render pass + full readback verification.
pub fn runRenderToTexture(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    const shd = try fw.createColorShader(ctx.dev, "rtt");
    defer ctx.dev.destroy(shd);
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const tri = [_]fw.ColorVert{
        .{ .pos = .{ 0.0, 0.8, 0, 1 }, .col = .{ 1, 0.1, 0.2, 1 } },
        .{ .pos = .{ -0.8, -0.7, 0, 1 }, .col = .{ 0.1, 1, 0.3, 1 } },
        .{ .pos = .{ 0.8, -0.7, 0, 1 }, .col = .{ 0.2, 0.3, 1, 1 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
    defer ctx.dev.destroy(vbuf);
    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "render_to_texture");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.05, 0.1, 1 } }, .store = .store }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("render_to_texture", w, h, &pixels);
    try std.testing.expect(fw.countDistinctPixels(&pixels, 13, 13, 26, 15) > 500);
}

/// `msaa_line`: 4x MSAA line rendering resolved via hardware resolve attachment to single-sample target.
pub fn runMsaaLine(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    const shd = try fw.createColorShader(ctx.dev, "msaa-line");
    defer ctx.dev.destroy(shd);

    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .primitive = .lines,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
        .sample_count = 4,
    });
    defer ctx.dev.destroy(pip);

    // Fan of angled lines radiating from center
    var lines: [16 * 2]fw.ColorVert = undefined;
    for (0..16) |i| {
        const ang = @as(f32, @floatFromInt(i)) * (std.math.pi * 2.0 / 16.0) + 0.17;
        lines[i * 2 + 0] = .{ .pos = .{ 0, 0, 0, 1 }, .col = .{ 1, 1, 1, 1 } };
        lines[i * 2 + 1] = .{ .pos = .{ @cos(ang) * 0.9, @sin(ang) * 0.9, 0, 1 }, .col = .{ 1, 1, 1, 1 } };
    }
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&lines) });
    defer ctx.dev.destroy(vbuf);

    const msaa_img = try ctx.dev.createImage(.{
        .usage = .{ .color_attachment = true },
        .width = w,
        .height = h,
        .format = .rgba8,
        .sample_count = 4,
    });
    defer ctx.dev.destroy(msaa_img);
    const msaa_view = try ctx.dev.createView(.{ .color_attachment = .{ .image = msaa_img } });
    defer ctx.dev.destroy(msaa_view);

    const res_img = try ctx.dev.createImage(.{
        .usage = .{ .resolve_attachment = true, .copy_src = true },
        .width = w,
        .height = h,
        .format = .rgba8,
        .sample_count = 1,
    });
    defer ctx.dev.destroy(res_img);
    const res_view = try ctx.dev.createView(.{ .resolve_attachment = .{ .image = res_img } });
    defer ctx.dev.destroy(res_view);

    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };
    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "msaa_line");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{msaa_view}, .resolves = &.{res_view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .dont_care }},
    });
    try rp.setPipeline(pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 32 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(res_img, .{}, &pixels, .{});
    try ctx.maybeSavePpm("msaa_line", w, h, &pixels);
    // Hardware 4x MSAA resolve yields intermediate anti-aliased edge values (between 10 and 245).
    var partial_coverage: usize = 0;
    for (0..w * h) |i| {
        if (pixels[i * 4] > 10 and pixels[i * 4] < 245) partial_coverage += 1;
    }
    try std.testing.expect(partial_coverage > 20);
}

/// `srgb_blend`: compares linear vs gamma-encoded alpha blending of 50% white over black.
pub fn runSrgbBlend(ctx: *fw.ExampleContext) !void {
    const w: u32 = 32;
    const h: u32 = 32;
    const shd = try fw.createColorShader(ctx.dev, "srgb-blend");
    defer ctx.dev.destroy(shd);

    const blend: gpu.Blend = .{
        .src_rgb = .src_alpha,
        .dst_rgb = .one_minus_src_alpha,
        .src_alpha = .one,
        .dst_alpha = .one_minus_src_alpha,
    };
    const pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8, .blend = blend }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip);

    const quad = [_]fw.ColorVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .col = .{ 0.5, 0.5, 0.5, 0.5 } },
        .{ .pos = .{ 3, -1, 0, 1 }, .col = .{ 0.5, 0.5, 0.5, 0.5 } },
        .{ .pos = .{ -1, 3, 0, 1 }, .col = .{ 0.5, 0.5, 0.5, 0.5 } },
    };
    const vbuf = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&quad) });
    defer ctx.dev.destroy(vbuf);

    var rt_lin = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt_lin.deinit(ctx.dev);
    var rt_srgb = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt_srgb.deinit(ctx.dev);

    const u_lin: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 }, .params = .{ 0, 0, 0, 0 } };
    const u_srgb: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 }, .params = .{ 1, 0, 0, 0 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "srgb_blend");
    defer enc.deinit();
    for ([_]struct { view: gpu.View, u: shared.ColorUniforms }{
        .{ .view = rt_lin.view, .u = u_lin },
        .{ .view = rt_srgb.view, .u = u_srgb },
    }) |pass_cfg| {
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{pass_cfg.view} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        });
        try rp.setPipeline(pip);
        try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
        try rp.setUniforms(0, &pass_cfg.u);
        try rp.draw(.{ .count = 3 });
        try rp.end();
    }
    try ctx.submitAndWait(&enc);

    var lin_px: [w * h * 4]u8 = @splat(0);
    var srgb_px: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt_lin.image, .{}, &lin_px, .{});
    try ctx.dev.readImage(rt_srgb.image, .{}, &srgb_px, .{});
    // Linear 0.5*0.5 = 0.25 (~64), sRGB sqrt(0.5)*0.5 = 0.353 (~90).
    try std.testing.expect(srgb_px[0] > lin_px[0] + 15);
}

/// `stencil_triangles`: two-pipeline stencil mask pass (write ref=1 on inner mask, test equal on outer triangle).
pub fn runStencilTriangles(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;
    const shd = try fw.createColorShader(ctx.dev, "stencil-tri");
    defer ctx.dev.destroy(shd);

    // Mask pipeline writes stencil=1 (color write masked off)
    const mask_pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8, .write_mask = .none }},
        .depth = .{ .format = .depth_stencil },
        .stencil = .{
            .enabled = true,
            .front = .{ .compare = .always, .pass = .replace },
            .back = .{ .compare = .always, .pass = .replace },
            .read_mask = 0xff,
            .write_mask = 0xff,
            .ref = 1,
        },
    });
    defer ctx.dev.destroy(mask_pip);

    // Outer pipeline draws ONLY where stencil == 1
    const outer_pip = try ctx.dev.createPipeline(.{
        .shader = shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .depth_stencil },
        .stencil = .{
            .enabled = true,
            .front = .{ .compare = .equal, .pass = .keep },
            .back = .{ .compare = .equal, .pass = .keep },
            .read_mask = 0xff,
            .write_mask = 0x00,
            .ref = 1,
        },
    });
    defer ctx.dev.destroy(outer_pip);

    const inner_mask = [_]fw.ColorVert{
        .{ .pos = .{ 0.0, 0.4, 0, 1 }, .col = .{ 1, 1, 1, 1 } },
        .{ .pos = .{ -0.4, -0.4, 0, 1 }, .col = .{ 1, 1, 1, 1 } },
        .{ .pos = .{ 0.4, -0.4, 0, 1 }, .col = .{ 1, 1, 1, 1 } },
    };
    const outer_tri = [_]fw.ColorVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .col = .{ 0.9, 0.2, 0.8, 1 } },
        .{ .pos = .{ 3, -1, 0, 1 }, .col = .{ 0.9, 0.2, 0.8, 1 } },
        .{ .pos = .{ -1, 3, 0, 1 }, .col = .{ 0.9, 0.2, 0.8, 1 } },
    };
    const vb_mask = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&inner_mask) });
    defer ctx.dev.destroy(vb_mask);
    const vb_outer = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&outer_tri) });
    defer ctx.dev.destroy(vb_outer);

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, .depth_stencil);
    defer rt.deinit(ctx.dev);
    const u: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "stencil_triangles");
    defer enc.deinit();
    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view}, .depth_stencil = rt.depth_view } },
        .colors = &.{.{ .load = .{ .clear = .{ 0.05, 0.1, 0.2, 1 } }, .store = .store }},
        .stencil = .{ .load = .{ .clear = 0 }, .store = .store },
    });
    try rp.setPipeline(mask_pip);
    try rp.setStencilReference(1);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_mask }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });

    try rp.setPipeline(outer_pip);
    try rp.setStencilReference(1);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_outer }} });
    try rp.setUniforms(0, &u);
    try rp.draw(.{ .count = 3 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("stencil_triangles", w, h, &pixels);
    // Center is inside stencil mask (magenta), corners are outside (dark blue).
    try fw.expectPixelNear(&pixels, w, w / 2, h / 2, 230, 51, 204, 3);
    try fw.expectPixelNear(&pixels, w, 4, 4, 13, 26, 51, 3);
}

/// `error_scope`: demonstrates nested ErrorScopeStack filtering, bubbling, and uncaptured handler.
pub fn runErrorScope(ctx: *fw.ExampleContext) !void {
    const State = struct {
        var uncaptured_hits: u32 = 0;
        fn onUncaptured(_: gpu.ErrorFilter, _: []const u8, _: ?*anyopaque) void {
            uncaptured_hits += 1;
        }
    };
    State.uncaptured_hits = 0;

    var scopes = gpu.ErrorScopeStack.init(ctx.alloc);
    defer scopes.deinit();
    scopes.setUncapturedErrorHandler(State.onUncaptured, null);

    try scopes.push(.validation);
    try scopes.push(.out_of_memory);
    // Validation error skips inner OOM scope and is captured by outer validation scope.
    scopes.record(.validation, "intentional invalid buffer usage in error_scope example");
    const inner = try scopes.pop();
    try std.testing.expect(inner == null);
    var outer = try scopes.pop();
    try std.testing.expect(outer != null);
    defer outer.?.deinit(ctx.alloc);
    try std.testing.expectEqual(gpu.ErrorFilter.validation, outer.?.kind);

    // Unscoped error delivers to uncaptured handler.
    scopes.record(.internal, "uncaptured internal test");
    try std.testing.expectEqual(@as(u32, 1), State.uncaptured_hits);
}

/// `conservative_raster`: renders thin triangles into a low-res 16x16 target and upscales to 64x64.
pub fn runConservativeRaster(ctx: *fw.ExampleContext) !void {
    const shd_col = try fw.createColorShader(ctx.dev, "cons-lowres");
    defer ctx.dev.destroy(shd_col);
    const pip_low = try ctx.dev.createPipeline(.{
        .shader = shd_col,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float4 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip_low);

    const tri = [_]fw.ColorVert{
        .{ .pos = .{ 0.0, 0.85, 0, 1 }, .col = .{ 1, 0.2, 0.1, 1 } },
        .{ .pos = .{ -0.8, -0.7, 0, 1 }, .col = .{ 1, 0.7, 0.1, 1 } },
        .{ .pos = .{ 0.8, -0.7, 0, 1 }, .col = .{ 0.2, 0.9, 0.4, 1 } },
    };
    const vb_tri = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
    defer ctx.dev.destroy(vb_tri);

    var low_rt = try fw.RenderTarget.init(ctx.dev, 16, 16, .rgba8, null);
    defer low_rt.deinit(ctx.dev);
    const low_tex_view = try ctx.dev.createView(.{ .texture = .{ .image = low_rt.image } });
    defer ctx.dev.destroy(low_tex_view);
    const smp = try ctx.dev.createSampler(.{ .min_filter = .nearest, .mag_filter = .nearest });
    defer ctx.dev.destroy(smp);

    const shd_up = try fw.createMvpTexShader(ctx.dev, "cons-upscale");
    defer ctx.dev.destroy(shd_up);
    const pip_up = try ctx.dev.createPipeline(.{
        .shader = shd_up,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(pip_up);

    const quad = [_]fw.TexVert{
        .{ .pos = .{ -1, -1, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 1, -1, 0, 1 }, .uv = .{ 1, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -1, -1, 0, 1 }, .uv = .{ 0, 1 } },
        .{ .pos = .{ 1, 1, 0, 1 }, .uv = .{ 1, 0 } },
        .{ .pos = .{ -1, 1, 0, 1 }, .uv = .{ 0, 0 } },
    };
    const vb_quad = try ctx.dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&quad) });
    defer ctx.dev.destroy(vb_quad);

    var hi_rt = try fw.RenderTarget.init(ctx.dev, 64, 64, .rgba8, null);
    defer hi_rt.deinit(ctx.dev);

    const uc: shared.ColorUniforms = .{ .tint = .{ 1, 1, 1, 1 } };
    const uu: shared.MvpUniforms = .{ .mvp = fw.mat4Identity(), .tint = .{ 1, 1, 1, 1 }, .uv_xform = .{ 1, 1, 0, 0 } };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "conservative_raster");
    defer enc.deinit();
    var rp1 = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{low_rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp1.setPipeline(pip_low);
    try rp1.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_tri }} });
    try rp1.setUniforms(0, &uc);
    try rp1.draw(.{ .count = 3 });
    try rp1.end();

    var rp2 = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{hi_rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp2.setPipeline(pip_up);
    try rp2.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vb_quad }}, .views = &.{low_tex_view}, .samplers = &.{smp} });
    try rp2.setUniforms(0, &uu);
    try rp2.setUniforms(1, &uu);
    try rp2.draw(.{ .count = 6 });
    try rp2.end();
    try ctx.submitAndWait(&enc);

    var pixels: [64 * 64 * 4]u8 = @splat(0);
    try ctx.dev.readImage(hi_rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("conservative_raster", 64, 64, &pixels);
    try std.testing.expect(fw.countDistinctPixels(&pixels, 0, 0, 0, 10) > 800);
}
