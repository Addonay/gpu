//! Shader IR transformation, specialization, constant evaluation,
//! reachability/compaction, bounds-check policy, and reflection passes.
const std = @import("std");
const ir = @import("ir.zig");
const valid = @import("valid.zig");

pub const BoundsCheckPolicy = enum {
    unchecked,
    restrict,
    read_zero_skip_write,
};

pub const BoundsCheckPolicies = struct {
    index: BoundsCheckPolicy = .restrict,
    buffer: BoundsCheckPolicy = .restrict,
    image_load: BoundsCheckPolicy = .restrict,
    binding_array: BoundsCheckPolicy = .restrict,
};

pub const OverrideValue = struct {
    /// Override name or numeric `@id(n)` string (e.g. `"WORKGROUP_X"` or `"0"`).
    key: []const u8,
    value: f64,
};

pub const ConstValue = union(enum) {
    bool: bool,
    i64: i64,
    u64: u64,
    f64: f64,

    pub fn asF64(self: ConstValue) f64 {
        return switch (self) {
            .bool => |b| if (b) 1.0 else 0.0,
            .i64 => |v| @floatFromInt(v),
            .u64 => |v| @floatFromInt(v),
            .f64 => |v| v,
        };
    }

    pub fn asU32(self: ConstValue) ?u32 {
        return switch (self) {
            .u64 => |v| std.math.cast(u32, v),
            .i64 => |v| std.math.cast(u32, v),
            .f64 => |v| if (v >= 0 and v <= @as(f64, std.math.maxInt(u32))) @intFromFloat(v) else null,
            .bool => |b| if (b) 1 else 0,
        };
    }

    pub fn toLiteral(self: ConstValue, scalar: ir.Scalar) ir.Literal {
        return switch (scalar.kind) {
            .bool => .{ .bool = self.asF64() != 0.0 },
            .sint => if (scalar.width == 8) .{ .i64 = switch (self) {
                .i64 => |v| v,
                .u64 => |v| @intCast(v),
                .f64 => |v| @intFromFloat(v),
                .bool => |b| if (b) 1 else 0,
            } } else .{ .i32 = switch (self) {
                .i64 => |v| @truncate(v),
                .u64 => |v| @truncate(@as(i64, @bitCast(v))),
                .f64 => |v| @intFromFloat(v),
                .bool => |b| if (b) 1 else 0,
            } },
            .uint => if (scalar.width == 8) .{ .u64 = switch (self) {
                .u64 => |v| v,
                .i64 => |v| @intCast(@max(v, 0)),
                .f64 => |v| @intFromFloat(@max(v, 0.0)),
                .bool => |b| if (b) 1 else 0,
            } } else .{ .u32 = switch (self) {
                .u64 => |v| @truncate(v),
                .i64 => |v| @truncate(@as(u64, @bitCast(v))),
                .f64 => |v| @intFromFloat(@max(v, 0.0)),
                .bool => |b| if (b) 1 else 0,
            } },
            .float => if (scalar.width == 8) .{ .f64 = self.asF64() } else if (scalar.width == 2) .{ .f16 = @floatCast(self.asF64()) } else .{ .f32 = @floatCast(self.asF64()) },
            .abstract_int => .{ .abstract_int = switch (self) {
                .i64 => |v| v,
                .u64 => |v| @intCast(v),
                .f64 => |v| @intFromFloat(v),
                .bool => |b| if (b) 1 else 0,
            } },
            .abstract_float => .{ .abstract_float = self.asF64() },
        };
    }
};

pub const EvalError = error{
    NonConstantExpression,
    DivisionByZero,
    MissingOverrideValue,
    RecursionLimit,
    OutOfMemory,
};

/// Evaluate a scalar constant/override expression in `mod.global_expressions`.
pub fn evalGlobalExpr(mod: *const ir.Module, expr_h: ir.ExprHandle, overrides: []const OverrideValue, depth: u32) EvalError!ConstValue {
    if (depth >= 64) return error.RecursionLimit;
    const expr = mod.global_expressions.get(expr_h) orelse return error.NonConstantExpression;
    return switch (expr.*) {
        .literal => |lit| switch (lit) {
            .bool => |b| .{ .bool = b },
            .i32 => |v| .{ .i64 = v },
            .i64 => |v| .{ .i64 = v },
            .abstract_int => |v| .{ .i64 = v },
            .u32 => |v| .{ .u64 = v },
            .u64 => |v| .{ .u64 = v },
            .f16 => |v| .{ .f64 = @floatCast(v) },
            .f32 => |v| .{ .f64 = @floatCast(v) },
            .f64 => |v| .{ .f64 = v },
            .abstract_float => |v| .{ .f64 = v },
        },
        .constant => |ch| blk: {
            const c = mod.constants.get(ch) orelse return error.NonConstantExpression;
            break :blk evalGlobalExpr(mod, c.init, overrides, depth + 1);
        },
        .override => |oh| blk: {
            const ov = mod.overrides.get(oh) orelse return error.NonConstantExpression;
            if (lookupOverride(ov.*, overrides)) |val| {
                const ty = mod.types.get(ov.ty) orelse return error.NonConstantExpression;
                const sc = ty.inner.scalarInfo() orelse return error.NonConstantExpression;
                break :blk switch (sc.kind) {
                    .bool => .{ .bool = val != 0.0 },
                    .sint, .abstract_int => .{ .i64 = @intFromFloat(val) },
                    .uint => .{ .u64 = @intFromFloat(@max(val, 0.0)) },
                    .float, .abstract_float => .{ .f64 = val },
                };
            }
            if (ov.init) |ih| break :blk evalGlobalExpr(mod, ih, overrides, depth + 1);
            return error.MissingOverrideValue;
        },
        .unary => |u| blk: {
            const val = try evalGlobalExpr(mod, u.expr, overrides, depth + 1);
            break :blk switch (u.op) {
                .negate => switch (val) {
                    .i64 => |v| .{ .i64 = -%v },
                    .f64 => |v| .{ .f64 = -v },
                    else => return error.NonConstantExpression,
                },
                .logical_not => .{ .bool = val.asF64() == 0.0 },
                .bitwise_not => switch (val) {
                    .i64 => |v| .{ .i64 = ~v },
                    .u64 => |v| .{ .u64 = ~v },
                    else => return error.NonConstantExpression,
                },
            };
        },
        .binary => |b| blk: {
            const lv = try evalGlobalExpr(mod, b.left, overrides, depth + 1);
            const rv = try evalGlobalExpr(mod, b.right, overrides, depth + 1);
            if (lv == .f64 or rv == .f64) {
                const lf = lv.asF64();
                const rf = rv.asF64();
                break :blk switch (b.op) {
                    .add => .{ .f64 = lf + rf },
                    .subtract => .{ .f64 = lf - rf },
                    .multiply => .{ .f64 = lf * rf },
                    .divide => if (rf == 0.0) return error.DivisionByZero else .{ .f64 = lf / rf },
                    .equal => .{ .bool = lf == rf },
                    .not_equal => .{ .bool = lf != rf },
                    .less => .{ .bool = lf < rf },
                    .less_equal => .{ .bool = lf <= rf },
                    .greater => .{ .bool = lf > rf },
                    .greater_equal => .{ .bool = lf >= rf },
                    else => return error.NonConstantExpression,
                };
            }
            if (lv == .u64 and rv == .u64) {
                const lu = lv.u64;
                const ru = rv.u64;
                break :blk switch (b.op) {
                    .add => .{ .u64 = lu +% ru },
                    .subtract => .{ .u64 = lu -% ru },
                    .multiply => .{ .u64 = lu *% ru },
                    .divide => if (ru == 0) return error.DivisionByZero else .{ .u64 = lu / ru },
                    .modulo => if (ru == 0) return error.DivisionByZero else .{ .u64 = lu % ru },
                    .and_op => .{ .u64 = lu & ru },
                    .inclusive_or => .{ .u64 = lu | ru },
                    .exclusive_or => .{ .u64 = lu ^ ru },
                    .shift_left => .{ .u64 = lu << @truncate(ru) },
                    .shift_right => .{ .u64 = lu >> @truncate(ru) },
                    .equal => .{ .bool = lu == ru },
                    .not_equal => .{ .bool = lu != ru },
                    .less => .{ .bool = lu < ru },
                    .less_equal => .{ .bool = lu <= ru },
                    .greater => .{ .bool = lu > ru },
                    .greater_equal => .{ .bool = lu >= ru },
                    else => return error.NonConstantExpression,
                };
            }
            const li: i64 = switch (lv) {
                .i64 => |v| v,
                .u64 => |v| @intCast(v),
                .bool => |v| if (v) 1 else 0,
                .f64 => unreachable,
            };
            const ri: i64 = switch (rv) {
                .i64 => |v| v,
                .u64 => |v| @intCast(v),
                .bool => |v| if (v) 1 else 0,
                .f64 => unreachable,
            };
            break :blk switch (b.op) {
                .add => .{ .i64 = li +% ri },
                .subtract => .{ .i64 = li -% ri },
                .multiply => .{ .i64 = li *% ri },
                .divide => if (ri == 0) return error.DivisionByZero else .{ .i64 = @divTrunc(li, ri) },
                .modulo => if (ri == 0) return error.DivisionByZero else .{ .i64 = @rem(li, ri) },
                .and_op => .{ .i64 = li & ri },
                .inclusive_or => .{ .i64 = li | ri },
                .exclusive_or => .{ .i64 = li ^ ri },
                .equal => .{ .bool = li == ri },
                .not_equal => .{ .bool = li != ri },
                .less => .{ .bool = li < ri },
                .less_equal => .{ .bool = li <= ri },
                .greater => .{ .bool = li > ri },
                .greater_equal => .{ .bool = li >= ri },
                .logical_and => .{ .bool = (li != 0) and (ri != 0) },
                .logical_or => .{ .bool = (li != 0) or (ri != 0) },
                else => return error.NonConstantExpression,
            };
        },
        else => error.NonConstantExpression,
    };
}

fn lookupOverride(ov: ir.Override, overrides: []const OverrideValue) ?f64 {
    if (ov.id) |id| {
        var id_buf: [16]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{id}) catch return null;
        for (overrides) |item| {
            if (std.mem.eql(u8, item.key, id_str)) return item.value;
        }
    }
    if (ov.name) |name| {
        for (overrides) |item| {
            if (std.mem.eql(u8, item.key, name)) return item.value;
        }
    }
    return null;
}

/// Specializes pipeline-overridable constants (`override`) in-place inside `mod`,
/// resolving `Expression.override` references to concrete literals, finalizing
/// `workgroup_size_overrides` and `ArraySize.pending`.
pub fn processOverrides(mod: *ir.Module, overrides: []const OverrideValue) EvalError!void {
    if (mod.overrides.len() == 0) return;

    // 1. Evaluate all overrides to concrete literals.
    const resolved = try mod.allocator.alloc(ir.Literal, mod.overrides.len());
    defer mod.allocator.free(resolved);

    for (mod.overrides.items.items, 0..) |ov, idx| {
        const ty = mod.types.get(ov.ty) orelse return error.NonConstantExpression;
        const sc = ty.inner.scalarInfo() orelse return error.NonConstantExpression;
        const val = if (lookupOverride(ov, overrides)) |v|
            ConstValue{ .f64 = v }
        else if (ov.init) |ih|
            try evalGlobalExpr(mod, ih, overrides, 0)
        else
            return error.MissingOverrideValue;
        resolved[idx] = val.toLiteral(sc);
    }

    // 2. Resolve pending array sizes.
    for (mod.types.items.items) |*t| {
        if (t.inner == .array and t.inner.array.size == .pending) {
            const oh = t.inner.array.size.pending;
            const cv = try evalGlobalExpr(mod, try mod.global_expressions.append(mod.allocator, .{ .override = oh }, .{}), overrides, 0);
            const len = cv.asU32() orelse return error.NonConstantExpression;
            t.inner.array.size = .{ .constant = len };
        }
    }

    // 3. Resolve compute workgroup_size_overrides.
    for (mod.entry_points.items) |*ep| {
        for (0..3) |axis| {
            if (ep.workgroup_size_overrides[axis]) |eh| {
                const cv = try evalGlobalExpr(mod, eh, overrides, 0);
                ep.workgroup_size[axis] = cv.asU32() orelse return error.NonConstantExpression;
                ep.workgroup_size_overrides[axis] = null;
            }
        }
        for (ep.function.expressions.items.items) |*expr| {
            if (expr.* == .override) {
                const oh = expr.override;
                expr.* = .{ .literal = resolved[oh.index()] };
            }
        }
    }

    // 4. Replace override expressions in helper functions & global expressions.
    for (mod.functions.items.items) |*f| {
        for (f.expressions.items.items) |*expr| {
            if (expr.* == .override) {
                const oh = expr.override;
                expr.* = .{ .literal = resolved[oh.index()] };
            }
        }
    }
    for (mod.global_expressions.items.items) |*expr| {
        if (expr.* == .override) {
            const oh = expr.override;
            expr.* = .{ .literal = resolved[oh.index()] };
        }
    }
}

/// Target-independent reflected binding info for pipeline validation and layout derivation.
pub const StageVisibility = packed struct(u8) {
    vertex: bool = false,
    fragment: bool = false,
    compute: bool = false,
    task: bool = false,
    mesh: bool = false,
    ray: bool = false,
    _pad: u2 = 0,

    pub fn addStage(self: *StageVisibility, stage: ir.ShaderStage) void {
        switch (stage) {
            .vertex => self.vertex = true,
            .fragment => self.fragment = true,
            .compute => self.compute = true,
            .task => self.task = true,
            .mesh => self.mesh = true,
            .ray_generation, .any_hit, .closest_hit, .miss => self.ray = true,
        }
    }
};

pub const ReflectedResource = struct {
    global: ir.GlobalHandle,
    name: ?[]const u8,
    group: u32,
    binding: u32,
    space: ir.AddressSpace,
    ty: ir.TypeHandle,
    min_binding_size: u64,
    visibility: StageVisibility,
};

pub const ReflectedStageIO = struct {
    name: ?[]const u8,
    binding: ir.Binding,
    ty: ir.TypeHandle,
};

pub const ReflectedEntryPoint = struct {
    name: []const u8,
    stage: ir.ShaderStage,
    workgroup_size: [3]u32,
    inputs: []ReflectedStageIO,
    outputs: []ReflectedStageIO,
    used_resources: []usize, // indices into ReflectedModule.resources

    pub fn deinit(self: *ReflectedEntryPoint, allocator: std.mem.Allocator) void {
        allocator.free(self.inputs);
        allocator.free(self.outputs);
        allocator.free(self.used_resources);
    }
};

pub const ReflectedModule = struct {
    allocator: std.mem.Allocator,
    resources: []ReflectedResource,
    entry_points: []ReflectedEntryPoint,
    immediate_size: u32 = 0,

    pub fn deinit(self: *ReflectedModule) void {
        for (self.entry_points) |*ep| ep.deinit(self.allocator);
        self.allocator.free(self.entry_points);
        self.allocator.free(self.resources);
        self.* = undefined;
    }

    pub fn findResource(self: *const ReflectedModule, group: u32, binding: u32) ?ReflectedResource {
        for (self.resources) |r| if (r.group == group and r.binding == binding) return r;
        return null;
    }
};

fn collectStageIO(allocator: std.mem.Allocator, mod: *const ir.Module, ty_h: ir.TypeHandle, binding: ?ir.Binding, name: ?[]const u8, out: *std.ArrayList(ReflectedStageIO)) !void {
    if (binding) |b| {
        try out.append(allocator, .{ .name = name, .binding = b, .ty = ty_h });
        return;
    }
    const ty = mod.types.get(ty_h) orelse return;
    if (ty.inner == .struct_type) {
        for (ty.inner.struct_type.members) |m| {
            if (m.binding) |mb| {
                try out.append(allocator, .{ .name = m.name, .binding = mb, .ty = m.ty });
            }
        }
    }
}

/// Reflects all entry points, resource bindings, minimum binding sizes, stage
/// visibility, vertex inputs, fragment outputs, and immediate sizes from a
/// validated `ir.Module` and its `valid.ModuleInfo`.
pub fn reflectModule(allocator: std.mem.Allocator, mod: *const ir.Module, info: *const valid.ModuleInfo) !ReflectedModule {
    var res_list: std.ArrayList(ReflectedResource) = .empty;
    errdefer res_list.deinit(allocator);
    var global_to_res = try allocator.alloc(?usize, mod.global_variables.len());
    defer allocator.free(global_to_res);
    @memset(global_to_res, null);

    var imm_size: u32 = 0;
    for (mod.global_variables.items.items, 0..) |gv, gi| {
        const layout = mod.typeLayout(gv.ty);
        if (gv.space == .immediate) {
            imm_size = @max(imm_size, layout.size);
            continue;
        }
        const bind = gv.binding orelse continue;
        var vis: StageVisibility = .{};
        for (mod.entry_points.items, 0..) |ep, ei| {
            if (ei < info.entry_points.len and gi < info.entry_points[ei].global_uses.len and info.entry_points[ei].global_uses[gi].isUsed()) {
                vis.addStage(ep.stage);
            }
        }
        const r_idx = res_list.items.len;
        global_to_res[gi] = r_idx;
        try res_list.append(allocator, .{
            .global = ir.GlobalHandle.fromIndex(gi),
            .name = gv.name,
            .group = bind.group,
            .binding = bind.binding,
            .space = gv.space,
            .ty = gv.ty,
            .min_binding_size = layout.size,
            .visibility = vis,
        });
    }

    var eps = try allocator.alloc(ReflectedEntryPoint, mod.entry_points.items.len);
    var inited: usize = 0;
    errdefer {
        for (eps[0..inited]) |*ep| ep.deinit(allocator);
        allocator.free(eps);
    }

    for (mod.entry_points.items, 0..) |ep, ei| {
        var inputs: std.ArrayList(ReflectedStageIO) = .empty;
        errdefer inputs.deinit(allocator);
        for (ep.function.arguments.items) |arg| {
            try collectStageIO(allocator, mod, arg.ty, arg.binding, arg.name, &inputs);
        }

        var outputs: std.ArrayList(ReflectedStageIO) = .empty;
        errdefer outputs.deinit(allocator);
        if (ep.function.result) |res| {
            try collectStageIO(allocator, mod, res.ty, res.binding, null, &outputs);
        }

        var used: std.ArrayList(usize) = .empty;
        errdefer used.deinit(allocator);
        if (ei < info.entry_points.len) {
            for (info.entry_points[ei].global_uses, 0..) |gu, gi| {
                if (gu.isUsed()) {
                    if (global_to_res[gi]) |r_idx| try used.append(allocator, r_idx);
                }
            }
        }

        eps[ei] = .{
            .name = ep.name,
            .stage = ep.stage,
            .workgroup_size = ep.workgroup_size,
            .inputs = try inputs.toOwnedSlice(allocator),
            .outputs = try outputs.toOwnedSlice(allocator),
            .used_resources = try used.toOwnedSlice(allocator),
        };
        inited = ei + 1;
    }

    return .{
        .allocator = allocator,
        .resources = try res_list.toOwnedSlice(allocator),
        .entry_points = eps,
        .immediate_size = imm_size,
    };
}

test "override specialization evaluates workgroup size and constant expressions" {
    const alloc = std.testing.allocator;
    var m = ir.Module.init(alloc);
    defer m.deinit();

    const u32_t = try m.internType(.{ .scalar = ir.Scalar.u32_t }, null, .{});
    const def_val = try m.global_expressions.append(alloc, .{ .literal = .{ .u32 = 32 } }, .{});
    const ov = try m.addOverride("WG_X", 1, u32_t, def_val, .{});
    const ov_ref = try m.global_expressions.append(alloc, .{ .override = ov }, .{});
    const two = try m.global_expressions.append(alloc, .{ .literal = .{ .u32 = 2 } }, .{});
    const doubled = try m.global_expressions.append(alloc, .{ .binary = .{ .op = .multiply, .left = ov_ref, .right = two } }, .{});

    var ep: ir.EntryPoint = .{
        .name = try alloc.dupe(u8, "main"),
        .stage = .compute,
        .workgroup_size = .{ 1, 1, 1 },
        .workgroup_size_overrides = .{ doubled, null, null },
    };
    const e_ov = try ep.function.appendExpr(alloc, .{ .override = ov }, .{});
    _ = e_ov;
    try m.entry_points.append(alloc, ep);

    try processOverrides(&m, &.{.{ .key = "1", .value = 64 }});
    try std.testing.expectEqual([3]u32{ 128, 1, 1 }, m.entry_points.items[0].workgroup_size);
    try std.testing.expectEqual(ir.Literal{ .u32 = 64 }, m.entry_points.items[0].function.expressions.items.items[0].literal);
}
