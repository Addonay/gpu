//! Live Vulkan end-to-end verification for Slice 5:
//! - Owned `Instance` enumerating all live Vulkan physical devices (hardware + fallback)
//! - Accurate feature/limit probing (RADV RENOIR vs llvmpipe)
//! - Strict feature/limit negotiation rejecting unsupported experimental features
//! - Independent multi-threaded `CommandEncoder` -> `CommandBuffer` -> `Queue.submit`
//!   executing compute shaders on the GPU with bit-exact readback verification
const std = @import("std");
const gpu = @import("gpu");

const math_spv align(4) = @embedFile("compare_math_spv").*;

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;

    // 1. Enumerate live Vulkan adapters (no dummy fallback requested).
    var inst = try gpu.Instance.init(alloc, .{ .backends = .vulkan_only, .application_name = "gpu-instance-test" });
    defer inst.deinit();

    const adapters = inst.enumerateAdapters();
    try std.testing.expect(adapters.len >= 1);
    std.debug.print("Enumerated {d} live Vulkan adapter(s):\n", .{adapters.len});
    for (adapters, 0..) |*a, idx| {
        const info = a.getInfo();
        const f = a.features();
        const lim = a.limits();
        std.debug.print(
            "  [{d}] {s} ({s}, {s}) type={s} fallback={} ts_ns={d:.1} subgroup={d} mesh={} ray_query={} coop={}\n",
            .{
                idx,
                info.nameSlice(),
                info.driverSlice(),
                info.driverInfoSlice(),
                @tagName(info.device_type),
                info.is_fallback,
                info.timestamp_period_ns,
                lim.max_subgroup_size,
                f.experimental_mesh_shader,
                f.experimental_ray_query,
                f.experimental_cooperative_matrix,
            },
        );
        try std.testing.expect(a.queueFamilies().len >= 1);
        try std.testing.expect(lim.max_texture_dimension_2d >= 4096);
    }

    // 2. Request primary (hardware-preferred) adapter.
    const hw = try inst.requestAdapter(.{ .power_preference = .high_performance });
    std.debug.print("Selected primary adapter: {s}\n", .{hw.getInfo().nameSlice()});

    // 3. Verify unsupported feature rejection on hardware adapter if it lacks mesh_shader.
    if (!hw.features().experimental_mesh_shader) {
        var diag: gpu.DeviceRequestDiagnostic = .{};
        try std.testing.expectError(error.UnsupportedFeature, hw.requestDevice(alloc, .{
            .required_features = .{ .experimental_mesh_shader = true },
        }, &diag));
        try std.testing.expect(diag.missing_features.experimental_mesh_shader);
        std.debug.print("PASS: rejected unsupported experimental_mesh_shader on {s}\n", .{hw.getInfo().nameSlice()});
    }

    // 4. Verify limit rejection when requesting beyond adapter limits.
    {
        var diag: gpu.DeviceRequestDiagnostic = .{};
        var impossible = gpu.GranularLimits.defaultWebgpu();
        impossible.max_texture_dimension_2d = 1 << 30;
        try std.testing.expectError(error.LimitExceeded, hw.requestDevice(alloc, .{
            .required_limits = impossible,
        }, &diag));
        try std.testing.expectEqualStrings("max_texture_dimension_2d", diag.limit_violation.?.field);
        std.debug.print("PASS: rejected excessive max_texture_dimension_2d limit\n", .{});
    }

    // 5. Verify fallback adapter (e.g. llvmpipe) selection and experimental feature negotiation if present.
    if (inst.requestAdapter(.{ .force_fallback_adapter = true })) |fb| {
        std.debug.print("Found fallback adapter: {s}\n", .{fb.getInfo().nameSlice()});
        if (fb.features().experimental_mesh_shader) {
            var fb_dev = try fb.requestDevice(alloc, .{
                .required_features = .{ .experimental_mesh_shader = true },
                .validation = .report,
            }, null);
            defer fb_dev.deinit();
            try std.testing.expect(fb_dev.enabled_features.experimental_mesh_shader);
            std.debug.print("PASS: negotiated experimental_mesh_shader on {s}\n", .{fb.getInfo().nameSlice()});
        }
    } else |_| {}

    // 6. Negotiate real hardware OwnedDevice + Queue and execute compute via independent CommandEncoder!
    const req_features: gpu.FeatureSet = .{
        .timestamp_query = hw.features().timestamp_query,
        .multi_draw_indirect = hw.features().multi_draw_indirect,
        .subgroup = hw.features().subgroup,
    };
    var owned = try hw.requestDevice(alloc, .{
        .label = "slice5-hw",
        .required_features = req_features,
        .validation = .report,
    }, null);
    defer owned.deinit();

    var reflected = try owned.device.createComputeShaderFromSpirv(alloc, &math_spv, .{}, null);
    defer reflected.deinit(&owned.device);
    const pip = try owned.device.createPipeline(.{ .shader = reflected.shader, .compute = true });
    defer owned.device.destroy(pip);

    var zeros: [1024]u32 = @splat(0);
    const buf = try owned.device.createBuffer(.{
        .usage = .{ .storage = true, .copy_src = true },
        .data = std.mem.sliceAsBytes(&zeros),
    });
    defer owned.device.destroy(buf);
    const view = try owned.device.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer owned.device.destroy(view);

    // Record compute pass on a worker thread using an independent CommandEncoder!
    const Worker = struct {
        fn run(
            a: std.mem.Allocator,
            dev_id: u32,
            p: gpu.Pipeline,
            v: gpu.View,
            out: *?gpu.CommandBuffer,
        ) void {
            var enc = gpu.CommandEncoder.init(a, dev_id, "worker-compute") catch return;
            defer enc.deinit();
            var pass = enc.beginComputePass("squares") catch return;
            pass.setPipeline(p) catch return;
            pass.setBindings(.{ .views = &.{v} }) catch return;
            pass.dispatchWorkgroups(16, 1, 1) catch return;
            pass.end() catch return;
            out.* = enc.finish() catch null;
        }
    };
    var recorded_cb: ?gpu.CommandBuffer = null;
    const th = try std.Thread.spawn(.{}, Worker.run, .{ alloc, owned.device.identity(), pip, view, &recorded_cb });
    th.join();
    try std.testing.expect(recorded_cb != null);
    defer recorded_cb.?.deinit();

    // Submit finished CommandBuffer through Queue and verify monotonic completion serial.
    var list = [_]*gpu.CommandBuffer{&recorded_cb.?};
    const serial = try owned.queue.submit(&list);
    try std.testing.expectEqual(@as(gpu.SubmissionSerial, 1), serial);
    try std.testing.expectEqual(@as(gpu.SubmissionSerial, 1), owned.queue.lastCompletedSerial());
    // Double submit must be rejected cleanly.
    try std.testing.expectError(error.CommandBufferAlreadySubmitted, owned.queue.submit(&list));

    owned.waitIdle();

    // Read back and verify all 1,024 outputs bit-for-bit against oracle i*i + 7.
    var out_words: [1024]u32 = @splat(0);
    try owned.device.readBuffer(buf, 0, std.mem.sliceAsBytes(&out_words));
    for (out_words, 0..) |v, i| {
        try std.testing.expectEqual(@as(u32, @intCast(i * i + 7)), v);
    }
    std.debug.print("PASS: Instance -> Adapter -> OwnedDevice -> worker-thread CommandEncoder -> Queue.submit verified 1024/1024 GPU outputs on {s}\n", .{hw.getInfo().nameSlice()});
}
