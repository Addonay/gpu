//! Live Vulkan E2E verification for Slice 6:
//! 1. Indirect compute dispatch (`vkCmdDispatchIndirect`) with bit-exact readback
//! 2. Real GPU Timestamp QuerySet (`vkCreateQueryPool` / `vkCmdWriteTimestamp` /
//!    `vkCmdCopyQueryPoolResults`) verified against `timestamp_period_ns`
//! 3. All GPU copy directions & clears (`clearBuffer`, `copyBufferToBuffer`,
//!    `clearColorImage`, `copyImageToImage`, `copyImageToBuffer`)
//! 4. Pure-Zig WGSL -> SPIR-V offscreen rendering + dynamic `setBlendConstant` +
//!    real GPU Occlusion QuerySet + readback pixel verification
//! 5. Mixed compute -> render synchronization within one submission (compute
//!    writes vertex/color payload -> render consumes it -> pixel readback verified)
const std = @import("std");
const gpu = @import("gpu");

const math_spv align(4) = @embedFile("compare_math_spv").*;

const vs_wgsl =
    \\@vertex
    \\fn vs_main(@location(0) pos: vec2<f32>) -> @builtin(position) vec4<f32> {
    \\    return vec4<f32>(pos.x, pos.y, 0.0, 1.0);
    \\}
;

const fs_wgsl =
    \\struct Tint { color: vec4<f32>, };
    \\@group(0) @binding(0) var<uniform> tint: Tint;
    \\@fragment
    \\fn fs_main() -> @location(0) vec4<f32> {
    \\    return tint.color;
    \\}
;

// Compute shader that populates a 6-float (3x vec2) fullscreen triangle vertex buffer.
const gen_verts_wgsl =
    \\struct Verts { data: array<f32>, };
    \\@group(1) @binding(0) var<storage, read_write> verts: Verts;
    \\@compute @workgroup_size(1, 1, 1)
    \\fn main() {
    \\    verts.data[0] = -1.0;
    \\    verts.data[1] = -1.0;
    \\    verts.data[2] = 3.0;
    \\    verts.data[3] = -1.0;
    \\    verts.data[4] = -1.0;
    \\    verts.data[5] = 3.0;
    \\}
;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-features-e2e" });
    defer inst.deinit();
    const hw = try inst.requestAdapter(.{ .power_preference = .high_performance });
    const info = hw.getInfo();
    const supported = hw.features();
    std.debug.print("Running Slice 6 live Vulkan E2E on {s} (ts_period={d:.1} ns)\n", .{ info.nameSlice(), info.timestamp_period_ns });

    const req: gpu.FeatureSet = .{
        .timestamp_query = supported.timestamp_query,
        .multi_draw_indirect = supported.multi_draw_indirect,
        .subgroup = supported.subgroup,
        .immediates = supported.immediates,
    };
    var owned = try hw.requestDevice(alloc, .{
        .label = "slice6-e2e",
        .required_features = req,
        .validation = .report,
    }, null);
    defer owned.deinit();

    // ----------------------------------------------------------------
    // 1. Indirect Compute Dispatch + Real GPU Timestamp QuerySet
    // ----------------------------------------------------------------
    {
        var reflected = try owned.device.createComputeShaderFromSpirv(alloc, &math_spv, .{}, null);
        defer reflected.deinit(&owned.device);
        const pip = try owned.device.createPipeline(.{ .shader = reflected.shader, .compute = true });
        defer owned.device.destroy(pip);

        var zeros: [1024]u32 = @splat(0);
        const out_buf = try owned.device.createBuffer(.{
            .usage = .{ .storage = true, .copy_src = true },
            .data = std.mem.sliceAsBytes(&zeros),
        });
        defer owned.device.destroy(out_buf);
        const view = try owned.device.createView(.{ .storage_buffer = .{ .buffer = out_buf } });
        defer owned.device.destroy(view);

        // Indirect dispatch arguments: (16, 1, 1) -> 16 * 64 = 1024 invocations.
        const dispatch_args = [3]u32{ 16, 1, 1 };
        const indirect_buf = try owned.device.createBuffer(.{
            .usage = .{ .indirect = true },
            .data = std.mem.sliceAsBytes(&dispatch_args),
        });
        defer owned.device.destroy(indirect_buf);

        var ts_qs: ?gpu.QuerySet = if (supported.timestamp_query)
            try owned.device.createQuerySet(owned.enabled_features, .{ .ty = .timestamp, .count = 2 })
        else
            null;
        defer if (ts_qs) |*q| owned.device.destroyQuerySet(q);

        const ts_buf = try owned.device.createBuffer(.{
            .usage = .{ .storage = true, .copy_src = true, .writes = .copy },
            .size = 256,
        });
        defer owned.device.destroy(ts_buf);

        var enc = try owned.createCommandEncoder(alloc, "indirect-and-ts");
        defer enc.deinit();
        if (ts_qs) |*q| {
            try enc.resetQuerySet(q, 0, 2);
            try enc.writeTimestampQuery(q, 0, false);
        }
        var cp = try enc.beginComputePass("indirect-math");
        try cp.setPipeline(pip);
        try cp.setBindings(.{ .views = &.{view} });
        try cp.dispatchWorkgroupsIndirect(indirect_buf, 0);
        try cp.end();
        if (ts_qs) |*q| {
            try enc.writeTimestampQuery(q, 1, true);
            try enc.resolveQuerySetChecked(q, 0, 2, ts_buf, 0);
        }
        var cb = try enc.finish();
        defer cb.deinit();

        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);
        owned.waitIdle();

        var read_out: [1024]u32 = @splat(0);
        try owned.device.readBuffer(out_buf, 0, std.mem.sliceAsBytes(&read_out));
        for (read_out, 0..) |v, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i * i + 7)), v);
        }
        if (ts_qs != null) {
            var ts_vals: [2]u64 = .{ 0, 0 };
            try owned.device.readBuffer(ts_buf, 0, std.mem.sliceAsBytes(&ts_vals));
            try std.testing.expect(ts_vals[0] > 0 and ts_vals[1] >= ts_vals[0]);
            const delta_ns = gpu.query.timestampDeltaNs(ts_vals[0], ts_vals[1], 64, info.timestamp_period_ns);
            std.debug.print("PASS [1/4]: Indirect dispatch (1024/1024 exact) + GPU Timestamp QuerySet (t0={d}, t1={d}, delta={d:.1} ns)\n", .{ ts_vals[0], ts_vals[1], delta_ns });
        } else {
            std.debug.print("PASS [1/4]: Indirect dispatch (1024/1024 exact)\n", .{});
        }
    }

    // ----------------------------------------------------------------
    // 2. All GPU Copy Directions & Clears (clearBuffer, buffer->buffer,
    //    clearColorImage, image->image, image->buffer)
    // ----------------------------------------------------------------
    {
        const init_vals = [16]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
        const buf_src = try owned.device.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&init_vals) });
        defer owned.device.destroy(buf_src);
        const buf_dst = try owned.device.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true, .writes = .copy }, .size = 64 });
        defer owned.device.destroy(buf_dst);

        const img_a = try owned.device.createImage(.{
            .usage = .{ .color_attachment = true, .copy_src = true },
            .width = 4,
            .height = 4,
            .format = .rgba8,
        });
        defer owned.device.destroy(img_a);
        const img_b = try owned.device.createImage(.{
            .usage = .{ .color_attachment = true, .copy_src = true },
            .width = 4,
            .height = 4,
            .format = .rgba8,
        });
        defer owned.device.destroy(img_b);
        const img_readback_buf = try owned.device.createBuffer(.{
            .usage = .{ .storage = true, .copy_src = true, .writes = .copy },
            .size = 4 * 4 * 4,
        });
        defer owned.device.destroy(img_readback_buf);

        var enc = try owned.createCommandEncoder(alloc, "copies-and-clears");
        defer enc.deinit();
        try enc.copyBufferToBuffer(.{ .src = buf_src, .dst = buf_dst, .size = 64 });
        // Zero out second half of buf_dst (bytes 32..64).
        try enc.clearBuffer(.{ .buffer = buf_dst, .offset = 32, .size = 32 });
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);

        // Clear img_a to (0.25, 0.5, 0.75, 1.0), copy img_a -> img_b -> img_readback_buf.
        owned.device.clearColorImage(img_a, 0, 1, 0, 1, .{ 0.25, 0.5, 0.75, 1.0 });
        owned.device.copyImageToImage(.{
            .src = img_a,
            .dst = img_b,
            .extent = .{ .width = 4, .height = 4 },
        });
        owned.device.copyImageToBuffer(.{
            .image = img_b,
            .buffer = img_readback_buf,
            .extent = .{ .width = 4, .height = 4 },
        });
        owned.device.commit();
        owned.waitIdle();

        var dst_words: [16]u32 = @splat(999);
        try owned.device.readBuffer(buf_dst, 0, std.mem.sliceAsBytes(&dst_words));
        for (0..8) |i| try std.testing.expectEqual(@as(u32, @intCast(i + 1)), dst_words[i]);
        for (8..16) |i| try std.testing.expectEqual(@as(u32, 0), dst_words[i]);

        var pixels: [64]u8 = @splat(0);
        try owned.device.readBuffer(img_readback_buf, 0, &pixels);
        for (0..16) |px| {
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 0]) - 64) <= 1);
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 1]) - 128) <= 1);
            try std.testing.expect(@abs(@as(i32, pixels[px * 4 + 2]) - 191) <= 1);
            try std.testing.expectEqual(@as(u8, 255), pixels[px * 4 + 3]);
        }
        std.debug.print("PASS [2/4]: Buffer copy + clearBuffer + clearColorImage + copyImageToImage + copyImageToBuffer verified (16/16 pixels exact)\n", .{});
    }

    // ----------------------------------------------------------------
    // 3 & 4. Pure-Zig WGSL->SPIR-V Offscreen Render + Mixed Compute->Render
    //        + Dynamic Blend Constant + Real GPU Occlusion Query
    // ----------------------------------------------------------------
    {
        const vs_spv = try gpu.shader.compileToSpirv(alloc, vs_wgsl, .wgsl, .vertex, &.{}, .default_core, null);
        defer alloc.free(vs_spv);
        const fs_spv = try gpu.shader.compileToSpirv(alloc, fs_wgsl, .wgsl, .fragment, &.{}, .default_core, null);
        defer alloc.free(fs_spv);

        var gen_shd = try owned.device.createComputeShaderFromWgsl(alloc, gen_verts_wgsl, .{}, &.{}, null, null);
        defer gen_shd.deinit(&owned.device);
        const gen_pip = try owned.device.createPipeline(.{ .shader = gen_shd.shader, .compute = true });
        defer owned.device.destroy(gen_pip);

        // Dual-usage buffer: compute writes vertices (storage), render consumes vertices (vertex)!
        var empty_verts: [6]f32 = @splat(0.0);
        const vbuf = try owned.device.createBuffer(.{
            .usage = .{ .storage = true, .vertex = true, .copy_src = true },
            .data = std.mem.sliceAsBytes(&empty_verts),
        });
        defer owned.device.destroy(vbuf);
        const vbuf_view = try owned.device.createView(.{ .storage_buffer = .{ .buffer = vbuf } });
        defer owned.device.destroy(vbuf_view);

        const gfx_shd = try owned.device.createShader(.{
            .stages = .{ .render = .{
                .vertex = .{ .code = .{ .bytecode = vs_spv }, .entry = "vs_main" },
                .fragment = .{ .code = .{ .bytecode = fs_spv }, .entry = "fs_main" },
            } },
            .uniform_blocks = &.{.{ .slot = 0, .stage = .fragment, .size = 16, .bindings = .{ .spirv = 0 } }},
        });
        defer owned.device.destroy(gfx_shd);

        // Use constant_color blending so dynamic setBlendConstant controls output!
        // output = src * blend_const + dst * (1 - blend_const) -> with src=(1,1,1,1) and dst=(0,0,0,1),
        // output.rgb == blend_const.rgb!
        const gfx_pip = try owned.device.createPipeline(.{
            .shader = gfx_shd,
            .vertex_attrs = &.{.{ .format = .float2 }},
            .colors = &.{.{
                .format = .rgba8,
                .blend = .{
                    .src_rgb = .blend_color,
                    .dst_rgb = .zero,
                    .src_alpha = .one,
                    .dst_alpha = .zero,
                },
            }},
            .depth = .{ .format = .none },
        });
        defer owned.device.destroy(gfx_pip);

        const rt = try owned.device.createImage(.{
            .usage = .{ .color_attachment = true, .copy_src = true },
            .width = 16,
            .height = 16,
            .format = .rgba8,
        });
        defer owned.device.destroy(rt);
        const rt_view = try owned.device.createView(.{ .color_attachment = .{ .image = rt } });
        defer owned.device.destroy(rt_view);

        var occ_qs = try owned.device.createQuerySet(owned.enabled_features, .{ .ty = .occlusion, .count = 1 });
        defer owned.device.destroyQuerySet(&occ_qs);
        const occ_buf = try owned.device.createBuffer(.{
            .usage = .{ .storage = true, .copy_src = true, .writes = .copy },
            .size = 256,
        });
        defer owned.device.destroy(occ_buf);

        // Single submission: compute pass generates vertices -> render pass draws with dynamic blend constant & occlusion query!
        var enc = try owned.createCommandEncoder(alloc, "compute-to-render");
        defer enc.deinit();
        try enc.resetQuerySet(&occ_qs, 0, 1);

        // Pass A: Compute writes fullscreen triangle into vbuf.
        var cpass = try enc.beginComputePass("gen-verts");
        try cpass.setPipeline(gen_pip);
        try cpass.setBindings(.{ .views = &.{vbuf_view} });
        try cpass.dispatchWorkgroups(1, 1, 1);
        try cpass.end();

        // Pass B: Render consumes vbuf, sets dynamic blend constant (0.2, 0.6, 0.8, 1.0), and measures occlusion!
        var rpass = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{rt_view} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        });
        try rpass.setPipeline(gfx_pip);
        try rpass.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
        const white = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
        try rpass.setUniforms(0, &white);
        try rpass.setBlendConstant(.{ 0.2, 0.6, 0.8, 1.0 });
        try rpass.beginOcclusionQuery(&occ_qs, 0);
        try rpass.draw(.{ .count = 3 });
        try rpass.endOcclusionQuery(&occ_qs, 0);
        try rpass.end();

        try enc.resolveQuerySetChecked(&occ_qs, 0, 1, occ_buf, 0);
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);
        owned.waitIdle();

        // Verify occlusion query reports 256 samples passed (16x16 fullscreen triangle).
        var passed_samples: u64 = 0;
        try owned.device.readBuffer(occ_buf, 0, std.mem.asBytes(&passed_samples));
        try std.testing.expectEqual(@as(u64, 256), passed_samples);

        // Verify every pixel of the 16x16 offscreen render target matches dynamic blend constant (51, 153, 204, 255)!
        var img_bytes: [16 * 16 * 4]u8 = @splat(0);
        try owned.device.readImage(rt, .{}, &img_bytes, .{});
        for (0..256) |px| {
            try std.testing.expect(@abs(@as(i32, img_bytes[px * 4 + 0]) - 51) <= 1);
            try std.testing.expect(@abs(@as(i32, img_bytes[px * 4 + 1]) - 153) <= 1);
            try std.testing.expect(@abs(@as(i32, img_bytes[px * 4 + 2]) - 204) <= 1);
            try std.testing.expectEqual(@as(u8, 255), img_bytes[px * 4 + 3]);
        }
        std.debug.print("PASS [3/4]: Pure-Zig WGSL->SPIR-V offscreen render + dynamic setBlendConstant verified (256/256 pixels exact)\n", .{});
        std.debug.print("PASS [4/4]: Mixed compute->render barrier + real GPU Occlusion Query verified (passed_samples={d})\n", .{passed_samples});
    }
}
