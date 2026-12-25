//! Native Zig compute shader sharing `shared.AffineParams` directly between
//! host CPU code and GPU SPIR-V bytecode (`set=0, binding=0` uniform buffer,
//! `set=1, binding=0` read-write storage buffer, workgroup `(64, 1, 1)`).
const std = @import("std");
const shared = @import("shared.zig");

const OutputBlock = extern struct {
    values: @SpirvType(.{ .runtime_array = u32 }),
};

const params = @extern(*addrspace(.uniform) const shared.AffineParams, .{
    .name = "params",
    .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } },
});

const out_buf = @extern(*addrspace(.storage_buffer) OutputBlock, .{
    .name = "out_buf",
    .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
});

fn computeMain() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
    const i: u32 = std.spirv.global_invocation_id[0];
    out_buf.values[i] = i *% params.mul +% params.add;
}

comptime {
    @export(&computeMain, .{ .name = "main" });
}
