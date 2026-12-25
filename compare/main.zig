const std = @import("std");
const g = @import("gpu");
const vk = g.vulkan;
pub fn main(init: std.process.Init) !void {
    const a = init.gpa;

    var ctx = try vk.Context.init(.headless, .any);
    defer ctx.deinit();
    var dev = try g.Device.init(a, .{ .backend = ctx.device_options(), .validation = .report });
    defer dev.deinit();
    std.debug.print("adapter {s} compute={}\n", .{ ctx.device_label(), dev.features().compute });
    const bytes align(4) = @embedFile("math.spv").*;
    const shader = try dev.createShader(.{ .stages = .{ .compute = .{ .function = .{ .code = .{ .bytecode = &bytes }, .entry = "main" } } }, .views = &.{.{ .slot = 0, .stage = .compute, .kind = .{ .storage_buffer = .{ .readonly = false } }, .bindings = .{ .spirv = 0 } }} });
    defer dev.destroy(shader);
    const pipeline = try dev.createPipeline(.{ .shader = shader, .compute = true });
    defer dev.destroy(pipeline);
    var data: [1024]u32 = @splat(0);
    const buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&data) });
    defer dev.destroy(buf);
    const view = try dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer dev.destroy(view);
    defer ctx.wait_idle();
    for (0..11) |round| {
        const start = std.Io.Timestamp.now(init.io, .awake);
        for (0..100) |_| {
            var pass = dev.beginComputePass("squares");
            pass.setPipeline(pipeline);
            pass.setBindings(.{ .views = &.{view} });
            pass.dispatch(16, 1, 1);
            pass.end();
            dev.commit();
        }
        ctx.wait_idle();
        const ns = start.durationTo(std.Io.Timestamp.now(init.io, .awake)).toNanoseconds();
        if (round != 0) std.debug.print("{d}\n", .{ns});
        try dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&data));
        for (data, 0..) |v, i| try std.testing.expectEqual(@as(u32, @intCast(i * i + 7)), v);
    }
}
