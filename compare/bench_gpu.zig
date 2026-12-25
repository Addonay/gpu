//! Comprehensive matched benchmark binary for Zig `gpu` (paired with `compare/src/bench_wgpu.rs`).
//! Measures identical workloads, verifies outputs before timing, and prints one JSON object.
const std = @import("std");
const g = @import("gpu");

const math_spv align(4) = @embedFile("compare_math_spv").*;

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .awake).nanoseconds;
}

fn measureStartup(alloc: std.mem.Allocator, io: std.Io) !u64 {
    const t0 = nowNs(io);
    var inst = try g.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "bench-startup" });
    defer inst.deinit();
    const adapter = try inst.requestAdapter(.{ .power_preference = .high_performance });
    var owned = try adapter.requestDevice(alloc, .{ .validation = .report }, null);
    defer owned.deinit();
    const t1 = nowNs(io);
    return @intCast(@max(t1 - t0, 0));
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const io = init.io;

    // 1. Cold startup (one fresh instance/adapter/device lifecycle).
    const startup_ns = try measureStartup(alloc, io);

    // Main benchmark device.
    var inst = try g.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-bench" });
    defer inst.deinit();
    const adapter = try inst.requestAdapter(.{ .power_preference = .high_performance });
    var owned = try adapter.requestDevice(alloc, .{ .validation = .report }, null);
    defer owned.deinit();
    const dev = &owned.device;

    // 2. Shader & pipeline creation (1 warmup + 10 timed).
    var pipeline_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        const shd = try dev.createShader(.{
            .stages = .{ .compute = .{ .function = .{ .code = .{ .bytecode = &math_spv }, .entry = "main" } } },
            .views = &.{.{ .slot = 0, .stage = .compute, .kind = .{ .storage_buffer = .{ .readonly = false } }, .bindings = .{ .spirv = 0 } }},
        });
        const pip = try dev.createPipeline(.{ .shader = shd, .compute = true });
        const t1 = nowNs(io);
        dev.destroy(pip);
        dev.destroy(shd);
        if (r > 0) pipeline_ns[r - 1] = @intCast(@max(t1 - t0, 0));
    }

    // Shared compute pipeline & buffers.
    const shader = try dev.createShader(.{
        .stages = .{ .compute = .{ .function = .{ .code = .{ .bytecode = &math_spv }, .entry = "main" } } },
        .views = &.{.{ .slot = 0, .stage = .compute, .kind = .{ .storage_buffer = .{ .readonly = false } }, .bindings = .{ .spirv = 0 } }},
    });
    defer dev.destroy(shader);
    const pipeline = try dev.createPipeline(.{ .shader = shader, .compute = true });
    defer dev.destroy(pipeline);

    var small_data: [1024]u32 = @splat(0);
    const small_buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&small_data) });
    defer dev.destroy(small_buf);
    const small_view = try dev.createView(.{ .storage_buffer = .{ .buffer = small_buf } });
    defer dev.destroy(small_view);

    const large_words = try alloc.alloc(u32, 65536);
    defer alloc.free(large_words);
    @memset(large_words, 0);
    const large_buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(large_words) });
    defer dev.destroy(large_buf);
    const large_view = try dev.createView(.{ .storage_buffer = .{ .buffer = large_buf } });
    defer dev.destroy(large_view);

    // 3. CPU recording (1,000 dispatches encoded into independent CommandEncoder -> finish).
    var cpu_record_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        var enc = try owned.createCommandEncoder(alloc, "rec");
        defer enc.deinit();
        var cp = try enc.beginComputePass(null);
        try cp.setPipeline(pipeline);
        try cp.setBindings(.{ .views = &.{small_view} });
        for (0..1000) |_| try cp.dispatchWorkgroups(16, 1, 1);
        try cp.end();
        var cb = try enc.finish();
        const t1 = nowNs(io);
        cb.deinit();
        if (r > 0) cpu_record_ns[r - 1] = @intCast(@max(t1 - t0, 0));
    }

    // 4. Parallel CPU recording (4 threads x 250 dispatches = 1,000 total; 2 MiB stack matching Rust std::thread).
    var parallel_record_ns: [10]u64 = undefined;
    const ParWorker = struct {
        fn run(a: std.mem.Allocator, dev_id: u32, pip: g.Pipeline, view: g.View, out: *?g.CommandBuffer) void {
            var e = g.CommandEncoder.init(a, dev_id, "par") catch return;
            defer e.deinit();
            e.commands.ensureTotalCapacity(a, 260) catch return;
            var cp = e.beginComputePass(null) catch return;
            cp.setPipeline(pip) catch return;
            cp.setBindings(.{ .views = &.{view} }) catch return;
            for (0..250) |_| cp.dispatchWorkgroups(16, 1, 1) catch return;
            cp.end() catch return;
            out.* = e.finish() catch null;
        }
    };
    for (0..11) |r| {
        var cbs: [4]?g.CommandBuffer = .{ null, null, null, null };
        var ths: [4]std.Thread = undefined;
        const t0 = nowNs(io);
        for (0..4) |ti| {
            ths[ti] = try std.Thread.spawn(.{ .stack_size = 2 * 1024 * 1024 }, ParWorker.run, .{ alloc, dev.identity(), pipeline, small_view, &cbs[ti] });
        }
        for (&ths) |*th| th.join();
        const t1 = nowNs(io);
        for (&cbs) |*cb| if (cb.*) |*c| c.deinit();
        if (r > 0) parallel_record_ns[r - 1] = @intCast(@max(t1 - t0, 0));
    }

    // 5. Many small dispatches in single batch (500 dispatches in 1 submit + wait).
    var many_small_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        var pass = dev.beginComputePass(null);
        pass.setPipeline(pipeline);
        pass.setBindings(.{ .views = &.{small_view} });
        for (0..500) |_| pass.dispatch(16, 1, 1);
        pass.end();
        dev.commit();
        owned.waitIdle();
        const t1 = nowNs(io);
        if (r == 0) {
            try dev.readBuffer(small_buf, 0, std.mem.sliceAsBytes(&small_data));
            for (small_data, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i * i + 7)), v);
        } else {
            many_small_ns[r - 1] = @intCast(@max(t1 - t0, 0));
        }
    }

    // 6. Large batch compute (65,536 elements = 1024 workgroups x 64 threads).
    var large_batch_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        var pass = dev.beginComputePass(null);
        pass.setPipeline(pipeline);
        pass.setBindings(.{ .views = &.{large_view} });
        pass.dispatch(1024, 1, 1);
        pass.end();
        dev.commit();
        owned.waitIdle();
        const t1 = nowNs(io);
        if (r == 0) {
            try dev.readBuffer(large_buf, 0, std.mem.sliceAsBytes(large_words));
            for (large_words, 0..) |v, i| try std.testing.expectEqual(@as(u32, @truncate(@as(u64, i) * @as(u64, i) + 7)), v);
        } else {
            large_batch_ns[r - 1] = @intCast(@max(t1 - t0, 0));
        }
    }

    // 7. Readback latency (4,096 bytes GPU -> CPU).
    var readback_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        try dev.readBuffer(small_buf, 0, std.mem.sliceAsBytes(&small_data));
        const t1 = nowNs(io);
        try std.testing.expectEqual(@as(u32, 1023 * 1023 + 7), small_data[1023]);
        if (r > 0) readback_ns[r - 1] = @intCast(@max(t1 - t0, 0));
    }

    // 8. Texture streaming (256x256 RGBA8 = 262,144 bytes transient upload + commit + wait).
    const tex_bytes = try alloc.alloc(u8, 256 * 256 * 4);
    defer alloc.free(tex_bytes);
    for (tex_bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
    const stream_img = try dev.createImage(.{
        .usage = .{ .writes = .transient, .copy_src = true },
        .width = 256,
        .height = 256,
        .format = .rgba8,
    });
    defer dev.destroy(stream_img);

    var tex_stream_ns: [10]u64 = undefined;
    for (0..11) |r| {
        const t0 = nowNs(io);
        dev.writeImage(stream_img, .{}, tex_bytes, .{});
        dev.commit();
        owned.waitIdle();
        const t1 = nowNs(io);
        if (r == 0) {
            const verify = try alloc.alloc(u8, 256 * 256 * 4);
            defer alloc.free(verify);
            try dev.readImage(stream_img, .{}, verify, .{});
            try std.testing.expectEqualSlices(u8, tex_bytes, verify);
        } else {
            tex_stream_ns[r - 1] = @intCast(@max(t1 - t0, 0));
        }
    }

    // Emit JSON result on stdout.
    var out_buf: [16384]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try w.print("{{\"adapter\":\"{s}\",\"startup_ns\":[{d}]", .{ adapter.getInfo().nameSlice(), startup_ns });
    inline for (.{
        .{ "pipeline_create_ns", pipeline_ns },
        .{ "cpu_record_1000_ns", cpu_record_ns },
        .{ "parallel_record_4x250_ns", parallel_record_ns },
        .{ "many_small_500_ns", many_small_ns },
        .{ "large_batch_64k_ns", large_batch_ns },
        .{ "readback_4k_ns", readback_ns },
        .{ "texture_stream_256_ns", tex_stream_ns },
    }) |entry| {
        try w.print(",\"{s}\":[", .{entry[0]});
        for (entry[1], 0..) |v, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{v});
        }
        try w.writeByte(']');
    }
    try w.writeAll("}\n");
    std.debug.print("{s}", .{w.buffered()});
}
