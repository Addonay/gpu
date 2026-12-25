//! First-class native Zig compute shader compiled directly by Zig 0.17.1's
//! `spirv32-vulkan` backend (`use_llvm = false, use_lld = false`).
//!
//! Semantically identical to `compare/math.comp`:
//!   `layout(local_size_x=64) in;`
//!   `layout(set=1, binding=0, std430) buffer Result { uint x[]; } result;`
//!   `result.x[i] = i * i + 7;`
const std = @import("std");

const ResultBlock = extern struct {
    x: @SpirvType(.{ .runtime_array = u32 }),
};

const result = @extern(*addrspace(.storage_buffer) ResultBlock, .{
    .name = "result",
    .decoration = .{ .descriptor = .{ .set = 1, .binding = 0 } },
});

fn computeMain() callconv(.{ .spirv_kernel = .{ .x = 64, .y = 1, .z = 1 } }) void {
    const i: u32 = std.spirv.global_invocation_id[0];
    result.x[i] = i *% i +% 7;
}

comptime {
    @export(&computeMain, .{ .name = "main" });
}
