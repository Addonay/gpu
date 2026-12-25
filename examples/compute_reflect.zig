//! End-to-end Vulkan compute verification for SPIR-V reflected shaders.
//!
//! 1. Derives the binding interface and pipeline layout from `compare/math.spv`
//!    without hand-entering `ShaderView`, dispatches 16 groups of 64 threads,
//!    reads back 1,024 `u32` values, checks every `i * i + 7`, and compares
//!    bit-for-bit against the hand-authored oracle path.
//! 2. Derives and executes a second shader (`affine3d.spv`) with 3D workgroup
//!    dimensions `(8, 4, 2)`, a uniform block at `(set=0, binding=2)`, a
//!    readonly storage buffer at `(set=1, binding=3)`, and a read-write output
//!    buffer at `(set=1, binding=7)`.
//! 3. Exercises negative reflection/derivation rejection on a live Vulkan Device.
const std = @import("std");
const gpu = @import("gpu");
const vk = gpu.vulkan;

const math_spv align(4) = @embedFile("compare_math_spv").*;
const affine3d_spv align(4) = @embedFile("affine3d_spv").*;

fn runMathOracle(dev: *gpu.Device, ctx: *vk.Context, out: *[1024]u32) !void {
    const shader = try dev.createShader(.{
        .stages = .{ .compute = .{ .function = .{ .code = .{ .bytecode = &math_spv }, .entry = "main" } } },
        .views = &.{.{ .slot = 0, .stage = .compute, .kind = .{ .storage_buffer = .{ .readonly = false } }, .bindings = .{ .spirv = 0 } }},
    });
    defer dev.destroy(shader);
    const pipeline = try dev.createPipeline(.{ .shader = shader, .compute = true });
    defer dev.destroy(pipeline);

    @memset(out, 0);
    const buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(out) });
    defer dev.destroy(buf);
    const view = try dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer dev.destroy(view);

    var pass = dev.beginComputePass("math-oracle");
    pass.setPipeline(pipeline);
    pass.setBindings(.{ .views = &.{view} });
    pass.dispatch(16, 1, 1);
    pass.end();
    dev.commit();
    ctx.wait_idle();
    try dev.readBuffer(buf, 0, std.mem.sliceAsBytes(out));
}

fn runMathDerived(allocator: std.mem.Allocator, dev: *gpu.Device, ctx: *vk.Context, out: *[1024]u32) !void {
    var diag: gpu.spirv.Diagnostic = .{};
    var reflected = try dev.createComputeShaderFromSpirv(allocator, &math_spv, .{ .label = "math-derived" }, &diag);
    defer reflected.deinit(dev);

    try std.testing.expect(!diag.isError());
    try std.testing.expectEqualStrings("main", reflected.interface.entry_point);
    try std.testing.expectEqual([3]u32{ 64, 1, 1 }, reflected.interface.workgroup_size);
    const result_slot = reflected.interface.viewSlotFor(1, 0) orelse return error.MissingSlot;
    try std.testing.expectEqual(@as(u5, 0), result_slot);

    const pipeline = try dev.createPipeline(.{ .shader = reflected.shader, .compute = true, .label = "math-derived-pip" });
    defer dev.destroy(pipeline);

    @memset(out, 0);
    const buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(out) });
    defer dev.destroy(buf);
    const view = try dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer dev.destroy(view);

    var views: [1]gpu.View = .{.invalid};
    views[result_slot] = view;

    var pass = dev.beginComputePass("math-derived");
    pass.setPipeline(pipeline);
    pass.setBindings(.{ .views = &views });
    pass.dispatch(1024 / reflected.interface.workgroup_size[0], 1, 1);
    pass.end();
    dev.commit();
    ctx.wait_idle();
    try dev.readBuffer(buf, 0, std.mem.sliceAsBytes(out));
}

fn runAffine3dDerived(allocator: std.mem.Allocator, dev: *gpu.Device, ctx: *vk.Context) !void {
    var diag: gpu.spirv.Diagnostic = .{};
    var reflected = try dev.createComputeShaderFromSpirv(allocator, &affine3d_spv, .{ .label = "affine3d-derived" }, &diag);
    defer reflected.deinit(dev);

    try std.testing.expect(!diag.isError());
    try std.testing.expectEqualStrings("main", reflected.interface.entry_point);
    try std.testing.expectEqual([3]u32{ 8, 4, 2 }, reflected.interface.workgroup_size);

    const ub_slot = reflected.interface.uniformSlotFor(0, 2) orelse return error.MissingSlot;
    const in_slot = reflected.interface.viewSlotFor(1, 3) orelse return error.MissingSlot;
    const out_slot = reflected.interface.viewSlotFor(1, 7) orelse return error.MissingSlot;

    const pipeline = try dev.createPipeline(.{ .shader = reflected.shader, .compute = true, .label = "affine3d-pip" });
    defer dev.destroy(pipeline);

    // Dispatch 2x3x2 groups of 8x4x2 = 16x12x4 = 768 elements.
    const dim_x: u32 = 16;
    const dim_y: u32 = 12;
    const dim_z: u32 = 4;
    const total: usize = dim_x * dim_y * dim_z;

    var input: [total]u32 = undefined;
    for (&input, 0..) |*v, idx| v.* = @intCast((idx * 13 + 5) & 0xffff);
    var output: [total]u32 = @splat(0);

    const in_buf = try dev.createBuffer(.{ .usage = .{ .storage = true }, .data = std.mem.sliceAsBytes(&input) });
    defer dev.destroy(in_buf);
    const out_buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&output) });
    defer dev.destroy(out_buf);

    const in_view = try dev.createView(.{ .storage_buffer = .{ .buffer = in_buf } });
    defer dev.destroy(in_view);
    const out_view = try dev.createView(.{ .storage_buffer = .{ .buffer = out_buf } });
    defer dev.destroy(out_view);

    const Params = extern struct { scale: u32, bias: u32, stride_x: u32, stride_y: u32 };
    const params: Params = .{ .scale = 3, .bias = 19, .stride_x = dim_x, .stride_y = dim_y };

    var views: [2]gpu.View = .{ .invalid, .invalid };
    views[in_slot] = in_view;
    views[out_slot] = out_view;

    var pass = dev.beginComputePass("affine3d-derived");
    pass.setPipeline(pipeline);
    pass.setBindings(.{ .views = &views });
    pass.setUniforms(ub_slot, &params);
    pass.dispatch(
        dim_x / reflected.interface.workgroup_size[0],
        dim_y / reflected.interface.workgroup_size[1],
        dim_z / reflected.interface.workgroup_size[2],
    );
    pass.end();
    dev.commit();
    ctx.wait_idle();

    try dev.readBuffer(out_buf, 0, std.mem.sliceAsBytes(&output));
    for (output, 0..) |got, idx| {
        const expected = input[idx] * params.scale + params.bias;
        try std.testing.expectEqual(expected, got);
    }
}

fn runWgslCompiled(allocator: std.mem.Allocator, dev: *gpu.Device, ctx: *vk.Context, oracle: *const [1024]u32) !void {
    const wgsl_src =
        \\@id(0) override ADDEND: u32 = 1u;
        \\struct Result {
        \\    x: array<u32>,
        \\}
        \\@group(1) @binding(0)
        \\var<storage, read_write> result: Result;
        \\
        \\@compute @workgroup_size(64, 1, 1)
        \\fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
        \\    let i: u32 = gid.x;
        \\    result.x[i] = i * i + ADDEND;
        \\}
    ;
    var cdiag: gpu.shader.CompileDiagnostic = .{};
    var ddiag: gpu.spirv.Diagnostic = .{};
    var reflected = try dev.createComputeShaderFromWgsl(
        allocator,
        wgsl_src,
        .{ .label = "wgsl-compiled" },
        &.{.{ .key = "0", .value = 7.0 }},
        &cdiag,
        &ddiag,
    );
    defer reflected.deinit(dev);
    const pipeline = try dev.createPipeline(.{ .shader = reflected.shader, .compute = true });
    defer dev.destroy(pipeline);

    var out: [1024]u32 = @splat(0);
    const buf = try dev.createBuffer(.{ .usage = .{ .storage = true, .copy_src = true }, .data = std.mem.sliceAsBytes(&out) });
    defer dev.destroy(buf);
    const view = try dev.createView(.{ .storage_buffer = .{ .buffer = buf } });
    defer dev.destroy(view);

    var pass = dev.beginComputePass("wgsl-compiled");
    pass.setPipeline(pipeline);
    pass.setBindings(.{ .views = &.{view} });
    pass.dispatch(16, 1, 1);
    pass.end();
    dev.commit();
    ctx.wait_idle();

    try dev.readBuffer(buf, 0, std.mem.sliceAsBytes(&out));
    for (out, 0..) |v, i| try std.testing.expectEqual(oracle[i], v);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    var ctx = try vk.Context.init(.headless, .any);
    defer ctx.deinit();
    var dev = try gpu.Device.init(alloc, .{ .backend = ctx.device_options(), .validation = .report });
    defer dev.deinit();

    var oracle_data: [1024]u32 = undefined;
    var derived_data: [1024]u32 = undefined;
    try runMathOracle(&dev, &ctx, &oracle_data);
    try runMathDerived(alloc, &dev, &ctx, &derived_data);

    for (derived_data, 0..) |v, i| {
        const expected: u32 = @intCast(i * i + 7);
        try std.testing.expectEqual(expected, v);
        try std.testing.expectEqual(oracle_data[i], v);
    }

    try runAffine3dDerived(alloc, &dev, &ctx);
    try runWgslCompiled(alloc, &dev, &ctx, &oracle_data);

    // Negative check on live Vulkan Device: missing entry point & malformed bytecode.
    var diag: gpu.spirv.Diagnostic = .{};
    try std.testing.expectError(error.MissingEntryPoint, dev.createComputeShaderFromSpirv(alloc, &math_spv, .{ .entry_point = "missing_fn" }, &diag));
    try std.testing.expectEqual(gpu.spirv.DiagnosticKind.missing_entry_point, diag.kind);

    diag = .{};
    try std.testing.expectError(error.MalformedSpirv, dev.createComputeShaderFromSpirv(alloc, "bad", .{}, &diag));
    try std.testing.expectEqual(gpu.spirv.DiagnosticKind.malformed_header, diag.kind);

    std.debug.print("test-reflect OK on {s}: math.spv + affine3d.spv + WGSL(override->SPIR-V) + negative diagnostics\n", .{ctx.device_label()});
}
