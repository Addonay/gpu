//! First-class native Zig shader verification suite (`zig build test-zig-shaders`):
//! 1. Native Zig compute shader (`examples/zig_shaders/math.zig`) compiled by Zig 0.17.1's
//!    `spirv32-vulkan` backend -> embedded -> reflected & Host-ABI verified -> executed
//!    directly on Vulkan WITHOUT intermediate IR round-trip -> compared bit-for-bit across
//!    all 1,024 outputs against both `compare/math.spv` (`math.comp`) and CPU oracle `i*i+7`.
//! 2. Native Zig compute shader (`examples/zig_shaders/affine_shared.zig`) sharing
//!    `shared.AffineParams` directly between CPU and GPU -> Host-vs-SPIR-V struct size
//!    & member offset ABI verification (positive & negative checks) -> verified on Vulkan.
//! 3. Native Zig vertex + fragment shader pair (`examples/zig_shaders/quad.zig`) sharing
//!    `shared.QuadUniforms` -> reflected & ABI-verified -> offscreen render pixel test on
//!    Vulkan verifying all 1,024 pixels (exact interior/exterior half-open rect edges).
//! 4. Optional portable translation path (separate from the direct Vulkan fast path):
//!    lifts Zig-compiled SPIR-V via `gpu.shader.front.spv` and emits WGSL/MSL/HLSL/GLSL.
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("zig_shaders/shared.zig");

const glsl_math_spv align(4) = @embedFile("compare_math_spv").*;
const zig_math_spv align(4) = @embedFile("zig_math_spv").*;
const zig_affine_spv align(4) = @embedFile("zig_affine_spv").*;
const zig_quad_vs_spv align(4) = @embedFile("zig_quad_vs_spv").*;
const zig_quad_fs_spv align(4) = @embedFile("zig_quad_fs_spv").*;

const WrongSizeParams = extern struct {
    mul: u32,
    add: u32,
};

const WrongFieldCountParams = extern struct {
    a: u64,
    b: u64,
};

fn expectPixelNear(buf: []const u8, width: u32, x: u32, y: u32, er: i32, eg: i32, eb: i32, ea: i32) !void {
    const off = (@as(usize, y) * @as(usize, width) + @as(usize, x)) * 4;
    if (@abs(@as(i32, buf[off + 0]) - er) > 1 or
        @abs(@as(i32, buf[off + 1]) - eg) > 1 or
        @abs(@as(i32, buf[off + 2]) - eb) > 1 or
        @abs(@as(i32, buf[off + 3]) - ea) > 1)
    {
        std.debug.print(
            "PIXEL MISMATCH at ({d},{d}): got=({d},{d},{d},{d}) expected=({d},{d},{d},{d})\n",
            .{ x, y, buf[off], buf[off + 1], buf[off + 2], buf[off + 3], er, eg, eb, ea },
        );
        return error.PixelMismatch;
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-zig-shaders" });
    defer inst.deinit();
    const hw = try inst.requestAdapter(.{ .power_preference = .high_performance });
    var owned = try hw.requestDevice(alloc, .{ .label = "zig-shaders", .validation = .report }, null);
    defer owned.deinit();
    const dev = &owned.device;

    std.debug.print("Testing native Zig 0.17.1 SPIR-V shaders on {s}\n", .{hw.getInfo().nameSlice()});

    // ----------------------------------------------------------------
    // 1. Native Zig math.zig compute shader vs math.comp (glslc) + CPU oracle
    // ----------------------------------------------------------------
    {
        // Structural validation of Zig-emitted SPIR-V.
        var vdiag: gpu.spirv.Diagnostic = .{};
        _ = try gpu.spirv.validator.validateBytes(alloc, &zig_math_spv, &vdiag);

        // Direct Vulkan fast path: embed Zig SPIR-V -> reflect & derive bindings -> Vulkan!
        var ddiag: gpu.spirv.Diagnostic = .{};
        var zig_shd = try dev.createComputeShaderFromSpirv(alloc, &zig_math_spv, .{ .label = "zig-math" }, &ddiag);
        defer zig_shd.deinit(dev);

        try std.testing.expectEqualStrings("main", zig_shd.interface.entry_point);
        try std.testing.expectEqual([3]u32{ 64, 1, 1 }, zig_shd.interface.workgroup_size);
        try std.testing.expectEqual(@as(usize, 1), zig_shd.interface.bindings.len);
        const b0 = zig_shd.interface.findBinding(1, 0) orelse return error.MissingDerivedBinding;
        try std.testing.expectEqual(gpu.spirv.ResourceKind.storage_buffer, b0.resource_kind);
        try zig_shd.interface.checkHostStorageAbi(u32, 1, 0);
        // Negative ABI check: wrong storage element stride must fail cleanly.
        try std.testing.expectError(error.StrideMismatch, zig_shd.interface.checkHostStorageAbi(u64, 1, 0));

        // Execute Zig compute shader on Vulkan.
        const zig_pip = try dev.createPipeline(.{ .shader = zig_shd.shader, .compute = true });
        defer dev.destroy(zig_pip);
        var zeros: [1024]u32 = @splat(0);
        const zig_buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
        defer dev.destroy(zig_buf);
        const zig_view = try dev.createView(.{ .storage_buffer = .{ .buffer = zig_buf } });
        defer dev.destroy(zig_view);

        // Execute reference compare/math.spv (glslc) on Vulkan for direct A/B comparison.
        var glsl_shd = try dev.createComputeShaderFromSpirv(alloc, &glsl_math_spv, .{ .label = "glsl-math" }, null);
        defer glsl_shd.deinit(dev);
        const glsl_pip = try dev.createPipeline(.{ .shader = glsl_shd.shader, .compute = true });
        defer dev.destroy(glsl_pip);
        const glsl_buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
        defer dev.destroy(glsl_buf);
        const glsl_view = try dev.createView(.{ .storage_buffer = .{ .buffer = glsl_buf } });
        defer dev.destroy(glsl_view);

        var enc = try owned.createCommandEncoder(alloc, "zig-vs-glsl-math");
        defer enc.deinit();
        var cp = try enc.beginComputePass("compare");
        try cp.setPipeline(zig_pip);
        try cp.setBindings(.{ .views = &.{zig_view} });
        try cp.dispatchWorkgroups(16, 1, 1);
        try cp.setPipeline(glsl_pip);
        try cp.setBindings(.{ .views = &.{glsl_view} });
        try cp.dispatchWorkgroups(16, 1, 1);
        try cp.end();
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);
        owned.waitIdle();

        var zig_out: [1024]u32 = @splat(0);
        var glsl_out: [1024]u32 = @splat(0);
        try dev.readBuffer(zig_buf, 0, std.mem.sliceAsBytes(&zig_out));
        try dev.readBuffer(glsl_buf, 0, std.mem.sliceAsBytes(&glsl_out));

        for (0..1024) |i| {
            const oracle: u32 = @intCast(i * i + 7);
            try std.testing.expectEqual(oracle, zig_out[i]);
            try std.testing.expectEqual(glsl_out[i], zig_out[i]);
        }
        std.debug.print(
            "PASS [1/4]: Zig compute math.zig ({d} bytes SPIR-V) matched compare/math.spv & CPU oracle on 1024/1024 values (wg=64x1x1, set=1 binding=0)\n",
            .{zig_math_spv.len},
        );
    }

    // ----------------------------------------------------------------
    // 2. Native Zig compute shader with shared CPU/GPU extern struct ABI
    // ----------------------------------------------------------------
    {
        var aff_shd = try dev.createComputeShaderFromSpirv(alloc, &zig_affine_spv, .{ .label = "zig-affine" }, null);
        defer aff_shd.deinit(dev);

        try std.testing.expectEqual([3]u32{ 64, 1, 1 }, aff_shd.interface.workgroup_size);
        // Positive Host-vs-SPIR-V ABI checks (exact size + every field offset + storage stride).
        try aff_shd.interface.checkHostUniformAbi(shared.AffineParams, 0, 0);
        try aff_shd.interface.checkHostStorageAbi(u32, 1, 0);
        // Negative Host-vs-SPIR-V ABI checks catch mismatches deterministically.
        try std.testing.expectError(error.SizeMismatch, aff_shd.interface.checkHostUniformAbi(WrongSizeParams, 0, 0));
        try std.testing.expectError(error.MemberCountMismatch, aff_shd.interface.checkHostUniformAbi(WrongFieldCountParams, 0, 0));

        const pip = try dev.createPipeline(.{ .shader = aff_shd.shader, .compute = true });
        defer dev.destroy(pip);
        var zeros: [1024]u32 = @splat(0);
        const buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
        defer dev.destroy(buf);
        const view = try dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
        defer dev.destroy(view);

        const host_params: shared.AffineParams = .{ .mul = 13, .add = 42 };
        var enc = try owned.createCommandEncoder(alloc, "zig-affine");
        defer enc.deinit();
        var cp = try enc.beginComputePass("affine");
        try cp.setPipeline(pip);
        try cp.setBindings(.{ .views = &.{view} });
        try cp.setUniforms(aff_shd.interface.uniformSlotFor(0, 0).?, &host_params);
        try cp.dispatchWorkgroups(16, 1, 1);
        try cp.end();
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);
        owned.waitIdle();

        var out_vals: [1024]u32 = @splat(0);
        try dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out_vals));
        for (out_vals, 0..) |v, i| {
            try std.testing.expectEqual(@as(u32, @intCast(i * 13 + 42)), v);
        }
        std.debug.print(
            "PASS [2/4]: Zig compute affine_shared.zig ({d} bytes SPIR-V) verified shared Host/GPU ABI & 1024/1024 GPU outputs\n",
            .{zig_affine_spv.len},
        );
    }

    // ----------------------------------------------------------------
    // 3. Native Zig vertex + fragment shader pair + live Vulkan pixel test
    // ----------------------------------------------------------------
    {
        var vs_refl = try gpu.spirv.reflect.reflectBytes(alloc, &zig_quad_vs_spv, null);
        defer vs_refl.deinit();
        var fs_refl = try gpu.spirv.reflect.reflectBytes(alloc, &zig_quad_fs_spv, null);
        defer fs_refl.deinit();

        try std.testing.expectEqual(@as(usize, 1), vs_refl.entries.items.len);
        try std.testing.expectEqualStrings("vs_main", vs_refl.entries.items[0].name);
        try std.testing.expectEqual(gpu.spirv.ExecutionModel.vertex, vs_refl.entries.items[0].model);
        try std.testing.expectEqual(@as(usize, 1), fs_refl.entries.items.len);
        try std.testing.expectEqualStrings("fs_main", fs_refl.entries.items[0].name);
        try std.testing.expectEqual(gpu.spirv.ExecutionModel.fragment, fs_refl.entries.items[0].model);

        // Verify shared QuadUniforms Host-vs-SPIR-V ABI (size=48, offsets=[0, 16, 32]).
        try gpu.spirv.checkModuleUniformAbi(shared.QuadUniforms, &fs_refl, 0, 0);
        try std.testing.expectError(error.SizeMismatch, gpu.spirv.checkModuleUniformAbi(shared.AffineParams, &fs_refl, 0, 0));

        const shd = try dev.createShader(.{
            .stages = .{ .render = .{
                .vertex = .{ .code = .{ .bytecode = &zig_quad_vs_spv }, .entry = "vs_main" },
                .fragment = .{ .code = .{ .bytecode = &zig_quad_fs_spv }, .entry = "fs_main" },
            } },
            .uniform_blocks = &.{.{ .slot = 0, .stage = .fragment, .size = @sizeOf(shared.QuadUniforms), .bindings = .{ .spirv = 0 } }},
        });
        defer dev.destroy(shd);

        const pip = try dev.createPipeline(.{
            .shader = shd,
            .vertex_attrs = &.{.{ .format = .float2 }},
            .colors = &.{.{ .format = .rgba8 }},
            .depth = .{ .format = .none },
        });
        defer dev.destroy(pip);

        const tri = [6]f32{ -1.0, -1.0, 3.0, -1.0, -1.0, 3.0 };
        const vbuf = try dev.createBuffer(.{ .usage = .{ .vertex = true }, .data = std.mem.sliceAsBytes(&tri) });
        defer dev.destroy(vbuf);

        const w: u32 = 32;
        const h: u32 = 32;
        const rt = try dev.createImage(.{
            .usage = .{ .color_attachment = true, .copy_src = true },
            .width = w,
            .height = h,
            .format = .rgba8,
        });
        defer dev.destroy(rt);
        const rt_view = try dev.createView(.{ .color_attachment = .{ .image = rt } });
        defer dev.destroy(rt_view);

        const u_data: shared.QuadUniforms = .{
            .rect = .{ 8.0, 6.0, 24.0, 22.0 },
            .inside_color = .{ 0.2, 0.8, 0.4, 1.0 },
            .outside_color = .{ 0.1, 0.2, 0.6, 1.0 },
        };

        var enc = try owned.createCommandEncoder(alloc, "zig-quad-render");
        defer enc.deinit();
        var rp = try enc.beginRenderPass(.{
            .target = .{ .attachments = .{ .colors = &.{rt_view} } },
            .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
        });
        try rp.setPipeline(pip);
        try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }} });
        try rp.setUniforms(0, &u_data);
        try rp.draw(.{ .count = 3 });
        try rp.end();
        var cb = try enc.finish();
        defer cb.deinit();
        var batch = [_]*gpu.CommandBuffer{&cb};
        _ = try owned.queue.submit(&batch);
        owned.waitIdle();

        var pixels: [w * h * 4]u8 = @splat(0);
        try dev.readImage(rt, .{}, &pixels, .{});
        var inside_count: usize = 0;
        var outside_count: usize = 0;
        for (0..h) |y| {
            for (0..w) |x| {
                const in_rect = (x >= 8 and x < 24 and y >= 6 and y < 22);
                if (in_rect) {
                    try expectPixelNear(&pixels, w, @intCast(x), @intCast(y), 51, 204, 102, 255);
                    inside_count += 1;
                } else {
                    try expectPixelNear(&pixels, w, @intCast(x), @intCast(y), 26, 51, 153, 255);
                    outside_count += 1;
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 16 * 16), inside_count);
        try std.testing.expectEqual(@as(usize, 32 * 32 - 16 * 16), outside_count);
        std.debug.print(
            "PASS [3/4]: Zig vertex+fragment quad.zig (vs={d} B, fs={d} B SPIR-V) rendered & verified 1024/1024 pixels (inside={d}, outside={d})\n",
            .{ zig_quad_vs_spv.len, zig_quad_fs_spv.len, inside_count, outside_count },
        );
    }

    // ----------------------------------------------------------------
    // 4. Separate portable translation path: Zig SPIR-V -> portable IR -> WGSL/MSL/HLSL/GLSL
    // ----------------------------------------------------------------
    {
        var ir_mod = try gpu.shader.front.spv.parseBytes(alloc, &zig_math_spv, null);
        defer ir_mod.deinit();
        const v: gpu.shader.valid.Validator = .{ .capabilities = .default_core };
        var minfo = try v.validate(alloc, &ir_mod, null);
        defer minfo.deinit();

        const wgsl_out = try gpu.shader.back.wgsl.write(alloc, &ir_mod, .{});
        defer alloc.free(wgsl_out);
        const msl_out = try gpu.shader.back.msl.write(alloc, &ir_mod, .{});
        defer alloc.free(msl_out);
        const hlsl_out = try gpu.shader.back.hlsl.write(alloc, &ir_mod, .{});
        defer alloc.free(hlsl_out);
        const glsl_out = try gpu.shader.back.glsl.write(alloc, &ir_mod, .{});
        defer alloc.free(glsl_out);

        try std.testing.expect(std.mem.indexOf(u8, wgsl_out, "@compute") != null);
        try std.testing.expect(std.mem.indexOf(u8, msl_out, "kernel void") != null);
        try std.testing.expect(std.mem.indexOf(u8, hlsl_out, "[numthreads(64, 1, 1)]") != null);
        try std.testing.expect(std.mem.indexOf(u8, glsl_out, "local_size_x = 64") != null);
        std.debug.print(
            "PASS [4/4]: Portable translation from Zig-compiled math.zig SPIR-V emitted valid WGSL ({d} B), MSL ({d} B), HLSL ({d} B), GLSL ({d} B)\n",
            .{ wgsl_out.len, msl_out.len, hlsl_out.len, glsl_out.len },
        );
    }
}
