//! Pure-Zig Portable Shader IR -> WGSL source writer.
const std = @import("std");
const ir = @import("../ir.zig");

pub const Options = struct {
    explicit_types: bool = false,
};

pub fn write(allocator: std.mem.Allocator, mod: *const ir.Module, _: Options) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var w: Writer = .{ .allocator = allocator, .mod = mod, .buf = &buf };
    try w.writeModule();
    return buf.toOwnedSlice(allocator);
}

const Writer = struct {
    allocator: std.mem.Allocator,
    mod: *const ir.Module,
    buf: *std.ArrayList(u8),

    fn emit(self: *Writer, s: []const u8) !void {
        try self.buf.appendSlice(self.allocator, s);
    }

    fn fmt(self: *Writer, comptime format: []const u8, args: anytype) !void {
        var tmp: [256]u8 = undefined;
        const slice = std.fmt.bufPrint(&tmp, format, args) catch return error.OutOfMemory;
        try self.emit(slice);
    }

    fn writeModule(self: *Writer) !void {
        // Structs
        for (self.mod.types.items.items, 0..) |t, ti| {
            if (t.inner != .struct_type) continue;
            const sname = t.name orelse "Struct";
            try self.fmt("struct {s}", .{sname});
            if (t.name == null) try self.fmt("_{d}", .{ti});
            try self.emit(" {\n");
            for (t.inner.struct_type.members, 0..) |m, mi| {
                try self.emit("    ");
                if (m.binding) |b| {
                    try self.writeBinding(b);
                    try self.emit(" ");
                }
                if (m.name) |mn| try self.emit(mn) else try self.fmt("member_{d}", .{mi});
                try self.emit(": ");
                try self.writeType(m.ty);
                try self.emit(",\n");
            }
            try self.emit("}\n\n");
        }

        // Overrides
        for (self.mod.overrides.items.items, 0..) |ov, oi| {
            if (ov.id) |id| try self.fmt("@id({d}) ", .{id});
            try self.emit("override ");
            if (ov.name) |n| try self.emit(n) else try self.fmt("ov_{d}", .{oi});
            try self.emit(": ");
            try self.writeType(ov.ty);
            if (ov.init) |ih| {
                try self.emit(" = ");
                try self.writeGlobalExpr(ih);
            }
            try self.emit(";\n");
        }

        // Globals
        for (self.mod.global_variables.items.items, 0..) |gv, gi| {
            if (gv.binding) |rb| try self.fmt("@group({d}) @binding({d})\n", .{ rb.group, rb.binding });
            try self.emit("var");
            switch (gv.space) {
                .uniform => try self.emit("<uniform>"),
                .storage => |acc| if (acc.store) try self.emit("<storage, read_write>") else try self.emit("<storage, read>"),
                .workgroup => try self.emit("<workgroup>"),
                .private => try self.emit("<private>"),
                .immediate => try self.emit("<immediate>"),
                .handle, .function => {},
            }
            try self.emit(" ");
            if (gv.name) |n| try self.emit(n) else try self.fmt("global_{d}", .{gi});
            try self.emit(": ");
            try self.writeType(gv.ty);
            try self.emit(";\n");
        }
        if (self.mod.global_variables.len() > 0) try self.emit("\n");

        // Helper functions
        for (self.mod.functions.items.items, 0..) |*f, fi| {
            try self.writeFunction(f, null, fi);
            try self.emit("\n");
        }

        // Entry points
        for (self.mod.entry_points.items) |*ep| {
            switch (ep.stage) {
                .vertex => try self.emit("@vertex\n"),
                .fragment => {
                    if (ep.early_depth_test != null) try self.emit("@early_depth_test(force)\n");
                    try self.emit("@fragment\n");
                },
                .compute => try self.fmt("@compute @workgroup_size({d}, {d}, {d})\n", .{ ep.workgroup_size[0], ep.workgroup_size[1], ep.workgroup_size[2] }),
                else => try self.emit("@compute @workgroup_size(1, 1, 1)\n"),
            }
            try self.writeFunction(&ep.function, ep.name, 0);
            try self.emit("\n");
        }
    }

    fn writeBinding(self: *Writer, b: ir.Binding) !void {
        switch (b) {
            .built_in => |bi| try self.fmt("@builtin({s})", .{@tagName(bi)}),
            .location => |loc| {
                try self.fmt("@location({d})", .{loc.location});
                if (loc.interpolation) |interp| try self.fmt(" @interpolate({s})", .{@tagName(interp)});
            },
        }
    }

    fn writeScalar(self: *Writer, s: ir.Scalar) !void {
        switch (s.kind) {
            .bool => try self.emit("bool"),
            .sint, .abstract_int => try self.emit(if (s.width == 8) "i64" else "i32"),
            .uint => try self.emit(if (s.width == 8) "u64" else "u32"),
            .float, .abstract_float => try self.emit(if (s.width == 2) "f16" else if (s.width == 8) "f64" else "f32"),
        }
    }

    fn writeType(self: *Writer, th: ir.TypeHandle) !void {
        const t = self.mod.types.get(th) orelse return;
        switch (t.inner) {
            .scalar => |s| try self.writeScalar(s),
            .vector => |v| {
                try self.fmt("vec{d}<", .{v.size.count()});
                try self.writeScalar(v.scalar);
                try self.emit(">");
            },
            .matrix => |m| {
                try self.fmt("mat{d}x{d}<", .{ m.columns.count(), m.rows.count() });
                try self.writeScalar(m.scalar);
                try self.emit(">");
            },
            .atomic => |s| {
                try self.emit("atomic<");
                try self.writeScalar(s);
                try self.emit(">");
            },
            .array => |arr| {
                try self.emit("array<");
                try self.writeType(arr.base);
                switch (arr.size) {
                    .constant => |n| try self.fmt(", {d}", .{n}),
                    .pending => |oh| {
                        try self.emit(", ");
                        if (self.mod.overrides.get(oh).?.name) |n| try self.emit(n) else try self.fmt("ov_{d}", .{oh.index()});
                    },
                    .dynamic => {},
                }
                try self.emit(">");
            },
            .struct_type => {
                if (t.name) |n| try self.emit(n) else try self.fmt("Struct_{d}", .{th.index()});
            },
            .sampler => |s| try self.emit(if (s.comparison) "sampler_comparison" else "sampler"),
            .image => |im| {
                const dim_s = switch (im.dim) {
                    .d1 => "1d",
                    .d2 => "2d",
                    .d3 => "3d",
                    .cube => "cube",
                };
                switch (im.class) {
                    .sampled => |sp| {
                        try self.fmt("texture_{s}{s}{s}<", .{ if (sp.multi) "multisampled_" else "", dim_s, if (im.arrayed) "_array" else "" });
                        try self.writeScalar(.{ .kind = sp.kind, .width = 4 });
                        try self.emit(">");
                    },
                    .depth => |dp| try self.fmt("texture_depth_{s}{s}{s}", .{ if (dp.multi) "multisampled_" else "", dim_s, if (im.arrayed) "_array" else "" }),
                    .storage => |st| try self.fmt("texture_storage_{s}{s}<rgba8unorm, {s}>", .{ dim_s, if (im.arrayed) "_array" else "", if (st.access.load and st.access.store) "read_write" else if (st.access.store) "write" else "read" }),
                    .external => try self.emit("texture_external"),
                }
            },
            else => try self.emit("u32"),
        }
    }

    fn writeLiteral(self: *Writer, lit: ir.Literal) !void {
        switch (lit) {
            .bool => |b| try self.emit(if (b) "true" else "false"),
            .u32 => |v| try self.fmt("{d}u", .{v}),
            .i32 => |v| try self.fmt("{d}i", .{v}),
            .u64 => |v| try self.fmt("{d}u", .{v}),
            .i64 => |v| try self.fmt("{d}i", .{v}),
            .f32 => |v| try self.fmt("{d:.6}", .{v}),
            .f16 => |v| try self.fmt("{d:.4}h", .{@as(f32, @floatCast(v))}),
            .f64 => |v| try self.fmt("{d:.6}", .{v}),
            .abstract_int => |v| try self.fmt("{d}", .{v}),
            .abstract_float => |v| try self.fmt("{d:.6}", .{v}),
        }
    }

    fn writeGlobalExpr(self: *Writer, eh: ir.ExprHandle) !void {
        const expr = self.mod.global_expressions.get(eh) orelse return;
        switch (expr.*) {
            .literal => |l| try self.writeLiteral(l),
            else => try self.emit("0"),
        }
    }

    fn writeFunction(self: *Writer, f: *const ir.Function, ep_name: ?[]const u8, fi: usize) !void {
        try self.emit("fn ");
        if (ep_name) |n| try self.emit(n) else if (f.name) |n| try self.emit(n) else try self.fmt("fn_{d}", .{fi});
        try self.emit("(");
        for (f.arguments.items, 0..) |arg, ai| {
            if (ai > 0) try self.emit(", ");
            if (arg.binding) |b| {
                try self.writeBinding(b);
                try self.emit(" ");
            }
            if (arg.name) |n| try self.emit(n) else try self.fmt("arg_{d}", .{ai});
            try self.emit(": ");
            try self.writeType(arg.ty);
        }
        try self.emit(")");
        if (f.result) |res| {
            try self.emit(" -> ");
            if (res.binding) |b| {
                try self.writeBinding(b);
                try self.emit(" ");
            }
            try self.writeType(res.ty);
        }
        try self.emit(" {\n");
        for (f.local_variables.items.items, 0..) |lv, li| {
            try self.emit("    var ");
            if (lv.name) |n| try self.emit(n) else try self.fmt("local_{d}", .{li});
            try self.emit(": ");
            try self.writeType(lv.ty);
            try self.emit(";\n");
        }
        try self.writeBlock(f, &f.body, 1);
        try self.emit("}\n");
    }

    fn indent(self: *Writer, level: u32) !void {
        for (0..level) |_| try self.emit("    ");
    }

    fn writeBlock(self: *Writer, f: *const ir.Function, blk: *const ir.Block, level: u32) !void {
        for (blk.statements.items) |stmt| {
            switch (stmt) {
                .emit => {},
                .block => |*sub| {
                    try self.indent(level);
                    try self.emit("{\n");
                    try self.writeBlock(f, sub, level + 1);
                    try self.indent(level);
                    try self.emit("}\n");
                },
                .store => |st| {
                    try self.indent(level);
                    try self.writeExpr(f, st.pointer);
                    try self.emit(" = ");
                    try self.writeExpr(f, st.value);
                    try self.emit(";\n");
                },
                .if_stmt => |*is| {
                    try self.indent(level);
                    try self.emit("if (");
                    try self.writeExpr(f, is.condition);
                    try self.emit(") {\n");
                    try self.writeBlock(f, &is.accept, level + 1);
                    try self.indent(level);
                    if (is.reject.statements.items.len > 0) {
                        try self.emit("} else {\n");
                        try self.writeBlock(f, &is.reject, level + 1);
                        try self.indent(level);
                    }
                    try self.emit("}\n");
                },
                .loop => |*lp| {
                    try self.indent(level);
                    try self.emit("loop {\n");
                    try self.writeBlock(f, &lp.body, level + 1);
                    if (lp.continuing.statements.items.len > 0 or lp.break_if != null) {
                        try self.indent(level + 1);
                        try self.emit("continuing {\n");
                        try self.writeBlock(f, &lp.continuing, level + 2);
                        if (lp.break_if) |bi| {
                            try self.indent(level + 2);
                            try self.emit("break if ");
                            try self.writeExpr(f, bi);
                            try self.emit(";\n");
                        }
                        try self.indent(level + 1);
                        try self.emit("}\n");
                    }
                    try self.indent(level);
                    try self.emit("}\n");
                },
                .break_stmt => {
                    try self.indent(level);
                    try self.emit("break;\n");
                },
                .continue_stmt => {
                    try self.indent(level);
                    try self.emit("continue;\n");
                },
                .return_stmt => |rv| {
                    try self.indent(level);
                    if (rv) |e| {
                        try self.emit("return ");
                        try self.writeExpr(f, e);
                        try self.emit(";\n");
                    } else try self.emit("return;\n");
                },
                .kill => {
                    try self.indent(level);
                    try self.emit("discard;\n");
                },
                .barrier => |b| {
                    try self.indent(level);
                    if (b.workgroup) try self.emit("workgroupBarrier();\n") else if (b.texture) try self.emit("textureBarrier();\n") else try self.emit("storageBarrier();\n");
                },
                .image_store => |is| {
                    try self.indent(level);
                    try self.emit("textureStore(");
                    try self.writeExpr(f, is.image);
                    try self.emit(", ");
                    try self.writeExpr(f, is.coordinate);
                    try self.emit(", ");
                    try self.writeExpr(f, is.value);
                    try self.emit(");\n");
                },
                else => {},
            }
        }
    }

    fn writeExpr(self: *Writer, f: *const ir.Function, eh: ir.ExprHandle) !void {
        const expr = f.expressions.get(eh) orelse return;
        switch (expr.*) {
            .literal => |l| try self.writeLiteral(l),
            .constant => |ch| {
                const c = self.mod.constants.get(ch).?;
                if (c.name) |n| try self.emit(n) else try self.writeGlobalExpr(c.init);
            },
            .override => |oh| {
                const ov = self.mod.overrides.get(oh).?;
                if (ov.name) |n| try self.emit(n) else try self.fmt("ov_{d}", .{oh.index()});
            },
            .zero_value => |th| {
                try self.writeType(th);
                try self.emit("()");
            },
            .function_argument => |idx| {
                if (f.arguments.items[idx].name) |n| try self.emit(n) else try self.fmt("arg_{d}", .{idx});
            },
            .global_variable => |gh| {
                const gv = self.mod.global_variables.get(gh).?;
                if (gv.name) |n| try self.emit(n) else try self.fmt("global_{d}", .{gh.index()});
            },
            .local_variable => |lh| {
                const lv = f.local_variables.get(lh).?;
                if (lv.name) |n| try self.emit(n) else try self.fmt("local_{d}", .{lh.index()});
            },
            .load => |l| try self.writeExpr(f, l.pointer),
            .access => |a| {
                try self.writeExpr(f, a.base);
                try self.emit("[");
                try self.writeExpr(f, a.index);
                try self.emit("]");
            },
            .access_index => |ai| {
                const base_ty = self.inferExprType(f, ai.base);
                try self.writeExpr(f, ai.base);
                if (base_ty) |bth| {
                    const bt = self.mod.types.get(bth).?;
                    if (bt.inner == .struct_type and ai.index < bt.inner.struct_type.members.len) {
                        const m = bt.inner.struct_type.members[ai.index];
                        try self.emit(".");
                        if (m.name) |mn| try self.emit(mn) else try self.fmt("member_{d}", .{ai.index});
                        return;
                    }
                    if (bt.inner == .vector and ai.index < 4) {
                        const ch = "xyzw"[ai.index];
                        try self.fmt(".{c}", .{ch});
                        return;
                    }
                }
                try self.fmt("[{d}u]", .{ai.index});
            },
            .swizzle => |sw| {
                try self.writeExpr(f, sw.vector);
                try self.emit(".");
                for (0..sw.size.count()) |ci| try self.fmt("{c}", .{sw.pattern[ci].char()});
            },
            .splat => |s| {
                try self.fmt("vec{d}(", .{s.size.count()});
                try self.writeExpr(f, s.value);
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
            .unary => |u| {
                try self.emit(switch (u.op) {
                    .negate => "(-",
                    .logical_not => "(!",
                    .bitwise_not => "(~",
                });
                try self.writeExpr(f, u.expr);
                try self.emit(")");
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
            .select => |s| {
                try self.emit("select(");
                try self.writeExpr(f, s.reject);
                try self.emit(", ");
                try self.writeExpr(f, s.accept);
                try self.emit(", ");
                try self.writeExpr(f, s.condition);
                try self.emit(")");
            },
            .math => |m| {
                try self.fmt("{s}(", .{@tagName(m.fun)});
                try self.writeExpr(f, m.arg);
                if (m.arg1) |a1| {
                    try self.emit(", ");
                    try self.writeExpr(f, a1);
                }
                if (m.arg2) |a2| {
                    try self.emit(", ");
                    try self.writeExpr(f, a2);
                }
                try self.emit(")");
            },
            .as => |a| {
                if (a.convert) |w| {
                    try self.writeScalar(.{ .kind = a.kind, .width = w });
                    try self.emit("(");
                    try self.writeExpr(f, a.expr);
                    try self.emit(")");
                } else {
                    try self.emit("bitcast<");
                    try self.writeScalar(.{ .kind = a.kind, .width = 4 });
                    try self.emit(">(");
                    try self.writeExpr(f, a.expr);
                    try self.emit(")");
                }
            },
            .image_sample => |is| {
                try self.emit(if (is.level == .exact) "textureSampleLevel(" else "textureSample(");
                try self.writeExpr(f, is.image);
                try self.emit(", ");
                try self.writeExpr(f, is.sampler);
                try self.emit(", ");
                try self.writeExpr(f, is.coordinate);
                if (is.level == .exact) {
                    try self.emit(", ");
                    try self.writeExpr(f, is.level.exact);
                }
                try self.emit(")");
            },
            .array_length => |al| {
                try self.emit("arrayLength(&");
                try self.writeExpr(f, al);
                try self.emit(")");
            },
            else => try self.emit("0u"),
        }
    }

    fn inferExprType(self: *const Writer, f: *const ir.Function, eh: ir.ExprHandle) ?ir.TypeHandle {
        const expr = f.expressions.get(eh) orelse return null;
        return switch (expr.*) {
            .global_variable => |gh| self.mod.global_variables.get(gh).?.ty,
            .local_variable => |lh| f.local_variables.get(lh).?.ty,
            .function_argument => |idx| f.arguments.items[idx].ty,
            .load => |l| self.inferExprType(f, l.pointer),
            .access_index => |ai| blk: {
                const bt = self.inferExprType(f, ai.base) orelse break :blk null;
                const ty = self.mod.types.get(bt) orelse break :blk null;
                break :blk switch (ty.inner) {
                    .struct_type => |st| if (ai.index < st.members.len) st.members[ai.index].ty else null,
                    .array => |a| a.base,
                    else => null,
                };
            },
            else => null,
        };
    }
};

test "SPIR-V math.spv -> IR -> WGSL emits valid WGSL" {
    const alloc = std.testing.allocator;
    const spv_front = @import("../front/spv.zig");
    var diag: spv_front.Diagnostic = .{};
    var mod = try spv_front.parseBytes(alloc, @embedFile("compare_math_spv"), &diag);
    defer mod.deinit();

    const wgsl_out = try write(alloc, &mod, .{});
    defer alloc.free(wgsl_out);
    try std.testing.expect(std.mem.indexOf(u8, wgsl_out, "@compute @workgroup_size(64, 1, 1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl_out, "@group(1) @binding(0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl_out, "var<storage, read_write>") != null);
}
