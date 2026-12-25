//! Pure-Zig Portable Shader IR -> Metal Shading Language (MSL 2.0–3.1) writer.
const std = @import("std");
const ir = @import("../ir.zig");

pub const Options = struct {
    lang_version_major: u8 = 2,
    lang_version_minor: u8 = 4,
    entry_point: ?[]const u8 = null,
};

pub fn write(allocator: std.mem.Allocator, mod: *const ir.Module, opts: Options) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var w: Writer = .{ .allocator = allocator, .mod = mod, .opts = opts, .buf = &buf };
    try w.writeModule();
    return buf.toOwnedSlice(allocator);
}

const Writer = struct {
    allocator: std.mem.Allocator,
    mod: *const ir.Module,
    opts: Options,
    buf: *std.ArrayList(u8),

    fn emit(self: *Writer, s: []const u8) !void {
        try self.buf.appendSlice(self.allocator, s);
    }

    fn fmt(self: *Writer, comptime format: []const u8, args: anytype) !void {
        var tmp: [256]u8 = undefined;
        const slice = std.fmt.bufPrint(&tmp, format, args) catch return error.OutOfMemory;
        try self.emit(slice);
    }

    fn writeScalar(self: *Writer, s: ir.Scalar) !void {
        switch (s.kind) {
            .bool => try self.emit("bool"),
            .sint, .abstract_int => try self.emit("int"),
            .uint => try self.emit("uint"),
            .float, .abstract_float => try self.emit(if (s.width == 2) "half" else "float"),
        }
    }

    fn writeType(self: *Writer, th: ir.TypeHandle) !void {
        const t = self.mod.types.get(th) orelse return;
        switch (t.inner) {
            .scalar => |s| try self.writeScalar(s),
            .vector => |v| {
                try self.writeScalar(v.scalar);
                try self.fmt("{d}", .{v.size.count()});
            },
            .matrix => |m| {
                try self.writeScalar(m.scalar);
                try self.fmt("{d}x{d}", .{ m.columns.count(), m.rows.count() });
            },
            .struct_type => if (t.name) |n| try self.emit(n) else try self.fmt("Struct_{d}", .{th.index()}),
            else => try self.emit("uint"),
        }
    }

    fn writeModule(self: *Writer) !void {
        try self.emit("#include <metal_stdlib>\nusing namespace metal;\n\n");
        for (self.mod.types.items.items, 0..) |t, ti| {
            if (t.inner != .struct_type) continue;
            const sname = t.name orelse "Struct";
            try self.fmt("struct {s}", .{sname});
            if (t.name == null) try self.fmt("_{d}", .{ti});
            try self.emit(" {\n");
            for (t.inner.struct_type.members, 0..) |m, mi| {
                const mt = self.mod.types.get(m.ty).?;
                try self.emit("    ");
                if (mt.inner == .array) {
                    try self.writeType(mt.inner.array.base);
                    try self.emit(" ");
                    if (m.name) |mn| try self.emit(mn) else try self.fmt("member_{d}", .{mi});
                    switch (mt.inner.array.size) {
                        .constant => |n| try self.fmt("[{d}];\n", .{n}),
                        else => try self.emit("[1];\n"),
                    }
                } else {
                    try self.writeType(m.ty);
                    try self.emit(" ");
                    if (m.name) |mn| try self.emit(mn) else try self.fmt("member_{d}", .{mi});
                    try self.emit(";\n");
                }
            }
            try self.emit("};\n\n");
        }

        for (self.mod.entry_points.items) |*ep| {
            if (self.opts.entry_point) |wanted| if (!std.mem.eql(u8, ep.name, wanted)) continue;
            const qual = switch (ep.stage) {
                .vertex => "vertex ",
                .fragment => "fragment ",
                .compute => "kernel ",
                else => "kernel ",
            };
            try self.emit(qual);
            if (ep.function.result) |res| try self.writeType(res.ty) else try self.emit("void");
            try self.fmt(" {s}(\n", .{ep.name});

            var first = true;
            // Resource parameters
            var buf_slot: u32 = 0;
            var tex_slot: u32 = 0;
            var smp_slot: u32 = 0;
            for (self.mod.global_variables.items.items, 0..) |gv, gi| {
                const gname = gv.name orelse "global";
                switch (gv.space) {
                    .uniform => {
                        if (!first) try self.emit(",\n");
                        first = false;
                        try self.emit("    constant ");
                        try self.writeType(gv.ty);
                        try self.fmt("& {s} [[buffer({d})]]", .{ gname, buf_slot });
                        buf_slot += 1;
                    },
                    .storage => |acc| {
                        if (!first) try self.emit(",\n");
                        first = false;
                        try self.emit(if (acc.store) "    device " else "    const device ");
                        try self.writeType(gv.ty);
                        try self.fmt("& {s} [[buffer({d})]]", .{ gname, buf_slot });
                        buf_slot += 1;
                    },
                    .handle => {
                        if (!first) try self.emit(",\n");
                        first = false;
                        const ty = self.mod.types.get(gv.ty).?;
                        if (ty.inner == .sampler) {
                            try self.fmt("    sampler {s} [[sampler({d})]]", .{ gname, smp_slot });
                            smp_slot += 1;
                        } else {
                            try self.fmt("    texture2d<float> {s} [[texture({d})]]", .{ gname, tex_slot });
                            tex_slot += 1;
                        }
                    },
                    else => {
                        _ = gi;
                    },
                }
            }
            // Stage input arguments
            for (ep.function.arguments.items, 0..) |arg, ai| {
                if (!first) try self.emit(",\n");
                first = false;
                try self.emit("    ");
                try self.writeType(arg.ty);
                try self.emit(" ");
                if (arg.name) |n| try self.emit(n) else try self.fmt("arg_{d}", .{ai});
                if (arg.binding) |b| switch (b) {
                    .built_in => |bi| try self.emit(switch (bi) {
                        .global_invocation_id => " [[thread_position_in_grid]]",
                        .local_invocation_id => " [[thread_position_in_threadgroup]]",
                        .local_invocation_index => " [[thread_index_in_threadgroup]]",
                        .workgroup_id => " [[threadgroup_position_in_grid]]",
                        .num_workgroups => " [[threadgroups_per_grid]]",
                        .vertex_index => " [[vertex_id]]",
                        .instance_index => " [[instance_id]]",
                        .position => " [[position]]",
                        .front_facing => " [[front_facing]]",
                        else => "",
                    }),
                    .location => |loc| try self.fmt(" [[attribute({d})]]", .{loc.location}),
                };
            }
            try self.emit("\n) {\n");
            for (ep.function.local_variables.items.items, 0..) |lv, li| {
                try self.emit("    ");
                try self.writeType(lv.ty);
                try self.emit(" ");
                if (lv.name) |n| try self.emit(n) else try self.fmt("local_{d}", .{li});
                try self.emit(";\n");
            }
            try self.writeBlock(&ep.function, &ep.function.body, 1);
            try self.emit("}\n\n");
        }
    }

    fn writeBlock(self: *Writer, f: *const ir.Function, blk: *const ir.Block, level: u32) !void {
        for (blk.statements.items) |stmt| {
            switch (stmt) {
                .store => |st| {
                    for (0..level) |_| try self.emit("    ");
                    try self.writeExpr(f, st.pointer);
                    try self.emit(" = ");
                    try self.writeExpr(f, st.value);
                    try self.emit(";\n");
                },
                .if_stmt => |*is| {
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("if (");
                    try self.writeExpr(f, is.condition);
                    try self.emit(") {\n");
                    try self.writeBlock(f, &is.accept, level + 1);
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("}\n");
                },
                .barrier => {
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("threadgroup_barrier(mem_flags::mem_threadgroup);\n");
                },
                .kill => {
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("discard_fragment();\n");
                },
                .return_stmt => |rv| {
                    for (0..level) |_| try self.emit("    ");
                    if (rv) |e| {
                        try self.emit("return ");
                        try self.writeExpr(f, e);
                        try self.emit(";\n");
                    } else try self.emit("return;\n");
                },
                else => {},
            }
        }
    }

    fn writeExpr(self: *Writer, f: *const ir.Function, eh: ir.ExprHandle) !void {
        const expr = f.expressions.get(eh) orelse return;
        switch (expr.*) {
            .literal => |l| switch (l) {
                .u32 => |v| try self.fmt("{d}u", .{v}),
                .i32 => |v| try self.fmt("{d}", .{v}),
                .f32 => |v| try self.fmt("{d:.6}", .{v}),
                .bool => |b| try self.emit(if (b) "true" else "false"),
                else => try self.emit("0"),
            },
            .function_argument => |idx| if (f.arguments.items[idx].name) |n| try self.emit(n) else try self.fmt("arg_{d}", .{idx}),
            .global_variable => |gh| if (self.mod.global_variables.get(gh).?.name) |n| try self.emit(n) else try self.fmt("global_{d}", .{gh.index()}),
            .local_variable => |lh| if (f.local_variables.get(lh).?.name) |n| try self.emit(n) else try self.fmt("local_{d}", .{lh.index()}),
            .load => |l| try self.writeExpr(f, l.pointer),
            .access => |a| {
                try self.writeExpr(f, a.base);
                try self.emit("[");
                try self.writeExpr(f, a.index);
                try self.emit("]");
            },
            .access_index => |ai| {
                try self.writeExpr(f, ai.base);
                const base_e = f.expressions.get(ai.base).?;
                if (base_e.* == .global_variable) {
                    const gv = self.mod.global_variables.get(base_e.global_variable).?;
                    const ty = self.mod.types.get(gv.ty).?;
                    if (ty.inner == .struct_type and ai.index < ty.inner.struct_type.members.len) {
                        if (ty.inner.struct_type.members[ai.index].name) |mn| {
                            try self.fmt(".{s}", .{mn});
                            return;
                        }
                    }
                }
                if (ai.index < 4) try self.fmt(".{c}", .{"xyzw"[ai.index]}) else try self.fmt("[{d}]", .{ai.index});
            },
            .binary => |b| {
                try self.emit("(");
                try self.writeExpr(f, b.left);
                try self.emit(switch (b.op) {
                    .add => " + ",
                    .subtract => " - ",
                    .multiply => " * ",
                    .divide => " / ",
                    .modulo => " % ",
                    .equal => " == ",
                    .not_equal => " != ",
                    .less => " < ",
                    .less_equal => " <= ",
                    .greater => " > ",
                    .greater_equal => " >= ",
                    .and_op => " & ",
                    .exclusive_or => " ^ ",
                    .inclusive_or => " | ",
                    .logical_and => " && ",
                    .logical_or => " || ",
                    .shift_left => " << ",
                    .shift_right => " >> ",
                });
                try self.writeExpr(f, b.right);
                try self.emit(")");
            },
            .compose => |c| {
                try self.writeType(c.ty);
                try self.emit("(");
                for (c.components, 0..) |ch, ci| {
                    if (ci > 0) try self.emit(", ");
                    try self.writeExpr(f, ch);
                }
                try self.emit(")");
            },
            else => try self.emit("0"),
        }
    }
};

test "MSL backend emits Metal kernel with thread_position_in_grid and device buffer" {
    const alloc = std.testing.allocator;
    const spv_front = @import("../front/spv.zig");
    var diag: spv_front.Diagnostic = .{};
    var mod = try spv_front.parseBytes(alloc, @embedFile("compare_math_spv"), &diag);
    defer mod.deinit();

    const msl = try write(alloc, &mod, .{});
    defer alloc.free(msl);
    try std.testing.expect(std.mem.indexOf(u8, msl, "#include <metal_stdlib>") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "kernel void main(") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "[[thread_position_in_grid]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "device Result& result [[buffer(0)]]") != null);
}
