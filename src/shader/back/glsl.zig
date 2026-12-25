//! Pure-Zig Portable Shader IR -> Desktop GLSL (330/430/450) & GLSL ES (300/310/320) writer.
const std = @import("std");
const ir = @import("../ir.zig");

pub const Version = union(enum) {
    desktop: u16, // e.g. 330, 430, 450
    embedded: u16, // e.g. 300, 310, 320
};

pub const Options = struct {
    version: Version = .{ .desktop = 450 },
    entry_point: ?[]const u8 = null,
    vulkan_semantics: bool = false,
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
            .float, .abstract_float => try self.emit(if (s.width == 8) "double" else "float"),
        }
    }

    fn writeType(self: *Writer, th: ir.TypeHandle) !void {
        const t = self.mod.types.get(th) orelse return;
        switch (t.inner) {
            .scalar => |s| try self.writeScalar(s),
            .vector => |v| {
                const pfx = switch (v.scalar.kind) {
                    .bool => "bvec",
                    .sint, .abstract_int => "ivec",
                    .uint => "uvec",
                    .float, .abstract_float => if (v.scalar.width == 8) "dvec" else "vec",
                };
                try self.fmt("{s}{d}", .{ pfx, v.size.count() });
            },
            .matrix => |m| try self.fmt("mat{d}x{d}", .{ m.columns.count(), m.rows.count() }),
            .struct_type => if (t.name) |n| try self.emit(n) else try self.fmt("Struct_{d}", .{th.index()}),
            else => try self.emit("uint"),
        }
    }

    fn writeModule(self: *Writer) !void {
        switch (self.opts.version) {
            .desktop => |v| try self.fmt("#version {d} core\n", .{v}),
            .embedded => |v| try self.fmt("#version {d} es\nprecision highp float;\nprecision highp int;\n", .{v}),
        }

        const ep: *const ir.EntryPoint = blk: {
            for (self.mod.entry_points.items) |*e| {
                if (self.opts.entry_point == null or std.mem.eql(u8, e.name, self.opts.entry_point.?)) break :blk e;
            }
            return error.MissingEntryPoint;
        };

        if (ep.stage == .compute) {
            try self.fmt("layout(local_size_x = {d}, local_size_y = {d}, local_size_z = {d}) in;\n\n", .{
                ep.workgroup_size[0],
                ep.workgroup_size[1],
                ep.workgroup_size[2],
            });
        }

        // Globals
        for (self.mod.global_variables.items.items, 0..) |gv, gi| {
            const gname = gv.name orelse "global";
            const rb = gv.binding orelse ir.ResourceBinding{ .group = 0, .binding = @intCast(gi) };
            const ty = self.mod.types.get(gv.ty).?;
            switch (gv.space) {
                .uniform => {
                    if (self.opts.vulkan_semantics) {
                        try self.fmt("layout(set = {d}, binding = {d}, std140) uniform ", .{ rb.group, rb.binding });
                    } else {
                        try self.fmt("layout(binding = {d}, std140) uniform ", .{rb.binding});
                    }
                    try self.writeBlockDecl(ty, gname, gi);
                },
                .storage => |acc| {
                    if (self.opts.vulkan_semantics) {
                        try self.fmt("layout(set = {d}, binding = {d}, std430) {s}buffer ", .{ rb.group, rb.binding, if (!acc.store) "readonly " else "" });
                    } else {
                        try self.fmt("layout(binding = {d}, std430) {s}buffer ", .{ rb.binding, if (!acc.store) "readonly " else "" });
                    }
                    try self.writeBlockDecl(ty, gname, gi);
                },
                .workgroup => {
                    try self.emit("shared ");
                    try self.writeType(gv.ty);
                    try self.fmt(" {s};\n", .{gname});
                },
                else => {},
            }
        }
        try self.emit("\n");

        // Stage IO declarations
        for (ep.function.arguments.items, 0..) |arg, ai| {
            if (arg.binding) |b| switch (b) {
                .location => |loc| {
                    try self.fmt("layout(location = {d}) in ", .{loc.location});
                    try self.writeType(arg.ty);
                    try self.emit(" ");
                    if (arg.name) |n| try self.emit(n) else try self.fmt("in_{d}", .{ai});
                    try self.emit(";\n");
                },
                .built_in => {},
            };
        }
        if (ep.function.result) |res| {
            if (res.binding) |b| switch (b) {
                .location => |loc| {
                    try self.fmt("layout(location = {d}) out ", .{loc.location});
                    try self.writeType(res.ty);
                    try self.emit(" _stage_out;\n");
                },
                .built_in => {},
            };
        }

        try self.emit("void main() {\n");
        for (ep.function.local_variables.items.items, 0..) |lv, li| {
            try self.emit("    ");
            try self.writeType(lv.ty);
            try self.emit(" ");
            if (lv.name) |n| try self.emit(n) else try self.fmt("local_{d}", .{li});
            try self.emit(";\n");
        }
        try self.writeBlock(&ep.function, &ep.function.body, ep, 1);
        try self.emit("}\n");
    }

    fn writeBlockDecl(self: *Writer, ty: *const ir.Type, inst_name: []const u8, gi: usize) !void {
        if (ty.inner == .struct_type) {
            if (ty.name) |sn| try self.emit(sn) else try self.fmt("Block_{d}", .{gi});
            try self.emit(" {\n");
            for (ty.inner.struct_type.members, 0..) |m, mi| {
                const mt = self.mod.types.get(m.ty).?;
                try self.emit("    ");
                if (mt.inner == .array) {
                    try self.writeType(mt.inner.array.base);
                    try self.emit(" ");
                    if (m.name) |mn| try self.emit(mn) else try self.fmt("m_{d}", .{mi});
                    switch (mt.inner.array.size) {
                        .constant => |n| try self.fmt("[{d}];\n", .{n}),
                        else => try self.emit("[];\n"),
                    }
                } else {
                    try self.writeType(m.ty);
                    try self.emit(" ");
                    if (m.name) |mn| try self.emit(mn) else try self.fmt("m_{d}", .{mi});
                    try self.emit(";\n");
                }
            }
            try self.fmt("}} {s};\n", .{inst_name});
        } else {
            try self.fmt("Block_{d} {{ uint value; }} {s};\n", .{ gi, inst_name });
        }
    }

    fn writeBlock(self: *Writer, f: *const ir.Function, blk: *const ir.Block, ep: *const ir.EntryPoint, level: u32) !void {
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
                    try self.writeBlock(f, &is.accept, ep, level + 1);
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("}\n");
                },
                .barrier => {
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("barrier();\n");
                },
                .kill => {
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("discard;\n");
                },
                .return_stmt => |rv| {
                    if (rv) |e| {
                        for (0..level) |_| try self.emit("    ");
                        if (ep.function.result) |res| {
                            if (res.binding != null and res.binding.? == .built_in and res.binding.?.built_in == .position) {
                                try self.emit("gl_Position = ");
                            } else {
                                try self.emit("_stage_out = ");
                            }
                            try self.writeExpr(f, e);
                            try self.emit(";\n");
                        }
                    }
                    for (0..level) |_| try self.emit("    ");
                    try self.emit("return;\n");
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
            .function_argument => |idx| {
                const arg = f.arguments.items[idx];
                if (arg.binding) |b| if (b == .built_in) {
                    try self.emit(switch (b.built_in) {
                        .global_invocation_id => "gl_GlobalInvocationID",
                        .local_invocation_id => "gl_LocalInvocationID",
                        .local_invocation_index => "gl_LocalInvocationIndex",
                        .workgroup_id => "gl_WorkGroupID",
                        .num_workgroups => "gl_NumWorkGroups",
                        .vertex_index => if (self.opts.vulkan_semantics) "uint(gl_VertexIndex)" else "uint(gl_VertexID)",
                        .instance_index => if (self.opts.vulkan_semantics) "uint(gl_InstanceIndex)" else "uint(gl_InstanceID)",
                        .position => "gl_FragCoord",
                        .front_facing => "gl_FrontFacing",
                        else => "gl_GlobalInvocationID",
                    });
                    return;
                };
                if (arg.name) |n| try self.emit(n) else try self.fmt("in_{d}", .{idx});
            },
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

test "GLSL backend emits both desktop GLSL 450 and GLSL ES 310" {
    const alloc = std.testing.allocator;
    const spv_front = @import("../front/spv.zig");
    var diag: spv_front.Diagnostic = .{};
    var mod = try spv_front.parseBytes(alloc, @embedFile("compare_math_spv"), &diag);
    defer mod.deinit();

    const glsl450 = try write(alloc, &mod, .{ .version = .{ .desktop = 450 }, .vulkan_semantics = true });
    defer alloc.free(glsl450);
    try std.testing.expect(std.mem.indexOf(u8, glsl450, "#version 450 core") != null);
    try std.testing.expect(std.mem.indexOf(u8, glsl450, "layout(set = 1, binding = 0, std430) buffer Result") != null);

    const gles310 = try write(alloc, &mod, .{ .version = .{ .embedded = 310 } });
    defer alloc.free(gles310);
    try std.testing.expect(std.mem.indexOf(u8, gles310, "#version 310 es") != null);
    try std.testing.expect(std.mem.indexOf(u8, gles310, "precision highp float;") != null);
}
