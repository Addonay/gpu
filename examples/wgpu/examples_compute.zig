//! Recreated `wgpu` Compute Examples (9 examples):
//! - `01_hello_compute` (standalone)
//! - `repeated_compute`
//! - `hello_workgroups`
//! - `hello_synchronization`
//! - `storage_texture`
//! - `big_compute_buffers`
//! - `render_with_compute`
//! - `timestamp_queries`
//! - `cooperative_matrix`
const std = @import("std");
const gpu = @import("gpu");
const shared = @import("shaders/shared.zig");
const fw = @import("framework.zig");

fn cpuCollatz(n_base: u32) u32 {
    var n = n_base;
    var i: u32 = 0;
    while (n > 1) {
        if ((n & 1) == 0) {
            n >>= 1;
        } else {
            if (n >= 1431655765) return 0xffff_ffff;
            n = 3 *% n +% 1;
        }
        i +%= 1;
    }
    return i;
}

/// Standalone `01_hello_compute`: Collatz conjecture steps on GPU verified bit-for-bit.
pub fn run01HelloCompute(ctx: *fw.ExampleContext) !void {
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.collatz, .{ .label = "collatz" }, null);
    defer shd.deinit(ctx.dev);
    try shd.interface.checkHostStorageAbi(u32, 1, 0);

    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    var input: [64]u32 = undefined;
    input[0] = 1;
    input[1] = 4;
    input[2] = 3;
    input[3] = 2;
    for (4..64) |i| input[i] = @intCast(i * 7 + 5);

    const buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&input) });
    defer ctx.dev.destroy(buf);
    const view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer ctx.dev.destroy(view);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "01_hello_compute");
    defer enc.deinit();
    var cp = try enc.beginComputePass("collatz");
    try cp.setPipeline(pip);
    try cp.setBindings(.{ .views = &.{view} });
    try cp.dispatchWorkgroups(1, 1, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    var out: [64]u32 = @splat(0);
    try ctx.dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out));
    try std.testing.expectEqual([4]u32{ 0, 2, 7, 1 }, out[0..4].*);
    for (input, out) |x, got| {
        try std.testing.expectEqual(cpuCollatz(x), got);
    }
}

/// `repeated_compute`: 10 sequential rounds of Collatz dispatches over freshly uploaded arrays.
pub fn runRepeatedCompute(ctx: *fw.ExampleContext) !void {
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.collatz, .{ .label = "repeated-collatz" }, null);
    defer shd.deinit(ctx.dev);
    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    var prng = std.Random.DefaultPrng.init(0x5eed_cafe);
    const rng = prng.random();

    for (0..10) |_| {
        var nums: [256]u32 = undefined;
        for (&nums) |*v| v.* = (rng.int(u32) % 100_000) + 1;

        const buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&nums) });
        defer ctx.dev.destroy(buf);
        const view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
        defer ctx.dev.destroy(view);

        var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "repeated_compute");
        defer enc.deinit();
        var cp = try enc.beginComputePass("round");
        try cp.setPipeline(pip);
        try cp.setBindings(.{ .views = &.{view} });
        try cp.dispatchWorkgroups(4, 1, 1);
        try cp.end();
        try ctx.submitAndWait(&enc);

        var out: [256]u32 = @splat(0);
        try ctx.dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out));
        for (nums, out) |x, got| try std.testing.expectEqual(cpuCollatz(x), got);
    }
}

/// `hello_workgroups`: verifies 2D workgroup_id / local_invocation_id / num_workgroups indexing.
pub fn runHelloWorkgroups(ctx: *fw.ExampleContext) !void {
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.workgroups, .{ .label = "hello-wg" }, null);
    defer shd.deinit(ctx.dev);
    try std.testing.expectEqual([3]u32{ 4, 2, 1 }, shd.interface.workgroup_size);

    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    const wg_x: u32 = 3;
    const wg_y: u32 = 4;
    const total = (wg_x * 4) * (wg_y * 2); // 12 x 8 = 96
    var zeros: [96]u32 = @splat(0);
    const buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
    defer ctx.dev.destroy(buf);
    const view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer ctx.dev.destroy(view);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "hello_workgroups");
    defer enc.deinit();
    var cp = try enc.beginComputePass("wg");
    try cp.setPipeline(pip);
    try cp.setBindings(.{ .views = &.{view} });
    try cp.dispatchWorkgroups(wg_x, wg_y, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    var out: [96]u32 = @splat(0);
    try ctx.dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out));
    for (0..wg_y * 2) |y| {
        for (0..wg_x * 4) |x| {
            const wx: u32 = @intCast(x / 4);
            const wy: u32 = @intCast(y / 2);
            const lx: u32 = @intCast(x % 4);
            const ly: u32 = @intCast(y % 2);
            const expected: u32 = (wx << 24) | (wy << 16) | (lx << 8) | ly;
            try std.testing.expectEqual(expected, out[y * (wg_x * 4) + x]);
        }
    }
    _ = total;
}

/// `hello_synchronization`: workgroup shared memory (`addrspace(.shared)`) + `workgroupBarrier()`.
pub fn runHelloSynchronization(ctx: *fw.ExampleContext) !void {
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.sync, .{ .label = "hello-sync" }, null);
    defer shd.deinit(ctx.dev);
    try std.testing.expectEqual(@as(usize, 2), shd.interface.views.len);
    // Zig `const` storage buffer pointer automatically reflects as readonly!
    try std.testing.expect(shd.interface.views[0].kind.storage_buffer.readonly);
    try std.testing.expect(!shd.interface.views[1].kind.storage_buffer.readonly);

    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    var in_vals: [256]u32 = undefined;
    for (&in_vals, 0..) |*v, i| v.* = @intCast(i * 3 + 11);
    var zeros: [256]u32 = @splat(0);

    const in_buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(&in_vals) });
    defer ctx.dev.destroy(in_buf);
    const out_buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&zeros) });
    defer ctx.dev.destroy(out_buf);
    const in_view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = in_buf } });
    defer ctx.dev.destroy(in_view);
    const out_view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = out_buf } });
    defer ctx.dev.destroy(out_view);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "hello_synchronization");
    defer enc.deinit();
    var cp = try enc.beginComputePass("sync");
    try cp.setPipeline(pip);
    try cp.setBindings(.{ .views = &.{ in_view, out_view } });
    try cp.dispatchWorkgroups(4, 1, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    var out: [256]u32 = @splat(0);
    try ctx.dev.readBuffer(out_buf, 0, std.mem.sliceAsBytes(&out));
    for (0..4) |wg| {
        const base = wg * 64;
        for (0..64) |lid| {
            const expected = in_vals[base + (63 - lid)] +% in_vals[base + ((lid + 1) & 63)];
            try std.testing.expectEqual(expected, out[base + lid]);
        }
    }
}

/// `storage_texture`: compute shader writing Mandelbrot set directly into rgba8 StorageImage2D.
pub fn runStorageTexture(ctx: *fw.ExampleContext) !void {
    const w: u32 = 128;
    const h: u32 = 128;
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.mandelbrot_storage, .{ .label = "storage-tex" }, null);
    defer shd.deinit(ctx.dev);
    try shd.interface.checkHostUniformAbi(shared.MandelbrotUniforms, 0, 0);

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

    const u = shared.MandelbrotUniforms{
        .view = .{ @floatFromInt(w), @floatFromInt(h), -0.5, 0.0 },
        .ctrl = .{ 0.75, 48.0, 0.0, 0.0 },
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "storage_texture");
    defer enc.deinit();
    var cp = try enc.beginComputePass("mandelbrot");
    try cp.setPipeline(pip);
    try cp.setUniforms(0, &u);
    try cp.setBindings(.{ .views = &.{view} });
    try cp.dispatchWorkgroups(w / 8, h / 8, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    const pixels = try ctx.alloc.alloc(u8, w * h * 4);
    defer ctx.alloc.free(pixels);
    try ctx.dev.readImage(img, .{}, pixels, .{});
    try ctx.maybeSavePpm("storage_texture", w, h, pixels);

    // Center (-0.5, 0) is inside the main cardioid (r == 0), while corner (0, 0) escapes quickly (r > 0).
    const center = (h / 2 * w + w / 2) * 4;
    try std.testing.expectEqual(@as(u8, 0), pixels[center]);
    const bright = fw.countDistinctPixels(pixels, 0, 25, 51, 20);
    try std.testing.expect(bright > 500);
}

/// `big_compute_buffers`: processes large multi-buffer 65,536-element datasets across 3 storage buffers.
pub fn runBigComputeBuffers(ctx: *fw.ExampleContext) !void {
    const n: usize = 65_536;
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.big_buffers, .{ .label = "big-buffers" }, null);
    defer shd.deinit(ctx.dev);
    try shd.interface.checkHostUniformAbi(shared.BigBufParams, 0, 0);

    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    const a_vals = try ctx.alloc.alloc(u32, n);
    defer ctx.alloc.free(a_vals);
    const b_vals = try ctx.alloc.alloc(u32, n);
    defer ctx.alloc.free(b_vals);
    const out_vals = try ctx.alloc.alloc(u32, n);
    defer ctx.alloc.free(out_vals);
    for (0..n) |i| {
        a_vals[i] = @intCast(i);
        b_vals[i] = @intCast((i * 5) ^ 0x55AA);
        out_vals[i] = 0;
    }

    const buf_a = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(a_vals) });
    defer ctx.dev.destroy(buf_a);
    const buf_b = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(b_vals) });
    defer ctx.dev.destroy(buf_b);
    const buf_dst = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(out_vals) });
    defer ctx.dev.destroy(buf_dst);

    const va = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf_a } });
    defer ctx.dev.destroy(va);
    const vb = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf_b } });
    defer ctx.dev.destroy(vb);
    const vd = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf_dst } });
    defer ctx.dev.destroy(vd);

    const params: shared.BigBufParams = .{ .count = @intCast(n), .scale = 7, .bias = 19 };
    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "big_compute_buffers");
    defer enc.deinit();
    var cp = try enc.beginComputePass("big");
    try cp.setPipeline(pip);
    try cp.setUniforms(0, &params);
    try cp.setBindings(.{ .views = &.{ va, vb, vd } });
    try cp.dispatchWorkgroups(@intCast(n / 64), 1, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    try ctx.dev.readBuffer(buf_dst, 0, std.mem.sliceAsBytes(out_vals));
    for (0..n) |i| {
        try std.testing.expectEqual(a_vals[i] *% 7 +% b_vals[i] +% 19, out_vals[i]);
    }
}

/// `render_with_compute`: compute shader generates a procedural image into a storage texture,
/// then a fullscreen render pass samples and presents it to a render target.
pub fn runRenderWithCompute(ctx: *fw.ExampleContext) !void {
    const w: u32 = 64;
    const h: u32 = 64;

    var c_shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.procedural_compute, .{ .label = "proc-comp" }, null);
    defer c_shd.deinit(ctx.dev);
    const c_pip = try ctx.dev.createPipeline(.{ .shader = c_shd.shader, .compute = true });
    defer ctx.dev.destroy(c_pip);

    const tex = try ctx.dev.createImage(.{
        .usage = .{ .storage = true, .copy_src = true },
        .width = w,
        .height = h,
        .format = .rgba8,
    });
    defer ctx.dev.destroy(tex);
    const s_view = try ctx.dev.createView(.{ .storage_image = .{ .image = tex } });
    defer ctx.dev.destroy(s_view);
    const t_view = try ctx.dev.createView(.{ .texture = .{ .image = tex } });
    defer ctx.dev.destroy(t_view);
    const smp = try ctx.dev.createSampler(.{ .min_filter = .linear, .mag_filter = .linear });
    defer ctx.dev.destroy(smp);

    const r_shd = try fw.createMvpTexShader(ctx.dev, "blit-comp");
    defer ctx.dev.destroy(r_shd);
    const r_pip = try ctx.dev.createPipeline(.{
        .shader = r_shd,
        .vertex_attrs = &.{ .{ .format = .float4 }, .{ .format = .float2 } },
        .colors = &.{.{ .format = .rgba8 }},
        .depth = .{ .format = .none },
    });
    defer ctx.dev.destroy(r_pip);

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

    var rt = try fw.RenderTarget.init(ctx.dev, w, h, .rgba8, null);
    defer rt.deinit(ctx.dev);

    const cu = shared.MandelbrotUniforms{
        .view = .{ @floatFromInt(w), @floatFromInt(h), 0, 0 },
        .ctrl = .{ 1, 1, 0, 0.7 },
    };
    const ru = shared.MvpUniforms{
        .mvp = fw.mat4Identity(),
        .tint = .{ 1, 1, 1, 1 },
        .uv_xform = .{ 1, 1, 0, 0 },
    };

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "render_with_compute");
    defer enc.deinit();
    var cp = try enc.beginComputePass("gen");
    try cp.setPipeline(c_pip);
    try cp.setUniforms(0, &cu);
    try cp.setBindings(.{ .views = &.{s_view} });
    try cp.dispatchWorkgroups(w / 8, h / 8, 1);
    try cp.end();

    var rp = try enc.beginRenderPass(.{
        .target = .{ .attachments = .{ .colors = &.{rt.view} } },
        .colors = &.{.{ .load = .{ .clear = .{ 0, 0, 0, 1 } }, .store = .store }},
    });
    try rp.setPipeline(r_pip);
    try rp.setBindings(.{ .vertex_buffers = &.{.{ .buffer = vbuf }}, .views = &.{t_view}, .samplers = &.{smp} });
    try rp.setUniforms(0, &ru);
    try rp.setUniforms(1, &ru);
    try rp.draw(.{ .count = 6 });
    try rp.end();
    try ctx.submitAndWait(&enc);

    var pixels: [w * h * 4]u8 = @splat(0);
    try ctx.dev.readImage(rt.image, .{}, &pixels, .{});
    try ctx.maybeSavePpm("render_with_compute", w, h, &pixels);
    try std.testing.expect(fw.countDistinctPixels(&pixels, 0, 0, 0, 10) == w * h);
}

/// `timestamp_queries`: real Vulkan GPU `QuerySet` timestamp capture + period-to-ns conversion.
pub fn runTimestampQueries(ctx: *fw.ExampleContext) !void {
    if (!ctx.adapter.features().timestamp_query) return error.MissingTimestampQuery;

    var qs = try ctx.dev.createQuerySet(ctx.owned.enabled_features, .{ .ty = .timestamp, .count = 2 });
    defer ctx.dev.destroyQuerySet(&qs);
    try std.testing.expect(qs.native_vk_pool != 0);

    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.collatz, .{ .label = "ts-collatz" }, null);
    defer shd.deinit(ctx.dev);
    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    var vals: [1024]u32 = undefined;
    for (&vals, 0..) |*v, i| v.* = @intCast(i + 100);
    const buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&vals) });
    defer ctx.dev.destroy(buf);
    const view = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer ctx.dev.destroy(view);

    const ts_buf = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true, .writes = .copy }, .size = 256 });
    defer ctx.dev.destroy(ts_buf);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "timestamp_queries");
    defer enc.deinit();
    try enc.resetQuerySet(&qs, 0, 2);
    try enc.writeTimestampQuery(&qs, 0, false);
    var cp = try enc.beginComputePass("work");
    try cp.setPipeline(pip);
    try cp.setBindings(.{ .views = &.{view} });
    try cp.dispatchWorkgroups(16, 1, 1);
    try cp.end();
    try enc.writeTimestampQuery(&qs, 1, true);
    try enc.resolveQuerySetChecked(&qs, 0, 2, ts_buf, 0);
    try ctx.submitAndWait(&enc);

    var ts_out = [_]u64{ 0, 0 };
    try ctx.dev.readBuffer(ts_buf, 0, std.mem.sliceAsBytes(&ts_out));
    try std.testing.expect(ts_out[0] > 0 and ts_out[1] >= ts_out[0]);
    const period = ctx.adapter.getInfo().timestamp_period_ns;
    const ns = gpu.query.timestampDeltaNs(ts_out[0], ts_out[1], 64, period);
    try std.testing.expect(ns >= 0.0);
}

/// `cooperative_matrix`: probes `experimental_cooperative_matrix` across live adapters,
/// negotiates on supporting adapter (e.g. llvmpipe), validates the experimental contract,
/// and verifies a 16x16 matrix multiply `C = A*B + D` on Vulkan against CPU oracle.
pub fn runCooperativeMatrix(ctx: *fw.ExampleContext) !void {
    // 1. Probe & validate experimental cooperative matrix contract across live adapters.
    var coop_adapter: ?*const gpu.Adapter = null;
    for (ctx.inst.enumerateAdapters()) |*a| {
        if (a.features().experimental_cooperative_matrix) {
            coop_adapter = a;
            break;
        }
    }
    const cfg: gpu.experimental.CooperativeMatrixProperties = .{
        .m_size = 16,
        .n_size = 16,
        .k_size = 16,
        .a_type = .f16,
        .b_type = .f16,
        .c_type = .f32,
        .result_type = .f32,
        .saturating_accumulation = false,
    };
    if (coop_adapter) |ca| {
        var dev_coop = try ca.requestDevice(ctx.alloc, .{
            .required_features = .{ .experimental_cooperative_matrix = true },
            .label = "coop-probe",
        }, null);
        defer dev_coop.deinit();
        try gpu.experimental.validateCooperativeMatrix(dev_coop.enabled_features, cfg);
    } else {
        try std.testing.expectError(error.FeatureNotEnabled, gpu.experimental.validateCooperativeMatrix(ctx.owned.enabled_features, cfg));
    }

    // 2. Execute real 16x16 C = A*B + D on live Vulkan and verify all 256 elements.
    var shd = try ctx.dev.createComputeShaderFromSpirv(ctx.alloc, &fw.Shaders.matmul16, .{ .label = "matmul16" }, null);
    defer shd.deinit(ctx.dev);
    const pip = try ctx.dev.createPipeline(.{ .shader = shd.shader, .compute = true });
    defer ctx.dev.destroy(pip);

    var a_mat: [256]f32 = undefined;
    var b_mat: [256]f32 = undefined;
    var d_mat: [256]f32 = undefined;
    var c_mat: [256]f32 = @splat(0);
    for (0..16) |r| {
        for (0..16) |c| {
            a_mat[r * 16 + c] = @as(f32, @floatFromInt((r + c) % 7)) * 0.25;
            b_mat[r * 16 + c] = @as(f32, @floatFromInt((r * 3 + c) % 5)) * 0.5;
            d_mat[r * 16 + c] = @as(f32, @floatFromInt(r)) * 0.1;
        }
    }

    const ba = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(&a_mat) });
    defer ctx.dev.destroy(ba);
    const bb = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(&b_mat) });
    defer ctx.dev.destroy(bb);
    const bd = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(&d_mat) });
    defer ctx.dev.destroy(bd);
    const bc = try ctx.dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&c_mat) });
    defer ctx.dev.destroy(bc);

    const va = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = ba } });
    defer ctx.dev.destroy(va);
    const vb = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = bb } });
    defer ctx.dev.destroy(vb);
    const vd = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = bd } });
    defer ctx.dev.destroy(vd);
    const vc = try ctx.dev.createView(.{ .storage_buffer = .{ .buffer = bc } });
    defer ctx.dev.destroy(vc);

    var enc = try ctx.owned.createCommandEncoder(ctx.alloc, "cooperative_matrix");
    defer enc.deinit();
    var cp = try enc.beginComputePass("matmul16");
    try cp.setPipeline(pip);
    try cp.setBindings(.{ .views = &.{ va, vb, vd, vc } });
    try cp.dispatchWorkgroups(1, 1, 1);
    try cp.end();
    try ctx.submitAndWait(&enc);

    try ctx.dev.readBuffer(bc, 0, std.mem.sliceAsBytes(&c_mat));
    for (0..16) |r| {
        for (0..16) |c| {
            var expected: f32 = d_mat[r * 16 + c];
            for (0..16) |k| expected += a_mat[r * 16 + k] * b_mat[k * 16 + c];
            try std.testing.expect(@abs(expected - c_mat[r * 16 + c]) < 0.001);
        }
    }
}
