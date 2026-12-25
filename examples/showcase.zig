//! Comprehensive executable showcase covering:
//! - Owned `Instance` / `Adapter` / `OwnedDevice` / `Queue` lifecycle
//! - Pure-Zig WGSL -> SPIR-V compilation (compute + vertex + fragment)
//! - Per-frame transient uniform & buffer upload (`writeBuffer`)
//! - Multi-frame animation loop (8 frames) with mixed compute -> render passes
//! - Per-frame offscreen pixel readback verified against an exact mathematical oracle
const std = @import("std");
const gpu = @import("gpu");

const anim_compute_wgsl =
    \\struct Params { frame_r: f32, frame_g: f32, frame_b: f32, pad: f32, };
    \\struct ColorOut { rgba: vec4<f32>, };
    \\@group(0) @binding(0) var<uniform> params: Params;
    \\@group(1) @binding(0) var<storage, read_write> color_out: ColorOut;
    \\@compute @workgroup_size(1, 1, 1)
    \\fn main() {
    \\    color_out.rgba = vec4<f32>(params.frame_r, params.frame_g, params.frame_b, 1.0);
    \\}
;

const showcase_vs_wgsl =
    \\@vertex
    \\fn vs_main(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> {
    \\    return vec4<f32>(pos.x, pos.y, 0.0, 1.0);
    \\}
;

const showcase_fs_wgsl =
    \\struct Tint { color: vec4<f32>, };
    \\@group(0) @binding(0) var<uniform> tint: Tint;
    \\@fragment
    \\fn fs_main() -> @location(0) vec4<f32> {
    \\    return tint.color;
    \\}
;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-showcase" });
    defer inst.deinit();
    const hw = try inst.requestAdapter(.{ .power_preference = .high_performance });
    var owned = try hw.requestDevice(alloc, .{ .label = "showcase", .validation = .report }, null);
    defer owned.deinit();

    // Compile all 3 shaders through the pure-Zig WGSL->SPIR-V compiler.
    var comp_shd = try owned.device.createComputeShaderFromWgsl(alloc, anim_compute_wgsl, .{}, &.{}, null, null);
    defer comp_shd.deinit(&owned.device);
    const comp_pip = try owned.device.createPipeline(.{ .shader = comp_shd.shader, .compute = true });
    defer owned.device.destroy(comp_pip);

    const vs_spv = try gpu.shader.compileToSpirv(alloc, showcase_vs_wgsl, .wgsl, .vertex, &.{}, .default_core, null);
    defer alloc.free(vs_spv);
    const fs_spv = try gpu.shader.compileToSpirv(alloc, showcase_fs_wgsl, .wgsl, .fragment, &.{}, .default_core, null);
    defer alloc.free(fs_spv);

    const gfx_shd = try owned.device.createShader(.{
        .stages = .{ .render = .{
            .vertex = .{ .code = .{ .bytecode = vs_spv }, .entry = "vs_main" },
            .fragment = .{ .code = .{ .bytecode = fs_spv }, .entry = "fs_main" },
        } },
        .uniform_blocks = &.{.{ .slot = 0, .stage = .fragment, .size = 16, .bindings = .{ .spirv = 0 } }},
    });
    defer owned.device.destroy(gfx_shd);
    const gfx_pip = try owned.device.createPipeline(.{
        .shader = gfx_shd,
        .vertex_attrs = &.{.{ .format = .float2 }},
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer owned.device.destroy(gfx_pip);

    // Fullscreen triangle vertex buffer uploaded via transient write each frame (demonstrates upload).
    const vbuf = try owned.device.createBuffer(.{
        .usage = .{ .vertex = true, .writes = .transient },
        .size = 6 * @sizeOf(f32),
    });
    defer owned.device.destroy(vbuf);

    var zero_color: [4]f32 = .{ 0, 0, 0, 0 };
    const color_buf = try owned.device.createBuffer(.{
        .usage = .{ .storage = true, .copy_src = true },
        .data = std.mem.sliceAsBytes(&zero_color),
    });
    defer owned.device.destroy(color_buf);
    const color_view = try owned.device.createView(.{ .storage_buffer = .{ .buffer = color_buf } });
    defer owned.device.destroy(color_view);

    const rt = try owned.device.createImage(.{
        .usage = .{ .color_attachment = true, .copy_src = true },
        .width = 32,
        .height = 32,
        .format = .rgba8,
    });
    defer owned.device.destroy(rt);
    const rt_view = try owned.device.createView(.{ .color_attachment = .{ .image = rt } });
    defer owned.device.destroy(rt_view);

    const tri = [6]f32{ -1.0, -1.0, 3.0, -1.0, -1.0, 3.0 };
    var pixels: [32 * 32 * 4]u8 = undefined;

    // 8-frame animated loop: transient upload -> compute pass -> render pass -> readback verification.
    const num_frames: usize = 8;
    for (0..num_frames) |frame| {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(num_frames - 1));
        const r = t;
        const g = 1.0 - t;
        const b: f32 = 0.5;

        // Per-frame transient vertex upload.
        owned.queue.writeBuffer(vbuf, 0, std.mem.sliceAsBytes(&tri));

        var enc = try owned.createCommandEncoder(alloc, "showcase-frame");
        defer enc.deinit();

        // Compute pass computes animated color into storage buffer.
        const params = [4]f32{ r, g, b, 0.0 };
        var cp = try enc.beginComputePass("animate");
        try cp.setPipeline(comp_pip);
        try cp.setBindings(.{ .views = &.{color_view} });
        try cp.setUniforms(0, &params);
        try cp.dispatchWorkgroups(1, 1, 1);
        try cp.end();

        // Render pass renders animated frame to 32x32 offscreen RGBA8 target.
        const tint = [4]f32{ r, g, b, 1.0 };
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{rt_view} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        });
        try rp.setPipeline(gfx_pip);
        try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
        try rp.setUniforms(0, &tint);
        try rp.draw(.{ .count = 3 });
        try rp.end();

        var cb = try enc.finish();
        defer cb.deinit();
        var list = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&list);
        owned.waitIdle();

        // Verify compute output buffer AND rendered pixels match exact oracle.
        var comp_rgba: [4]f32 = undefined;
        try owned.device.readBuffer(color_buf, 0, std.mem.sliceAsBytes(&comp_rgba));
        try std.testing.expectApproxEqAbs(r, comp_rgba[0], 1e-5);
        try std.testing.expectApproxEqAbs(g, comp_rgba[1], 1e-5);
        try std.testing.expectApproxEqAbs(b, comp_rgba[2], 1e-5);

        try owned.device.readImage(rt, .{}, &pixels, .{});
        const er: i32 = @intFromFloat(@round(r * 255.0));
        const eg: i32 = @intFromFloat(@round(g * 255.0));
        const eb: i32 = @intFromFloat(@round(b * 255.0));
        for (0..32 * 32) |px| {
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 0]) - er) <= 1);
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 1]) - eg) <= 1);
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 2]) - eb) <= 1);
            try std.testing.expectEqual(@as(u8, 255), pixels[px * 4 + 3]);
        }
    }

    std.debug.print("PASS: Showcase verified {d} animated frames (upload + compute + render + readback) on {s}\n", .{ num_frames, hw.getInfo().nameSlice() });
}
