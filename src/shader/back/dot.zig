//! Pure-Zig Portable Shader IR -> GraphViz DOT visualization writer.
const std = @import("std");
const ir = @import("../ir.zig");

pub fn write(allocator: std.mem.Allocator, mod: *const ir.Module) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "digraph Module {\n");
    var tmp: [256]u8 = undefined;
    for (mod.global_variables.items.items, 0..) |gv, gi| {
        const line = std.fmt.bufPrint(&tmp, "  g{d} [shape=box label=\"global {s} ({s})\"];\n", .{
            gi,
            gv.name orelse "unnamed",
            @tagName(gv.space),
        }) catch return error.OutOfMemory;
        try buf.appendSlice(allocator, line);
    }
    for (mod.entry_points.items, 0..) |ep, ei| {
        const line = std.fmt.bufPrint(&tmp, "  ep{d} [shape=ellipse label=\"{s} {s} ({d}x{d}x{d})\"];\n", .{
            ei,
            @tagName(ep.stage),
            ep.name,
            ep.workgroup_size[0],
            ep.workgroup_size[1],
            ep.workgroup_size[2],
        }) catch return error.OutOfMemory;
        try buf.appendSlice(allocator, line);
        for (ep.function.expressions.items.items) |expr| {
            if (expr == .global_variable) {
                const edge = std.fmt.bufPrint(&tmp, "  ep{d} -> g{d};\n", .{ ei, expr.global_variable.index() }) catch return error.OutOfMemory;
                try buf.appendSlice(allocator, edge);
            }
        }
    }
    try buf.appendSlice(allocator, "}\n");
    return buf.toOwnedSlice(allocator);
}

test "DOT writer emits valid GraphViz graph" {
    const alloc = std.testing.allocator;
    const spv_front = @import("../front/spv.zig");
    var diag: spv_front.Diagnostic = .{};
    var mod = try spv_front.parseBytes(alloc, @embedFile("compare_math_spv"), &diag);
    defer mod.deinit();
    const dot = try write(alloc, &mod);
    defer alloc.free(dot);
    try std.testing.expect(std.mem.startsWith(u8, dot, "digraph Module {"));
    try std.testing.expect(std.mem.indexOf(u8, dot, "ep0 -> g0;") != null);
}
